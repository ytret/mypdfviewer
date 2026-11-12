#pragma once

#include <QByteArray>
#include <QHash>
#include <QPointF>
#include <QRegularExpression>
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
          labels_(std::move(labels)), outline_(std::move(outline)) {
        for (int i = 0; i < labels_.size(); ++i)
            labelPages_[labels_[i]].append(i);
    }

    std::optional<PageIndex> resolvePage(QString input, QString &error) const {
        error.clear();

        input = input.trimmed();
        if (!input.startsWith('#')) {
            auto found = labelPages_.constFind(input);
            if (found != labelPages_.cend()) {
                if (found->size() == 1) return found->first();
                error = "Ambiguous page label. Use #N for a physical page.";
                return {};
            }
        } else
            input.remove(0, 1);

        bool ok = false;
        int physical = input.toInt(&ok);
        if (ok && QRegularExpression("^[0-9]+$").match(input).hasMatch() &&
            physical >= 1 && physical <= pageCount())
            return physical - 1;
        error = "Unknown page label or page out of range. Use #N for a "
                "physical page.";
        return {};
    }

  private:
    QHash<QString, QVector<PageIndex>> labelPages_;
    RevisionId revision_;
    QByteArray bytes_;
    QVector<QString> labels_;
    QVector<OutlineNode> outline_;
};

using PdfRevision = std::shared_ptr<const PdfDocument>;
PdfRevision preparePdfDocument(const QString &path, RevisionId revision,
                               QString &error);

// Immutable bytes may be read off-thread; all PDFKit work stays on the GUI
// thread.
PdfRevision preparePdfDocumentBytes(QByteArray bytes, RevisionId revision,
                                    QString &error);
