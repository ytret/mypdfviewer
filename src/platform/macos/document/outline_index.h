#pragma once

#include <QByteArray>
#include <QHash>
#include <set>

#import <CoreGraphics/CoreGraphics.h>

// Short-lived index for metadata extraction. All references belong to the
// caller's CGPDFDocument; no PDFKit page objects are constructed here.
class OutlinePageIndex {
  public:
    explicit OutlinePageIndex(CGPDFDocumentRef document);
    int page(CGPDFDictionaryRef outline) const;

  private:
    bool readPages(CGPDFDictionaryRef node, int &number, int depth = 0);
    QHash<CGPDFDictionaryRef, int> pages_;
    CGPDFDictionaryRef names_ = nullptr;
    CGPDFDictionaryRef legacyNames_ = nullptr;
    std::set<CGPDFDictionaryRef> visited_;
};
