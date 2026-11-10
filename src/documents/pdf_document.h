#pragma once

#include <QByteArray>
#include <QPointF>
#include <QString>
#include <QVector>
#include <memory>
#include <optional>

using RevisionId = quint64;
using PageIndex = int;

// Top-left of the viewport relative to the displayed (rotation included) crop
// box. x grows right, y grows down. Margins may give values outside [0, 1].
struct Anchor {
    PageIndex page = 0;
    QPointF position;
};
enum class ZoomMode { FitWidth, FitPage, Manual };
struct ZoomState {
    ZoomMode mode = ZoomMode::FitWidth;
    double factor = 1.0;
};
enum class AppearanceMode { FollowSystem, Normal, Inverted };
struct ViewState {
    Anchor anchor;
    ZoomState zoom;
    AppearanceMode appearance = AppearanceMode::FollowSystem;
};
struct Destination {
    Anchor anchor;
    std::optional<ZoomState> zoom;
};
struct OutlineNode {
    quint64 id = 0; // Only valid within this revision.
    QString title;
    std::optional<Destination> destination;
    QVector<OutlineNode> children;
};

// Immutable PDF bytes and revision-local metadata. No native object crosses
// this boundary. Call preparePdfDocument on the GUI thread (PDFKit metadata).
class PdfDocument final {
  public:
    RevisionId revision() const { return revision_; }
    const QByteArray &bytes() const { return bytes_; }
    const QVector<QString> &pageLabels() const { return labels_; }
    const QVector<OutlineNode> &outline() const { return outline_; }
    int pageCount() const { return labels_.size(); }

    PdfDocument(RevisionId revision, QByteArray bytes, QVector<QString> labels,
                QVector<OutlineNode> outline)
        : revision_(revision), bytes_(std::move(bytes)),
          labels_(std::move(labels)), outline_(std::move(outline)) {}

  private:
    RevisionId revision_;
    QByteArray bytes_;
    QVector<QString> labels_;
    QVector<OutlineNode> outline_;
};
using PdfRevision = std::shared_ptr<const PdfDocument>;
PdfRevision preparePdfDocument(const QString &path, RevisionId revision,
                               QString &error);
