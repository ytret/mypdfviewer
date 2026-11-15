#pragma once

#include "documents/pdf_document.h"

#import <AppKit/AppKit.h>
#import <PDFKit/PDFKit.h>

// A raster of one page, or of the crop of it the reader is looking at, kept as
// either a CGImage or an IOSurface that the compositor can reuse.
@interface NativePageImage : NSObject
@property(nonatomic, strong) id pixels;
@property(nonatomic, strong) NSColorSpace *colorSpace;
@property(nonatomic) double requestedScale;
@property(nonatomic) double rasterScale;
@property(nonatomic) CGRect bounds;
// Display rect this raster covers, normalized to the page with a top-left
// origin. A whole page is {0, 0, 1, 1}; a sharp crop is smaller.
@property(nonatomic) CGRect covered;
@property(nonatomic) BOOL inverted;
@end

// Only the worker queue opens and renders this copy of the document. It
// shares immutable PDF bytes with the reader and owns its own page objects.
@interface PageRasterSource : NSObject
- (instancetype)initWithRevision:(PdfRevision)revision;
- (BOOL)hasRevision:(const PdfRevision &)revision;
- (NativePageImage *)previewRasterAtIndex:(NSUInteger)index
                                    scale:(double)scale
                               colorSpace:(NSColorSpace *)colorSpace
                                 inverted:(BOOL)inverted;
// Display-oriented tile with a bottom-left origin, used during zoom.
- (id)zoomTileAtIndex:(NSUInteger)index
                 rect:(NSRect)tile
                scale:(double)scale
           colorSpace:(NSColorSpace *)space
             inverted:(BOOL)inverted;
// Device-resolution crop of one page for the area the reader is looking at.
// `covered` is normalized to the page with a top-left origin; the result
// reports the rect it actually rendered after fitting the raster budget.
- (NativePageImage *)previewSliceAtIndex:(NSUInteger)index
                                   scale:(double)scale
                          normalizedRect:(CGRect)covered
                              colorSpace:(NSColorSpace *)colorSpace
                                inverted:(BOOL)inverted;
@end
