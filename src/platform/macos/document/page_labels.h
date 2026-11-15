#pragma once

#include <QString>
#include <QVector>
#include <optional>

#import <CoreGraphics/CoreGraphics.h>

// Reads flat catalog label ranges without instantiating PDFKit pages.
// Unsupported or malformed trees fall back to PDFKit at the call site.
std::optional<QVector<QString>> readPageLabels(CGPDFDocumentRef document);
