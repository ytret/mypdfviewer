// Loads a revision from bytes, measures its pages, and extracts the outline.
// Qt PDF specifics live here so the view only deals with prepared revisions.
#include "pdf_document.h"

#include "documents/file_snapshot.h"

#include <QPdfBookmarkModel>
#include <algorithm>
#include <memory>
#include <optional>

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

namespace {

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

} // namespace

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
