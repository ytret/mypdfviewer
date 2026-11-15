#pragma once

#include "documents/search.h"

#import <Foundation/Foundation.h>
#import <PDFKit/PDFKit.h>

// Incremental literal search over one PDFDocument. Matching is per page over
// PDFPage.string, so a phrase that crosses a page boundary is never matched.
// The scan yields between pages, which keeps a large manual responsive even
// though PDFKit page text extraction is main-thread work.
//
// The adapter supplies the document and maps each result to a PDFSelection.
// This class owns the scan, the result cap, and truncation detection.
@interface PdfTextSearch : NSObject
- (instancetype)initWithDocument:(PDFDocument *)document
                         request:(SearchRequest)request;

// Results and selections are parallel. Delivered on the main thread.
@property(nonatomic, copy) void (^resultsAdded)
    (QVector<SearchResult> results, NSArray<PDFSelection *> *selections);
// Exactly one terminal callback follows a started search unless it is
// cancelled. Cancellation delivers nothing further.
@property(nonatomic, copy) void (^finished)(bool truncated);

- (void)start;
- (void)cancel;
@end
