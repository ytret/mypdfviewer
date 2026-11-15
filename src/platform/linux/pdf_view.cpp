#include "documents/file_snapshot.h"
#include "pdf_view.h"
#include <QAbstractScrollArea>
#include <QApplication>
#include <QBuffer>
#include <QCache>
#include <QClipboard>
#include <QMouseEvent>
#include <QPainter>
#include <QPdfBookmarkModel>
#include <QPdfDocument>
#include <QPdfLinkModel>
#include <QScrollBar>
#include <QSignalBlocker>
#include <QTimer>
#include <QVBoxLayout>
#include <QWheelEvent>
#include <algorithm>
#include <cmath>

namespace {
// The buffer must outlive the document, including when a revision is replaced.
struct LoadedPdf {
    QBuffer buffer;
    QPdfDocument document;
    explicit LoadedPdf(const QByteArray &bytes) {
        buffer.setData(bytes);
        buffer.open(QIODevice::ReadOnly);
        document.load(&buffer);
    }
    bool ready() const {
        return document.status() == QPdfDocument::Status::Ready;
    }
};

QString loadError(const LoadedPdf &pdf) {
    if (pdf.document.error() == QPdfDocument::Error::IncorrectPassword)
        return "Password-protected PDFs are unsupported.";

    return "Qt PDF could not load this file as a PDF.";
}

QVector<QSizeF> measurePageSizes(const LoadedPdf &pdf) {
    const int count = pdf.document.pageCount();
    QVector<QSizeF> sizes;
    sizes.reserve(count);
    for (int page = 0; page < count; ++page)
        sizes.append(pdf.document.pagePointSize(page));

    return sizes;
}

// PDFium resolves each outline destination by searching its page list, and
// that list only fills in as page dictionaries are parsed. On a large manual
// the bookmark model therefore spends many seconds re-walking the page tree
// unless every page has been measured once beforehand. Metadata preparation
// now measures the pages first, and the view that attaches the prepared
// revision reuses those measurements instead of parsing every page
// dictionary a second time.
//
// The entry is keyed by the prepared revision itself, so another revision can
// never inherit stale geometry, and it holds only page sizes. Metadata
// preparation and attachment both run on the GUI thread.
struct PreparedPageSizes {
    std::weak_ptr<const PdfDocument> revision;
    QVector<QSizeF> sizes;
};
std::optional<PreparedPageSizes> preparedPageSizes;

QVector<QSizeF> preparedPageSizesFor(const PdfRevision &revision) {
    if (!preparedPageSizes) return {};
    if (preparedPageSizes->revision.expired()) {
        preparedPageSizes.reset();
        return {};
    }
    if (preparedPageSizes->revision.lock() != revision) return {};

    // QVector copies share data, so repeated attachments are cheap.
    return preparedPageSizes->sizes;
}

struct RenderedPage {
    QImage image;
    QSize pixels;
};

class LinuxPdfView final : public PdfView {
  public:
    LinuxPdfView() : area_(new QAbstractScrollArea(this)), images_(64 * 1024) {
        auto *layout = new QVBoxLayout(this);
        layout->setContentsMargins(0, 0, 0, 0);
        layout->addWidget(area_);
        area_->setFocusPolicy(Qt::StrongFocus);
        area_->viewport()->setCursor(Qt::ClosedHandCursor);
        area_->viewport()->installEventFilter(this);
        area_->installEventFilter(this);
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

    void focusDocument() override { area_->setFocus(); }

    void focusControl(QWidget *control) override { control->setFocus(); }

    void copySelection() override {
        if (selection_) selection_->copyToClipboard();
    }

  protected:
    bool eventFilter(QObject *object, QEvent *event) override {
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
        QPdfLinkModel links;
        links.setDocument(&pdf_->document);
        links.setPage(page);
        auto link = links.linkAt(point);
        if (!link.isValid() || link.page() < 0 || link.page() >= pageCount())
            return;

        const auto size = pageSizes_[link.page()];
        Destination destination{{link.page(),
                                 {link.location().x() / size.width(),
                                  link.location().y() / size.height()}},
                                {}};
        if (link.zoom() > 0)
            destination.zoom = ZoomState{ZoomMode::Manual, link.zoom()};

        emit navigationRequested(destination, modifiers);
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
    std::optional<PointerPress> press_;
    std::optional<double> middleDragY_;
    QPointF middleDragStart_;
    std::optional<GestureZoom> gestureZoom_;
    QTimer zoomFrame_, zoomIdle_;
};
} // namespace

PdfRevision preparePdfDocument(const QString &path, RevisionId revision,
                               QString &error) {
    auto snapshot = readFileSnapshot(path);
    error = snapshot.error;
    if (!error.isEmpty()) return {};

    return preparePdfDocumentBytes(std::move(snapshot.bytes), revision, error);
}

PdfRevision preparePdfDocumentBytes(QByteArray bytes, RevisionId revision,
                                    QString &error) {
    error.clear();
    LoadedPdf pdf(bytes);
    if (!pdf.ready()) {
        error = loadError(pdf);
        return {};
    }

    if (!pdf.document.pageCount()) {
        error = "This PDF contains no pages.";
        return {};
    }

    // Measure every page before extracting the outline: PDFium resolves each
    // outline destination through its page list, which stays incomplete until
    // the page dictionaries have been parsed.
    auto sizes = measurePageSizes(pdf);
    QVector<QString> labels;
    for (int i = 0; i < pdf.document.pageCount(); ++i)
        labels.append(pdf.document.pageLabel(i));

    QPdfBookmarkModel bookmarks;
    bookmarks.setDocument(&pdf.document);
    quint64 id = 0;
    auto extract = [&](auto &&self, QModelIndex parent,
                       int depth) -> QVector<OutlineNode> {
        QVector<OutlineNode> nodes;
        if (depth > 128) return nodes;

        for (int row = 0; row < bookmarks.rowCount(parent); ++row) {
            const auto index = bookmarks.index(row, 0, parent);
            auto data = [&](QPdfBookmarkModel::Role role) {
                return index.data(int(role));
            };
            const int page = data(QPdfBookmarkModel::Role::Page).toInt();
            std::optional<Destination> destination;
            if (page >= 0 && page < sizes.size()) {
                const auto size = sizes[page];
                const auto location =
                    data(QPdfBookmarkModel::Role::Location).toPointF();
                destination = Destination{{page,
                                           {location.x() / size.width(),
                                            location.y() / size.height()}},
                                          {}};
                const double zoom =
                    data(QPdfBookmarkModel::Role::Zoom).toDouble();
                if (zoom > 0)
                    destination->zoom = ZoomState{ZoomMode::Manual, zoom};
            }

            nodes.append({++id, data(QPdfBookmarkModel::Role::Title).toString(),
                          destination, self(self, index, depth + 1)});
        }

        return nodes;
    };

    auto outline = extract(extract, {}, 0);
    auto prepared = std::make_shared<const PdfDocument>(
        revision, std::move(bytes), std::move(labels), std::move(outline));
    preparedPageSizes = PreparedPageSizes{prepared, std::move(sizes)};

    return prepared;
}

std::unique_ptr<PdfView> createPdfView() {
    return std::make_unique<LinuxPdfView>();
}
