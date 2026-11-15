#pragma once

#include "documents/pdf_document.h"

#import <PDFKit/PDFKit.h>

// Read-only PDFKit objects. Pages refuse form editing and render thumbnails
// through the same color inversion switch as the page views.
@interface ReadOnlyPDFDocument : PDFDocument
@property(atomic) BOOL inverted;
@end

@interface ReadOnlyPDFPage : PDFPage
@end

// Opens an independent native document while retaining shared immutable bytes.
ReadOnlyPDFDocument *makeDocument(const QByteArray &bytes);

// Opens the revision bytes on the caller's thread for background rasterizing.
// The revision keeps the backing bytes alive for as long as PDFKit needs them.
PDFDocument *makeRasterDocument(PdfRevision revision);
