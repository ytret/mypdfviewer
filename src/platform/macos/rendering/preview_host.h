#pragma once
#include "documents/pdf_document.h"
#include "platform/macos/view/scroll_session.h"
#import <AppKit/AppKit.h>
#import <PDFKit/PDFKit.h>

std::vector<preview::PageLayout> CapturePreviewLayouts(PDFView *view);

// Opaque sibling surface installed above the frozen native PDFView.
@interface PreviewHost : NSView
- (instancetype)initWithFrame:(NSRect)frame revision:(PdfRevision)revision;
// Geometry is captured after PDFKit layout, never during active scrolling.
- (void)setPageLayouts:(std::vector<preview::PageLayout>)pages;
- (void)updateOffset:(preview::Point)offset
            viewport:(preview::Size)viewport
               scale:(double)scale
          colorSpace:(NSColorSpace *)space
            inverted:(BOOL)inverted
          generation:(std::uint64_t)generation
         towardFirst:(BOOL)towardFirst;
// Capture line highlights in page-relative coordinates, independent of scroll.
- (void)updateSelectionFromView:(PDFView *)view;
// Mirror full-text search matches onto the preview pages. Rectangles are
// page-relative, so scrolling and zoom previews keep them in place.
- (void)updateSearchHighlightsFromView:(PDFView *)view
                            selections:(NSArray<PDFSelection *> *)selections
                               current:(PDFSelection *)current;
// Recolor the existing mirrored rectangles without resolving page geometry.
- (void)setCurrentSearchHighlight:(PDFSelection *)current;
- (void)setHandoffFailed:(BOOL)failed;
- (void)purgeRasterCache;
// Displayed page bounds in this surface's top-left coordinates.
- (NSRect)frameForPageAtIndex:(NSUInteger)index;
@property(nonatomic, copy) void (^pagesReady)(void);
@property(nonatomic, readonly) NSUInteger displayedPageCount;
@property(nonatomic, readonly) NSUInteger cachedRasterBytes;
// Number of device-resolution crops rendered for the reading area. Stays flat
// while the reader moves inside a cached crop.
@property(nonatomic, readonly) NSUInteger renderedCrops;
@property(nonatomic, copy) void (^rasterFailed)(std::uint64_t generation);
@end
