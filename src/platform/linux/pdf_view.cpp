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
#include <QStyleHints>
#include <QTimer>
#include <QVBoxLayout>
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

class LinuxPdfView final : public PdfView {
  public:
    LinuxPdfView() : area_(new QAbstractScrollArea(this)), images_(64 * 1024) {
        auto *layout = new QVBoxLayout(this);
        layout->setContentsMargins(0, 0, 0, 0);
        layout->addWidget(area_);
        area_->setFocusPolicy(Qt::StrongFocus);
        area_->viewport()->installEventFilter(this);
        area_->installEventFilter(this);
        for (auto *bar :
             {area_->verticalScrollBar(), area_->horizontalScrollBar()})
            connect(bar, &QScrollBar::valueChanged, this, [this] {
                area_->viewport()->update();
                emit stateChanged();
            });
        connect(qApp->styleHints(), &QStyleHints::colorSchemeChanged, this,
                [this] {
                    images_.clear();
                    area_->viewport()->update();
                });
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
        revision_ = std::move(revision);
        pdf_ = std::move(candidate);
        selection_.reset();
        images_.clear();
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
        if (pages_.isEmpty()) return result;
        const QPointF origin(area_->horizontalScrollBar()->value(),
                             area_->verticalScrollBar()->value());
        int page = 0;
        while (page + 1 < pages_.size() && pages_[page].bottom() < origin.y())
            ++page;
        const auto rect = pages_[page];
        result.anchor = {page,
                         {(origin.x() - rect.x()) / rect.width(),
                          (origin.y() - rect.y()) / rect.height()}};
        result.zoom.factor = scale_ / pointsToPixels;
        return result;
    }
    void restoreState(const ViewState &state) override {
        state_ = state;
        pending_ = state;
        images_.clear();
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
        images_.clear();
        area_->viewport()->update();
        emit stateChanged();
    }
    void setInverted(bool inverted) override {
        inverted_ = inverted;
        images_.clear();
        area_->viewport()->update();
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
                if (!pending_) pending_ = captureState();
                images_.clear();
                scheduleRestore();
            }
            if (pdf_ && (event->type() == QEvent::MouseButtonPress ||
                         event->type() == QEvent::MouseMove ||
                         event->type() == QEvent::MouseButtonRelease)) {
                auto *mouse = static_cast<QMouseEvent *>(event);
                const QPointF point =
                    mouse->position() +
                    QPointF(area_->horizontalScrollBar()->value(),
                            area_->verticalScrollBar()->value());
                if (event->type() == QEvent::MouseButtonPress &&
                    mouse->button() == Qt::LeftButton) {
                    focusDocument();
                    selection_.reset();
                    selectionPage_ = -1;
                    for (int i = 0; i < pages_.size(); ++i)
                        if (pages_[i].contains(point)) {
                            selectionPage_ = i;
                            break;
                        }
                    selectionStart_ = point;
                    area_->viewport()->update();
                    return true;
                }
                if (selectionPage_ >= 0 &&
                    ((mouse->buttons() & Qt::LeftButton) ||
                     (event->type() == QEvent::MouseButtonRelease &&
                      mouse->button() == Qt::LeftButton &&
                      (point - selectionStart_).manhattanLength() >=
                          QApplication::startDragDistance()))) {
                    const auto top = pages_[selectionPage_].topLeft();
                    selection_ = pdf_->document.getSelection(
                        selectionPage_, (selectionStart_ - top) / scale_,
                        (point - top) / scale_);
                    area_->viewport()->update();
                    return true;
                }
                if (selectionPage_ >= 0 &&
                    event->type() == QEvent::MouseButtonRelease &&
                    mouse->button() == Qt::LeftButton &&
                    (point - selectionStart_).manhattanLength() <
                        QApplication::startDragDistance()) {
                    QPdfLinkModel links;
                    links.setDocument(&pdf_->document);
                    links.setPage(selectionPage_);
                    auto link = links.linkAt(
                        (point - pages_[selectionPage_].topLeft()) / scale_);
                    if (link.isValid() && link.page() >= 0 &&
                        link.page() < pageCount()) {
                        const auto size =
                            pdf_->document.pagePointSize(link.page());
                        Destination destination{
                            {link.page(),
                             {link.location().x() / size.width(),
                              link.location().y() / size.height()}},
                            {}};
                        if (link.zoom() > 0)
                            destination.zoom =
                                ZoomState{ZoomMode::Manual, link.zoom()};
                        emit navigationRequested(destination,
                                                 mouse->modifiers());
                    }
                    return true;
                }
            }
        }
        return PdfView::eventFilter(object, event);
    }

  private:
    static constexpr double pointsToPixels = 96.0 / 72.0;
    void scheduleRestore() {
        const auto generation = ++restoreGeneration_;
        QTimer::singleShot(0, this, [this, generation] {
            if (generation != restoreGeneration_ || !pending_ || !pdf_ ||
                !isVisible())
                return;
            const auto state = *pending_;
            state_ = state;
            relayout();
            moveTo(state.anchor);
            // Range updates may cause a viewport resize and another callback.
            if (generation == restoreGeneration_) pending_.reset();
            emit stateChanged();
        });
    }
    void relayout() {
        if (!pdf_) return;
        scale_ = pointsToPixels * std::clamp(state_.zoom.factor, .05, 16.0);
        const auto size = pdf_->document.pagePointSize(
            std::clamp(state_.anchor.page, 0, pageCount() - 1));
        if (state_.zoom.mode != ZoomMode::Manual) {
            scale_ =
                std::max(1, area_->viewport()->width() - 24) / size.width();
            if (state_.zoom.mode == ZoomMode::FitPage)
                scale_ = std::min(
                    scale_, std::max(1, area_->viewport()->height() - 24) /
                                size.height());
        }
        double width = area_->viewport()->width();
        for (int i = 0; i < pageCount(); ++i)
            width = std::max(
                width, pdf_->document.pagePointSize(i).width() * scale_ + 24);
        pages_.clear();
        double y = 12;
        for (int i = 0; i < pageCount(); ++i) {
            const auto pageSize = pdf_->document.pagePointSize(i) * scale_;
            pages_.append(
                QRectF(QPointF((width - pageSize.width()) / 2, y), pageSize));
            y += pageSize.height() + 12;
        }
        area_->horizontalScrollBar()->setRange(
            0, std::max(0, int(std::ceil(width)) - area_->viewport()->width()));
        area_->verticalScrollBar()->setRange(
            0, std::max(0, int(std::ceil(y)) - area_->viewport()->height()));
        area_->horizontalScrollBar()->setPageStep(area_->viewport()->width());
        area_->verticalScrollBar()->setPageStep(area_->viewport()->height());
        area_->verticalScrollBar()->setSingleStep(40);
        area_->viewport()->update();
    }
    void moveTo(Anchor anchor) {
        if (pages_.isEmpty()) return;
        anchor.page = std::clamp(anchor.page, 0, int(pages_.size()) - 1);
        const auto rect = pages_[anchor.page];
        area_->horizontalScrollBar()->setValue(
            qRound(rect.x() + anchor.position.x() * rect.width()));
        area_->verticalScrollBar()->setValue(
            qRound(rect.y() + anchor.position.y() * rect.height()));
        area_->viewport()->update();
    }
    void paint() {
        QPainter painter(area_->viewport());
        painter.fillRect(area_->viewport()->rect(),
                         palette().brush(QPalette::Dark));
        if (!pdf_) return;
        const QPointF offset(area_->horizontalScrollBar()->value(),
                             area_->verticalScrollBar()->value());
        const QRectF visible(offset, area_->viewport()->size());
        for (int i = 0; i < pages_.size(); ++i) {
            if (!visible.intersects(pages_[i])) continue;
            const auto rect = pages_[i].translated(-offset);
            auto *cached = images_.object(i);
            QImage image;
            if (cached)
                image = *cached;
            else {
                const double dpr = area_->devicePixelRatioF();
                QSize pixels = (rect.size() * dpr).toSize();
                // Bound a single render at extreme zoom levels.
                if (pixels.width() > 4096 || pixels.height() > 4096)
                    pixels.scale(4096, 4096, Qt::KeepAspectRatio);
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
                        i, new QImage(image),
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
    QVector<QRectF> pages_;
    double scale_ = pointsToPixels;
    QCache<int, QImage> images_;
    std::optional<QPdfSelection> selection_;
    int selectionPage_ = -1;
    QPointF selectionStart_;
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
            if (page >= 0 && page < pdf.document.pageCount()) {
                const auto size = pdf.document.pagePointSize(page);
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
    return std::make_shared<const PdfDocument>(
        revision, std::move(bytes), std::move(labels), extract(extract, {}, 0));
}
std::unique_ptr<PdfView> createPdfView() {
    return std::make_unique<LinuxPdfView>();
}
