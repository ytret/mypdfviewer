#pragma once

#include "documents/pdf_document.h"
#include <QBuffer>
#include <QPdfDocument>
#include <QSizeF>
#include <QString>
#include <QVector>

// Loading and preparation of a page revision from the bytes already held in
// memory. Private to the Linux adapter; the shared interface is pdf_view.h.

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

QString loadError(const LoadedPdf &pdf);

QVector<QSizeF> measurePageSizes(const LoadedPdf &pdf);

// Page geometry measured while preparing `revision`, returned only for that
// revision. Empty when a different document has been prepared since.
QVector<QSizeF> preparedPageSizesFor(const PdfRevision &revision);
