#pragma once

#include "documents/pdf_document.h"
#include "pdf_view.h"

#import <AppKit/AppKit.h>
#import <PDFKit/PDFKit.h>

#include <optional>

@class ReadOnlyPDFView;

// Relaying out every page in a large continuous document on each mouse event
// blocks AppKit's resize loop. Keep the native layout frozen during the drag.
// Compose the visible pages at the new size, then hand back to PDFKit once.
@interface ResizePreview : NSView
@property(nonatomic, copy) std::optional<Anchor> (^anchorSource)(void);
- (instancetype)initWithPDFView:(ReadOnlyPDFView *)view
                          state:(const ViewState &)state;
- (void)resizeTo:(NSSize)size;
- (void)prepareInteractiveZoom:(PdfRevision)revision;
- (void)finishInteractiveZoom;
- (NSRect)frameForPageAtIndex:(NSUInteger)index;
- (void)zoomTo:(double)scale around:(NSPoint)point;
@end
