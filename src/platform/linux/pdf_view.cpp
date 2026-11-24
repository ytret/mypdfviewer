#include "pdf_document.h"
#include "pdf_view.h"
#include <QAbstractScrollArea>
#include <QApplication>
#include <QAtomicInt>
#include <QCache>
#include <QClipboard>
#include <QElapsedTimer>
#include <QHash>
#include <QKeyEvent>
#include <QMetaObject>
#include <QMouseEvent>
#include <QPainter>
#include <QPdfDocument>
#if QT_VERSION >= QT_VERSION_CHECK(6, 6, 0)
#include <QPdfLinkModel>
#else
#include <poppler-link.h>
#include <poppler-qt6.h>
#endif
#include <QScrollBar>
#include <QSignalBlocker>
#include <QThread>
#include <QTimer>
#include <QVBoxLayout>
#include <QWheelEvent>
#include <algorithm>
#include <cmath>

namespace {

struct RenderedPage {
    QImage image;
    QSize pixels;
};

struct SearchUpdate {
    QVector<SearchResult> results;
    // Parallel to results; page-space bounds for each result's highlight.
    QVector<QList<QPolygonF>> bounds;
    bool finished = false;
    bool truncated = false;
    QString error;
};

class LinuxPdfView;

class SearchWorker final : public QThread {
  public:
    SearchWorker(LinuxPdfView *owner, QByteArray bytes, SearchRequest request,
                 quint64 generation);
    void requestCancel() { cancelled_.storeRelease(1); }

  protected:
    void run() override;

  private:
    LinuxPdfView *owner_;
    QByteArray bytes_;
    SearchRequest request_;
    quint64 generation_;
    QAtomicInt cancelled_{0};
};

class LinuxPdfView final : public PdfView {
  public:
    LinuxPdfView() : area_(new QAbstractScrollArea(this)), images_(64 * 1024) {
        auto *layout = new QVBoxLayout(this);
        layout->setContentsMargins(0, 0, 0, 0);
        layout->addWidget(area_);
        area_->setFocusPolicy(Qt::StrongFocus);
        area_->viewport()->setCursor(Qt::ClosedHandCursor);
        area_->installEventFilter(this);
        area_->viewport()->installEventFilter(this);
        // Page binds use a fixed 40-pixel line step, matching the horizontal
        // and macOS behavior.
        area_->verticalScrollBar()->setSingleStep(40);
        area_->horizontalScrollBar()->setSingleStep(40);
        for (auto *bar :
             {area_->verticalScrollBar(), area_->horizontalScrollBar()})
            connect(bar, &QScrollBar::valueChanged, this, [this] {
                area_->viewport()->update();
                emit stateChanged();
            });

        resizeTimer_.setSingleShot(true);
        resizeTimer_.setInterval(120);
        connect(&resizeTimer_, &QTimer::timeout, this,
                [this] { area_->viewport()->update(); });

        zoomFrame_.setTimerType(Qt::PreciseTimer);
        zoomFrame_.setInterval(16);
        connect(&zoomFrame_, &QTimer::timeout, this,
                [this] { drawZoomFrame(false); });

        zoomIdle_.setSingleShot(true);
        zoomIdle_.setInterval(140);
        connect(&zoomIdle_, &QTimer::timeout, this,
                [this] { finishGestureZoom(); });
    }

    ~LinuxPdfView() override { cancelSearch(); }

    bool attachRevision(PdfRevision revision, QString &error) override {
        error.clear();
        if (!revision) {
            error = "No PDF revision supplied.";
            return false;
        }

        auto candidate = std::make_unique<LoadedPdf>(revision->bytes());
        if (!candidate->ready() ||
            candidate->document.pageCount() != revision->pageCount()) {
            error = loadError(*candidate);
            return false;
        }

        auto sizes = preparedPageSizesFor(revision);
        if (sizes.size() != revision->pageCount())
            sizes = measurePageSizes(*candidate);
        if (sizes.size() != revision->pageCount()) {
            error = "Qt PDF reports inconsistent page geometry.";
            return false;
        }

        clearSearch();
        revision_ = std::move(revision);
        pdf_ = std::move(candidate);
        clearGestureZoom();
        press_.reset();
        middleDragY_.reset();
        selection_.reset();
        selectionPage_ = -1;
        images_.clear();

        // Page sizes are measured once while the revision is prepared, so
        // layout, resizing, and painting never query PDFium for them.
        pageSizes_ = std::move(sizes);
        pageHeights_ = {0};
        maxPageWidth_ = 0;
        pageHeights_.reserve(pageCount() + 1);
        for (const auto &size : pageSizes_) {
            pageHeights_.append(pageHeights_.last() + size.height());
            maxPageWidth_ = std::max(maxPageWidth_, size.width());
        }

        relayout();
        QTimer::singleShot(0, this, [this] {
            emit readyForRestore();
            emit stateChanged();
        });

        return true;
    }

    PdfRevision revision() const override { return revision_; }

    bool isReady() const override { return bool(pdf_); }

    bool supportsTextSearch() const override { return true; }

    void startSearch(const SearchRequest &request) override {
        cancelSearch();
        clearSearchState();
        if (!pdf_ || request.pattern.isEmpty() || request.maxResults <= 0) {
            emit searchFinished(false);
            return;
        }

        searchWorker_ = new SearchWorker(this, revision_->bytes(), request,
                                         searchGeneration_);
        searchWorker_->start();
    }

    void cancelSearch() override {
        ++searchGeneration_;
        if (searchWorker_) {
            searchWorker_->requestCancel();
            searchWorker_->wait();
            delete searchWorker_;
            searchWorker_ = nullptr;
        }
    }

    void setCurrentSearchResult(SearchResultId id, bool reveal) override {
        currentSearchResult_ = id;
        if (reveal) revealSearchResult(id);
        area_->viewport()->update();
    }

    void clearSearch() override {
        cancelSearch();
        clearSearchState();
    }

    // Called by the worker through a queued invocation on the GUI thread.
    void receiveSearchUpdate(quint64 generation, SearchUpdate update) {
        if (generation != searchGeneration_) return;

        if (!update.error.isEmpty()) {
            if (terminalGeneration_ == generation) return;
            terminalGeneration_ = generation;
            emit searchFailed(update.error);
            return;
        }

        if (!update.results.isEmpty()) {
            for (int i = 0; i < update.results.size(); ++i) {
                const auto &result = update.results[i];
                searchResultPages_.insert(result.id, result.page);
                searchResultBounds_.insert(result.id, update.bounds.value(i));
                searchByPage_[result.page].append(result.id);
            }
            emit searchResultsAdded(update.results);
            if (area_) area_->viewport()->update();
        }

        if (update.finished) {
            if (terminalGeneration_ == generation) return;
            terminalGeneration_ = generation;
            emit searchFinished(update.truncated);
        }
    }

    ViewState captureState() const override {
        if (pending_) return *pending_;

        ViewState result = state_;
        if (pageSizes_.isEmpty()) return result;

        const QPointF origin(area_->horizontalScrollBar()->value(),
                             area_->verticalScrollBar()->value());
        const int page = pageAtY(origin.y());
        const auto rect = pageRect(page);
        result.anchor = {page,
                         {(origin.x() - rect.x()) / rect.width(),
                          (origin.y() - rect.y()) / rect.height()}};
        result.zoom.factor = scale_ / pointsToPixels;

        return result;
    }

    void restoreState(const ViewState &state) override {
        clearGestureZoom();
        state_ = state;
        pending_ = state;
        scheduleRestore();
    }

    bool navigate(const Destination &destination) override {
        if (!pdf_ || destination.anchor.page < 0 ||
            destination.anchor.page >= pageCount() ||
            !std::isfinite(destination.anchor.position.x()) ||
            !std::isfinite(destination.anchor.position.y()))
            return false;

        auto state = captureState();
        state.anchor = destination.anchor;
        if (destination.zoom) state.zoom = *destination.zoom;
        restoreState(state);

        return true;
    }

    void setZoom(ZoomState zoom) override {
        if (!std::isfinite(zoom.factor) || zoom.factor <= 0) return;

        auto state = captureState();
        state.zoom = zoom;
        restoreState(state);
    }

    void setAppearanceMode(AppearanceMode mode) override {
        state_.appearance = mode;
        if (pending_) pending_->appearance = mode;

        area_->viewport()->update();
        emit stateChanged();
    }

    void setInverted(bool inverted) override {
        if (inverted_ == inverted) return;

        inverted_ = inverted;
        images_.clear();
        area_->viewport()->update();
    }

    void setPointerTool(PointerTool tool) override {
        if (tool_ == tool) return;

        tool_ = tool;
        press_.reset();
        area_->viewport()->setCursor(tool == PointerTool::Browse
                                         ? Qt::ClosedHandCursor
                                         : Qt::IBeamCursor);
    }

    void
    setDocumentKeyBindings(const QVector<DocumentKeyBinding> &keys) override {
        keyBindings_ = keys;
    }

    void focusDocument() override { area_->setFocus(); }

    void focusControl(QWidget *control) override { control->setFocus(); }

    void copySelection() override {
        if (selection_) selection_->copyToClipboard();
    }

  protected:
    bool eventFilter(QObject *object, QEvent *event) override {
        if (object == area_ && event->type() == QEvent::KeyPress) {
            auto *key = static_cast<QKeyEvent *>(event);
            if (handleDocumentKey(*key)) return true;
        }

        if (object == area_->viewport()) {
            if (event->type() == QEvent::Paint) {
                paint();
                return true;
            }

            if (event->type() == QEvent::Resize ||
                event->type() == QEvent::Show) {
                // Keep the last raster as a preview until the drag settles.
                // Geometry still updates immediately to preserve the anchor.
                resizeTimer_.start();
                if (gestureZoom_) {
                    if (!zoomFrame_.isActive()) zoomFrame_.start();
                } else {
                    if (!pending_) pending_ = captureState();
                    scheduleRestore();
                }
            }

            switch (event->type()) {
            case QEvent::Wheel: {
                auto *wheel = static_cast<QWheelEvent *>(event);
                if (pdf_ && wheel->modifiers().testFlag(Qt::ControlModifier)) {
                    const double steps =
                        wheel->pixelDelta().isNull()
                            ? wheel->angleDelta().y() / 120.0
                            : wheel->pixelDelta().y() / zoomPixelsPerStep;
                    if (!middleDragY_)
                        queueGestureZoom(steps, wheel->position(), true);
                    return true;
                }
                if (gestureZoom_ && gestureZoom_->wheel) finishGestureZoom();
                break;
            }
            case QEvent::MouseButtonPress:
            case QEvent::MouseButtonDblClick:
            case QEvent::MouseMove:
            case QEvent::MouseButtonRelease:
                if (pdf_ && handlePointer(*static_cast<QMouseEvent *>(event)))
                    return true;
                break;
            case QEvent::UngrabMouse:
            case QEvent::Hide:
                press_.reset();
                middleDragY_.reset();
                finishGestureZoom();
                break;
            default:
                break;
            }
        }

        return PdfView::eventFilter(object, event);
    }

  private:
    bool handleDocumentKey(QKeyEvent &event) {
        if (!pdf_ || !isDocumentKey(static_cast<Qt::Key>(event.key())))
            return false;

        const auto modifiers = event.modifiers() & ~Qt::KeypadModifier;
        const auto key = static_cast<Qt::Key>(event.key());
        const DocumentCommand *command = nullptr;
        for (const auto &binding : keyBindings_)
            if (binding.key == key && binding.modifiers == modifiers) {
                command = &binding.command;
                break;
            }

        if (!command)
            return true; // Whitelisted but unbound: never fall through.

        auto *vertical = area_->verticalScrollBar();
        auto *horizontal = area_->horizontalScrollBar();
        switch (*command) {
        case DocumentCommand::ScrollUp:
            vertical->setValue(vertical->value() - vertical->singleStep());
            break;
        case DocumentCommand::ScrollDown:
            vertical->setValue(vertical->value() + vertical->singleStep());
            break;
        case DocumentCommand::ScrollLeft:
            horizontal->setValue(horizontal->value() -
                                 horizontal->singleStep());
            break;
        case DocumentCommand::ScrollRight:
            horizontal->setValue(horizontal->value() +
                                 horizontal->singleStep());
            break;
        case DocumentCommand::ScrollPageUp:
            vertical->setValue(vertical->value() - vertical->pageStep());
            break;
        case DocumentCommand::ScrollPageDown:
            vertical->setValue(vertical->value() + vertical->pageStep());
            break;
        case DocumentCommand::ScrollTop:
            vertical->setValue(vertical->minimum());
            break;
        case DocumentCommand::ScrollBottom:
            vertical->setValue(vertical->maximum());
            break;
        }
        return true;
    }

    struct PointerPress {
        QPointF position;
        QPoint offset;
        bool dragged = false;
    };
    struct GestureZoom {
        Anchor anchor;
        QPointF cursor;
        double target;
        bool wheel;
    };

    void queueGestureZoom(double steps, QPointF cursor, bool wheel) {
        if (steps == 0 || pending_) return;
        if (gestureZoom_ && gestureZoom_->wheel != wheel) finishGestureZoom();

        const double current =
            gestureZoom_ ? gestureZoom_->target : scale_ / pointsToPixels;
        const double target = steppedZoom(current, steps, minZoom, maxZoom);
        if (target == current) {
            if (wheel && gestureZoom_) zoomIdle_.start();
            return;
        }

        if (!gestureZoom_) {
            const auto point =
                cursor + QPointF(area_->horizontalScrollBar()->value(),
                                 area_->verticalScrollBar()->value());
            const int page = pageAtY(point.y());
            const auto rect = pageRect(page);
            gestureZoom_ =
                GestureZoom{{page,
                             {(point.x() - rect.x()) / rect.width(),
                              (point.y() - rect.y()) / rect.height()}},
                            cursor,
                            target,
                            wheel};
        }

        gestureZoom_->target = target;
        if (wheel) zoomIdle_.start();
        if (!zoomFrame_.isActive()) zoomFrame_.start();
    }

    void drawZoomFrame(bool final) {
        if (!gestureZoom_) return;

        const auto &zoom = *gestureZoom_;
        const double next =
            zoom.wheel && !final
                ? easeWheelZoom(scale_ / pointsToPixels, zoom.target)
                : zoom.target;
        auto *horizontal = area_->horizontalScrollBar();
        auto *vertical = area_->verticalScrollBar();
        const QSignalBlocker blockHorizontal(horizontal);
        const QSignalBlocker blockVertical(vertical);
        state_.zoom = {ZoomMode::Manual, next};
        relayout();

        const auto rect = pageRect(zoom.anchor.page);
        horizontal->setValue(qRound(rect.x() +
                                    zoom.anchor.position.x() * rect.width() -
                                    zoom.cursor.x()));
        vertical->setValue(qRound(rect.y() +
                                  zoom.anchor.position.y() * rect.height() -
                                  zoom.cursor.y()));

        if (next == zoom.target) zoomFrame_.stop();
    }

    void clearGestureZoom() {
        gestureZoom_.reset();
        zoomFrame_.stop();
        zoomIdle_.stop();
    }

    void finishGestureZoom() {
        if (!gestureZoom_) return;

        drawZoomFrame(true);
        clearGestureZoom();
        area_->viewport()->update();
        emit stateChanged();
    }

    bool handlePointer(const QMouseEvent &event) {
        const bool move = event.type() == QEvent::MouseMove;
        if (event.button() == Qt::MiddleButton) {
            if (event.type() == QEvent::MouseButtonRelease) {
                middleDragY_.reset();
                finishGestureZoom();
            } else {
                finishGestureZoom();
                focusDocument();
                middleDragY_ = event.globalPosition().y();
                middleDragStart_ = event.position();
            }

            return true;
        }

        if (move && middleDragY_ &&
            event.buttons().testFlag(Qt::MiddleButton)) {
            const double y = event.globalPosition().y();
            const double steps = (*middleDragY_ - y) / zoomPixelsPerStep;
            middleDragY_ = y;
            queueGestureZoom(steps, middleDragStart_, false);

            return true;
        }

        if (move ? !event.buttons().testFlag(Qt::LeftButton)
                 : event.button() != Qt::LeftButton)
            return false;

        auto *horizontal = area_->horizontalScrollBar();
        auto *vertical = area_->verticalScrollBar();
        const QPoint offset(horizontal->value(), vertical->value());
        const QPointF point = event.position() + offset;
        if (event.type() == QEvent::MouseButtonPress ||
            event.type() == QEvent::MouseButtonDblClick) {
            finishGestureZoom();
            focusDocument();
            press_ = PointerPress{event.position(), offset};
            selection_.reset();
            selectionPage_ = -1;
            area_->viewport()->update();
            return true;
        }

        if (!press_) return false;

        const QPointF delta = event.position() - press_->position;
        press_->dragged |=
            delta.manhattanLength() >= QApplication::startDragDistance();
        const QPointF start = press_->position + press_->offset;
        const int page = pageAtY(start.y());
        const auto rect = pageRect(page);
        if (press_->dragged) {
            if (tool_ == PointerTool::Browse) {
                horizontal->setValue(press_->offset.x() - qRound(delta.x()));
                vertical->setValue(press_->offset.y() - qRound(delta.y()));
            } else if (rect.contains(start)) {
                selectionPage_ = page;
                selection_ = pdf_->document.getSelection(
                    page, (start - rect.topLeft()) / scale_,
                    (point - rect.topLeft()) / scale_);
                area_->viewport()->update();
            }
        }

        if (!move) {
            const bool click = !press_->dragged && rect.contains(point) &&
                               rect.contains(start);
            press_.reset();
            if (click)
                followLink(page, (point - rect.topLeft()) / scale_,
                           event.modifiers());
        }

        return true;
    }

    void followLink(int page, QPointF point, Qt::KeyboardModifiers modifiers) {
#if QT_VERSION >= QT_VERSION_CHECK(6, 6, 0)
        QPdfLinkModel links;
        links.setDocument(&pdf_->document);
        links.setPage(page);
        auto link = links.linkAt(point);
        if (!link.isValid() || link.page() < 0 || link.page() >= pageCount())
            return;

        const auto size = pageSizes_[link.page()];
        Destination destination{{link.page(),
                                 { link.location().x() / size.width(),
                                   link.location().y() / size.height() }},
                                {}};
        if (link.zoom() > 0)
            destination.zoom = ZoomState{ZoomMode::Manual, link.zoom()};

        emit navigationRequested(destination, modifiers);
#else
        // Qt 6.4 has no public link model. Parse the same immutable revision
        // lazily with Poppler, leaving rendering and text selection in Qt PDF.
        if (!pdf_->linksDocument)
            pdf_->linksDocument =
                Poppler::Document::loadFromData(pdf_->buffer.data());
        if (!pdf_->linksDocument) return;
        auto source = pdf_->linksDocument->page(page);
        if (!source) return;
        const auto size = pageSizes_[page];
        const QPointF normalized(point.x() / size.width(),
                                 point.y() / size.height());
        for (const auto &link : source->links()) {
            if (link->linkType() != Poppler::Link::Goto ||
                !link->linkArea().contains(normalized))
                continue;
            const auto *go = static_cast<const Poppler::LinkGoto *>(link.get());
            if (go->isExternal()) return;
            auto target = go->destination();
            if (!target.destinationName().isEmpty()) {
                auto named = pdf_->linksDocument->linkDestination(
                    target.destinationName());
                if (!named) return;
                target = *named;
            }
            const int targetPage = target.pageNumber() - 1;
            if (targetPage < 0 || targetPage >= pageCount()) return;
            Destination destination{{targetPage, {target.left(), target.top()}},
                                    {}};
            if (target.isChangeZoom() && target.zoom() > 0)
                destination.zoom = ZoomState{ZoomMode::Manual, target.zoom()};
            emit navigationRequested(destination, modifiers);
            return;
        }
#endif
    }

    void clearSearchState() {
        searchResultPages_.clear();
        searchResultBounds_.clear();
        searchByPage_.clear();
        currentSearchResult_ = 0;
        if (area_) area_->viewport()->update();
    }

    void revealSearchResult(SearchResultId id) {
        const auto page = searchResultPages_.constFind(id);
        const auto bounds = searchResultBounds_.constFind(id);
        if (page == searchResultPages_.cend() ||
            bounds == searchResultBounds_.cend() || bounds->isEmpty())
            return;

        const auto rect = pageRect(page.value());
        const auto target = bounds->first().boundingRect();
        const int margin = 12;
        area_->horizontalScrollBar()->setValue(
            qRound(rect.x() + target.left() * scale_ - margin));
        area_->verticalScrollBar()->setValue(
            qRound(rect.y() + target.top() * scale_ - margin));
    }

    static constexpr double pointsToPixels = 96.0 / 72.0;
    static constexpr double minZoom = 0.05;
    static constexpr double maxZoom = 16.0;
    void scheduleRestore() {
        const auto generation = ++restoreGeneration_;
        QTimer::singleShot(0, this, [this, generation] {
            if (generation != restoreGeneration_ || !pending_ || !pdf_ ||
                !isVisible())
                return;

            const auto state = *pending_;
            state_ = state;
            {
                // Do not expose intermediate scrollbar positions to the TOC
                // and persistence observers during a layout transaction.
                const QSignalBlocker horizontal(area_->horizontalScrollBar());
                const QSignalBlocker vertical(area_->verticalScrollBar());
                relayout();
                moveTo(state.anchor);
            }

            // Range updates may cause a viewport resize and another callback.
            if (generation == restoreGeneration_) pending_.reset();
            emit stateChanged();
        });
    }

    void relayout() {
        if (!pdf_) return;

        scale_ =
            pointsToPixels * std::clamp(state_.zoom.factor, minZoom, maxZoom);
        const auto size =
            pageSizes_[std::clamp(state_.anchor.page, 0, pageCount() - 1)];
        if (state_.zoom.mode != ZoomMode::Manual) {
            scale_ =
                std::max(1, area_->viewport()->width() - 24) / size.width();
            if (state_.zoom.mode == ZoomMode::FitPage)
                scale_ = std::min(
                    scale_, std::max(1, area_->viewport()->height() - 24) /
                                size.height());
        }

        layoutWidth_ = std::max(double(area_->viewport()->width()),
                                maxPageWidth_ * scale_ + 24);
        const double height =
            pageHeights_.last() * scale_ + 12 * (pageCount() + 1);
        area_->horizontalScrollBar()->setRange(
            0, std::max(0, int(std::ceil(layoutWidth_)) -
                               area_->viewport()->width()));
        area_->verticalScrollBar()->setRange(
            0,
            std::max(0, int(std::ceil(height)) - area_->viewport()->height()));
        area_->horizontalScrollBar()->setPageStep(area_->viewport()->width());
        area_->verticalScrollBar()->setPageStep(area_->viewport()->height());
        area_->verticalScrollBar()->setSingleStep(40);
        area_->viewport()->update();
    }

    void moveTo(Anchor anchor) {
        if (pageSizes_.isEmpty()) return;

        anchor.page = std::clamp(anchor.page, 0, pageCount() - 1);
        const auto rect = pageRect(anchor.page);
        area_->horizontalScrollBar()->setValue(
            qRound(rect.x() + anchor.position.x() * rect.width()));
        // A negative anchor represents this page's top margin. Scaling it
        // must not move the viewport back into the preceding page.
        area_->verticalScrollBar()->setValue(qRound(std::max(
            rect.y() - 12, rect.y() + anchor.position.y() * rect.height())));

        area_->viewport()->update();
    }

    QRectF pageRect(int page) const {
        const auto size = pageSizes_[page] * scale_;
        return {(layoutWidth_ - size.width()) / 2,
                12 + pageHeights_[page] * scale_ + 12 * page, size.width(),
                size.height()};
    }

    int pageAtY(double y) const {
        // Ignore a subpixel sliver at the previous page's bottom. Gaps
        // belong to the next page, including when the last page fits exactly.
        int first = 0, last = pageCount() - 1;
        while (first < last) {
            const int middle = first + (last - first) / 2;
            if (pageRect(middle).bottom() <= y + .5)
                first = middle + 1;
            else
                last = middle;
        }

        return first;
    }

    void paint() {
        QPainter painter(area_->viewport());
        painter.fillRect(area_->viewport()->rect(),
                         palette().brush(QPalette::Dark));
        if (!pdf_) return;

        const QPointF offset(area_->horizontalScrollBar()->value(),
                             area_->verticalScrollBar()->value());
        const QRectF visible(offset, area_->viewport()->size());
        for (int i = pageAtY(visible.top()); i < pageCount(); ++i) {
            const auto page = pageRect(i);
            if (page.top() > visible.bottom()) break;

            const auto rect = page.translated(-offset);
            const double dpr = area_->devicePixelRatioF();
            QSize pixels = (rect.size() * dpr).toSize().expandedTo(QSize(1, 1));
            // Bound a single render at extreme zoom levels.
            if (pixels.width() > 4096 || pixels.height() > 4096)
                pixels.scale(4096, 4096, Qt::KeepAspectRatio);

            auto *cached = images_.object(i);
            QImage image;
            const bool preview = resizeTimer_.isActive() || gestureZoom_;
            if (cached && (cached->pixels == pixels || preview))
                image = cached->image;
            else if (preview) {
                // A newly exposed page will be rendered after the gesture.
                painter.fillRect(rect, inverted_ ? Qt::black : Qt::white);
                continue;
            } else {
                const auto rendered = pdf_->document.render(i, pixels);
                if (rendered.isNull()) continue;

                image = QImage(pixels, QImage::Format_RGB32);
                image.fill(Qt::white);
                {
                    QPainter compositor(&image);
                    compositor.drawImage(QPoint(), rendered);
                }
                if (inverted_) image.invertPixels(QImage::InvertRgb);
                if (!image.isNull())
                    images_.insert(
                        i, new RenderedPage{image, pixels},
                        std::max(1, int(image.sizeInBytes() / 1024)));
            }

            painter.drawImage(rect, image);
            const auto highlights = searchByPage_.constFind(i);
            if (highlights != searchByPage_.cend()) {
                painter.save();
                painter.translate(rect.topLeft());
                painter.scale(scale_, scale_);
                painter.setPen(Qt::NoPen);
                for (auto id : highlights.value()) {
                    const auto bounds = searchResultBounds_.constFind(id);
                    if (bounds == searchResultBounds_.cend()) continue;

                    QColor color = inverted_
                                       ? QColor(255, 224, 64)
                                       : palette().color(QPalette::Highlight);
                    color.setAlpha(id == currentSearchResult_ ? 160 : 70);
                    painter.setBrush(color);
                    for (const auto &polygon : bounds.value())
                        painter.drawPolygon(polygon);
                }
                painter.restore();
            }
            if (selection_ && selectionPage_ == i) {
                painter.save();
                painter.translate(rect.topLeft());
                painter.scale(scale_, scale_);
                QColor color = palette().color(QPalette::Highlight);
                color.setAlpha(90);
                painter.setBrush(color);
                painter.setPen(Qt::NoPen);
                for (const auto &polygon : selection_->bounds())
                    painter.drawPolygon(polygon);
                painter.restore();
            }
        }
    }

    QAbstractScrollArea *area_;
    SearchWorker *searchWorker_ = nullptr;
    quint64 searchGeneration_ = 0;
    quint64 terminalGeneration_ = 0;
    QHash<SearchResultId, int> searchResultPages_;
    QHash<SearchResultId, QList<QPolygonF>> searchResultBounds_;
    QHash<int, QVector<SearchResultId>> searchByPage_;
    SearchResultId currentSearchResult_ = 0;
    PdfRevision revision_;
    std::unique_ptr<LoadedPdf> pdf_;
    ViewState state_;
    std::optional<ViewState> pending_;
    quint64 restoreGeneration_ = 0;
    bool inverted_ = false;
    QVector<QSizeF> pageSizes_;
    QVector<double> pageHeights_; // Unscaled cumulative heights, starting at 0.
    double maxPageWidth_ = 0;
    double layoutWidth_ = 0;
    QTimer resizeTimer_;
    double scale_ = pointsToPixels;
    QCache<int, RenderedPage> images_;
    std::optional<QPdfSelection> selection_;
    int selectionPage_ = -1;
    PointerTool tool_ = PointerTool::Browse;
    QVector<DocumentKeyBinding> keyBindings_ = defaultDocumentBindings();
    std::optional<PointerPress> press_;
    std::optional<double> middleDragY_;
    QPointF middleDragStart_;
    std::optional<GestureZoom> gestureZoom_;
    QTimer zoomFrame_, zoomIdle_;
};

SearchWorker::SearchWorker(LinuxPdfView *owner, QByteArray bytes,
                           SearchRequest request, quint64 generation)
    : owner_(owner), bytes_(std::move(bytes)), request_(std::move(request)),
      generation_(generation) {}

void SearchWorker::run() {
    LoadedPdf pdf(bytes_);
    if (cancelled_.loadAcquire()) return;

    if (!pdf.ready() || pdf.document.pageCount() <= 0) {
        SearchUpdate update;
        update.error = pdf.document.pageCount() <= 0
                           ? QStringLiteral("This PDF contains no pages.")
                           : loadError(pdf);
        QMetaObject::invokeMethod(
            owner_,
            [owner = owner_, generation = generation_,
             update = std::move(update)]() mutable {
                owner->receiveSearchUpdate(generation, std::move(update));
            },
            Qt::QueuedConnection);
        return;
    }

    const int pageCount = pdf.document.pageCount();
    const int origin = std::clamp(request_.originPage, 0, pageCount - 1);
    const auto caseSensitivity =
        request_.matchCase ? Qt::CaseSensitive : Qt::CaseInsensitive;
    const int maxResults = std::max(1, request_.maxResults);
    QVector<SearchResult> pending;
    QVector<QList<QPolygonF>> pendingBounds;
    SearchResultId nextId = 1;
    bool capped = false;
    bool truncated = false;

    auto post = [&](bool finished, bool truncatedNow) {
        if (cancelled_.loadAcquire()) return;

        SearchUpdate update;
        update.results = std::move(pending);
        update.bounds = std::move(pendingBounds);
        update.finished = finished;
        update.truncated = truncatedNow;
        pending = {};
        pendingBounds = {};
        QMetaObject::invokeMethod(
            owner_,
            [owner = owner_, generation = generation_,
             update = std::move(update)]() mutable {
                owner->receiveSearchUpdate(generation, std::move(update));
            },
            Qt::QueuedConnection);
    };

    for (int offset = 0; offset < pageCount; ++offset) {
        if (cancelled_.loadAcquire()) return;

        const int page = (origin + offset) % pageCount;
        const QString text = pdf.document.getAllText(page).text();
        if (text.isEmpty()) continue;

        int from = 0;
        int ordinal = 0;
        while (true) {
            if (cancelled_.loadAcquire()) return;

            const int start = static_cast<int>(
                text.indexOf(request_.pattern, from, caseSensitivity));
            if (start < 0) break;
            if (capped) {
                truncated = true;
                break;
            }

            const auto selection = pdf.document.getSelectionAtIndex(
                page, start, static_cast<int>(request_.pattern.size()));
            if (!selection.isValid() ||
                selection.text().compare(request_.pattern, caseSensitivity) !=
                    0) {
                from = start + 1;
                continue;
            }

            const int matchedSize = static_cast<int>(
                std::max<qsizetype>(1, selection.text().size()));
            const int contextStart = std::max(0, start - 64);
            SearchResult result;
            result.id = nextId++;
            result.page = page;
            result.indexOnPage = ordinal++;
            result.text = selection.text();
            result.contextBefore = text.mid(contextStart, start - contextStart);
            result.contextAfter = text.mid(start + matchedSize, 64);
            pending.append(std::move(result));
            pendingBounds.append(selection.bounds());

            if (pending.size() >= 100) post(false, false);
            if (nextId - 1 >= static_cast<SearchResultId>(maxResults))
                capped = true;
            from = start + matchedSize;
        }

        if (truncated) break;
        if (!pending.isEmpty()) post(false, false);
    }

    if (cancelled_.loadAcquire()) return;
    post(true, truncated);
}
} // namespace

std::unique_ptr<PdfView> createPdfView() {
    return std::make_unique<LinuxPdfView>();
}
