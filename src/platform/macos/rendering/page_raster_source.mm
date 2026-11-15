#include "page_raster.h"
#include "page_raster_source.h"
#include "platform/macos/document/read_only_pdf_document.h"

#include <algorithm>
#include <cmath>
#include <utility>

@implementation NativePageImage
@end

// Only the worker queue opens and renders this copy of the document. It
// shares immutable PDF bytes with the reader and owns its own page objects.
@implementation PageRasterSource {
    PdfRevision _revision;
    PDFDocument *_document;
}
- (instancetype)initWithRevision:(PdfRevision)revision {
    if ((self = [super init])) _revision = std::move(revision);
    return self;
}
- (BOOL)hasRevision:(const PdfRevision &)revision {
    return _revision == revision;
}
- (NativePageImage *)previewRasterAtIndex:(NSUInteger)index
                                    scale:(double)scale
                               colorSpace:(NSColorSpace *)space
                                 inverted:(BOOL)inverted {
    if (!_document) _document = makeRasterDocument(_revision);
    PDFPage *page = [_document pageAtIndex:index];

    if (!page || !page.pageRef) return nil;
    NSRect bounds = [page boundsForBox:kPDFDisplayBoxCropBox];
    int rotation = (page.rotation % 360 + 360) % 360;

    if (rotation % 90) return nil;
    NSSize size = bounds.size;

    if (rotation == 90 || rotation == 270) std::swap(size.width, size.height);
    double density = scale;
    auto draw = ^(CGContextRef context) {
      alignPageRasterTransform(context);
      CGContextConcatCTM(context, CGPDFPageGetDrawingTransform(
                                      page.pageRef, kCGPDFCropBox,
                                      CGRectMake(0, 0, size.width, size.height),
                                      0, true));
      CGContextDrawPDFPage(context, page.pageRef);

      if (inverted) invertBitmap(context);
    };
    // Full-density contents are bottom-left anchored in a rounded page
    // layer. An extra ceiling row would shift every baseline from its top.
    NSSize bitmapSize = size;
    if (!rasterOverBudget(size.width * scale, size.height * scale))
        bitmapSize.height = std::round(size.height * scale) / scale;
    id pixels = drawScrollPageSurface(bitmapSize, density, space, draw);

    if (!pixels)
        pixels = CFBridgingRelease(
            drawPageImage(bitmapSize, density, space.CGColorSpace, draw));

    if (!pixels) return nil;
    NativePageImage *raster = [NativePageImage new];
    raster.pixels = pixels;
    raster.bounds = CGRectMake(0, 0, size.width, size.height);
    raster.covered = CGRectMake(0, 0, 1, 1);
    raster.rasterScale = density;
    raster.requestedScale = scale;
    raster.colorSpace = space;
    raster.inverted = inverted;

    return raster;
}
- (id)zoomTileAtIndex:(NSUInteger)index
                 rect:(NSRect)tile
                scale:(double)scale
           colorSpace:(NSColorSpace *)space
             inverted:(BOOL)inverted {
    if (!_document) _document = makeRasterDocument(_revision);
    PDFPage *page = [_document pageAtIndex:index];
    if (!page.pageRef) return nil;
    NSSize size = [page boundsForBox:kPDFDisplayBoxCropBox].size;
    if (page.rotation % 180) std::swap(size.width, size.height);
    return CFBridgingRelease(drawPageImage(
        tile.size, scale, space.CGColorSpace, ^(CGContextRef context) {
          CGContextTranslateCTM(context, -tile.origin.x, -tile.origin.y);
          alignPageRasterTransform(context);
          CGContextConcatCTM(
              context, CGPDFPageGetDrawingTransform(
                           page.pageRef, kCGPDFCropBox,
                           CGRectMake(0, 0, size.width, size.height), 0, true));
          CGContextDrawPDFPage(context, page.pageRef);
          if (inverted) invertBitmap(context);
        }));
}
- (NativePageImage *)previewSliceAtIndex:(NSUInteger)index
                                   scale:(double)scale
                          normalizedRect:(CGRect)covered
                              colorSpace:(NSColorSpace *)space
                                inverted:(BOOL)inverted {
    if (!_document) _document = makeRasterDocument(_revision);
    PDFPage *page = [_document pageAtIndex:index];

    if (!page || !page.pageRef) return nil;
    const NSRect bounds = [page boundsForBox:kPDFDisplayBoxCropBox];
    const int rotation = (page.rotation % 360 + 360) % 360;

    if (rotation % 90) return nil;
    NSSize size = bounds.size;

    if (rotation == 90 || rotation == 270) std::swap(size.width, size.height);
    if (size.width <= 0 || size.height <= 0) return nil;
    const NSRect page_ = NSMakeRect(0, 0, size.width, size.height);
    NSRect slice =
        NSIntersectionRect(NSMakeRect(covered.origin.x * size.width,
                                      covered.origin.y * size.height,
                                      covered.size.width * size.width,
                                      covered.size.height * size.height),
                           page_);

    if (NSWidth(slice) < 1 || NSHeight(slice) < 1) return nil;
    // Keep the whole visible patch at the requested density and give up page
    // area instead; shrinking the bitmap would blur exactly what the reader is
    // looking at.
    for (int i = 0; i < 12; ++i) {
        const double px = std::ceil(NSWidth(slice) * scale);
        const double py = std::ceil(NSHeight(slice) * scale);

        if (!rasterOverBudget(px, py)) break;
        const double shrink =
            std::min({0.9, rasterMaxSide / px, rasterMaxSide / py,
                      std::sqrt((rasterMaxPixels - 16384) / (px * py))});
        slice = NSInsetRect(slice, NSWidth(slice) * (1 - shrink) / 2,
                            NSHeight(slice) * (1 - shrink) / 2);

        if (NSWidth(slice) < 8 || NSHeight(slice) < 8) return nil;
    }
    double density = scale;
    // The display-oriented drawing keeps the top-left origin of `slice`; the
    // bitmap origin is its bottom-left corner in PDF coordinates.
    const double sliceTop = size.height - NSMaxY(slice);
    auto draw = ^(CGContextRef context) {
      // Align the display-oriented tile before PDFKit's page transform, just
      // like drawPage:toContext:. Crop-box offsets can be fractional pixels.
      CGContextTranslateCTM(context, -NSMinX(slice), -sliceTop);
      alignPageRasterTransform(context);
      CGContextConcatCTM(context, CGPDFPageGetDrawingTransform(
                                      page.pageRef, kCGPDFCropBox,
                                      CGRectMake(0, 0, size.width, size.height),
                                      0, true));
      CGContextDrawPDFPage(context, page.pageRef);

      if (inverted) invertBitmap(context);
    };
    // Match the rounded layer height, including the final partial tile.
    // Ceil adds a row at its top in the bottom-up bitmap and shifts glyphs
    // below this boundary relative to the full tiles above it.
    const NSSize sliceSize =
        NSMakeSize(NSWidth(slice), std::round(NSHeight(slice) * scale) / scale);
    id pixels = drawScrollPageSurface(sliceSize, density, space, draw);

    if (!pixels)
        pixels = CFBridgingRelease(
            drawPageImage(sliceSize, density, space.CGColorSpace, draw));

    if (!pixels) return nil;
    NativePageImage *raster = [NativePageImage new];
    raster.pixels = pixels;
    raster.bounds = CGRectMake(0, 0, sliceSize.width, sliceSize.height);
    raster.covered =
        CGRectMake(NSMinX(slice) / size.width, NSMinY(slice) / size.height,
                   NSWidth(slice) / size.width, NSHeight(slice) / size.height);
    raster.rasterScale = density;
    raster.requestedScale = scale;
    raster.colorSpace = space;
    raster.inverted = inverted;

    return raster;
}

@end
