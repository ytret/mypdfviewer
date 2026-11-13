#include "page_raster.h"
#include "pdf_support.h"
#include "read_only_pdf_view.h"
#include "resize_preview.h"

#include <algorithm>
#include <cmath>
#include <optional>

#import <QuartzCore/QuartzCore.h>

@implementation ResizePreview {
    __weak ReadOnlyPDFView *_pdf;
    NSRect _viewport;
    NSRect _document;
    NSCache<NSNumber *, CALayer *> *_pages;
    NSCache<NSString *, CALayer *> *_zoomTiles;
    BOOL _interactiveZoom;
    double _rasterScale;
    double _initialScale;
    // Reading position inside the captured document layout. PDFKit's own clip
    // is stale while previews cover it, so the scroll comes from the logical
    // anchor instead of the native document frame.
    double _scrollTop;
    double _scrollLeft;
    NSEdgeInsets _insets;
    ZoomMode _mode;
    NSSize _fitPageSize;
    std::optional<double> _pageLookupTop;
    NSUInteger _firstPage;
}
- (instancetype)initWithPDFView:(ReadOnlyPDFView *)view
                          state:(const ViewState &)state {
    NSClipView *clip = clipView(view);

    if (!view.document || !clip) return nil;
    NSRect viewport = [view convertRect:clip.bounds fromView:clip];

    if (viewport.size.width < 2 || viewport.size.height < 2 ||
        view.scaleFactor <= 0)
        return nil;
    PDFPage *page = [view.document pageAtIndex:state.anchor.page];

    if (!page) return nil;
    const NSRect pageFrame =
        [view convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                 fromPage:page];

    if (NSIsEmptyRect(pageFrame)) return nil;
    if ((self = [super initWithFrame:view.frame])) {
        _pdf = view;
        _mode = state.zoom.mode;
        _viewport = viewport;
        _document = [view convertRect:view.documentView.bounds
                             fromView:view.documentView];
        _initialScale = view.scaleFactor;
        [self seekToAnchor:state.anchor];
        _insets.left = NSMinX(viewport) - NSMinX(view.bounds);
        _insets.right = NSMaxX(view.bounds) - NSMaxX(viewport);
        _insets.top = view.isFlipped ? NSMinY(viewport) - NSMinY(view.bounds)
                                     : NSMaxY(view.bounds) - NSMaxY(viewport);
        _insets.bottom =
            view.bounds.size.height - viewport.size.height - _insets.top;
        _rasterScale = view.window.backingScaleFactor * _initialScale;

        if (_mode == ZoomMode::FitPage) {
            _fitPageSize = pageFrame.size;

            if (_fitPageSize.width <= 0 || _fitPageSize.height <= 0) return nil;
        }

        if (_mode != ZoomMode::Manual) {
            // Leave headroom for widening without rendering a full-screen
            // bitmap on the first drag event of a small window.
            const double maxWidth = view.window.screen.visibleFrame.size.width -
                                    _insets.left - _insets.right;
            _rasterScale *=
                std::clamp(maxWidth / viewport.size.width, 1.0, 1.5);
        }
        _pages = [NSCache new];
        _pages.totalCostLimit = 96 * 1024 * 1024;
        _zoomTiles = [NSCache new];
        _zoomTiles.totalCostLimit = 96 * 1024 * 1024;
        self.wantsLayer = YES;
        self.layer.masksToBounds = YES;
        [view.effectiveAppearance performAsCurrentDrawingAppearance:^{
          self.layer.backgroundColor = view.backgroundColor.CGColor;
        }];
    }

    return self;
}
// The native document frame still carries PDFKit's last synchronized scroll
// position, which lags behind the reader while previews cover the view. Derive
// the scroll from the logical anchor instead; page offsets inside the document
// are unaffected by scrolling.
- (void)seekToAnchor:(const Anchor &)anchor {
    PDFPage *page = [_pdf.document pageAtIndex:anchor.page];

    if (!page) return;
    const NSRect pageFrame =
        [_pdf convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                 fromPage:page];

    if (NSIsEmptyRect(pageFrame)) return;
    const bool flipped = _pdf.isFlipped;
    const double direction = flipped ? 1.0 : -1.0;
    const double documentTop = flipped ? NSMinY(_document) : NSMaxY(_document);
    const double pageTop = flipped ? NSMinY(pageFrame) : NSMaxY(pageFrame);
    _scrollTop = std::clamp(
        direction * (pageTop - documentTop) +
            anchor.position.y() * NSHeight(pageFrame),
        0.0, std::max(0.0, NSHeight(_document) - NSHeight(_viewport)));
    _scrollLeft =
        std::clamp(NSMinX(pageFrame) - NSMinX(_document) +
                       anchor.position.x() * NSWidth(pageFrame),
                   0.0, std::max(0.0, NSWidth(_document) - NSWidth(_viewport)));
}
- (NSView *)hitTest:(NSPoint)point {
    (void)point;

    return nil;
}
- (CALayer *)layerForPage:(PDFPage *)page index:(NSUInteger)index {
    NSNumber *key = @(index);
    CALayer *layer = [_pages objectForKey:key];

    if (layer) return layer;
    NSSize size = [page boundsForBox:kPDFDisplayBoxCropBox].size;

    if (page.rotation % 180) std::swap(size.width, size.height);
    double scale = _rasterScale;
    CGImageRef image = drawPageImage(_pdf, page, size, scale);

    if (!image) return nil;
    layer = [CALayer layer];
    const auto width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    const double usedHeight = size.height * scale / height;
    layer.contentsRect =
        CGRectMake(0, 1 - usedHeight, size.width * scale / width, usedHeight);
    layer.contents = CFBridgingRelease(image);
    [_pages setObject:layer forKey:key cost:width * height * 4];

    return layer;
}
- (void)resizeTo:(NSSize)size {
    [self setFrameSize:size];
    // Follow the reader's anchor while the drag runs; the handoff applies it.
    if (self.anchorSource)
        if (auto anchor = self.anchorSource()) [self seekToAnchor:*anchor];
    PDFView *view = _pdf;
    const double width =
        std::max(1.0, size.width - _insets.left - _insets.right);
    const double height =
        std::max(1.0, size.height - _insets.top - _insets.bottom);
    double ratio = 1.0;

    if (_mode == ZoomMode::FitWidth) ratio = width / _viewport.size.width;
    if (_mode == ZoomMode::FitPage) {
        const auto margins = view.pageBreakMargins;
        const double gutter =
            view.displaysPageBreaks ? margins.left + margins.right : 0;
        ratio =
            std::min({width / _fitPageSize.width, height / _fitPageSize.height,
                      std::max(1.0, width - gutter - 1) /
                          std::max(1.0, NSWidth(_document) - gutter)});
    }
    ratio = std::clamp(ratio, view.minScaleFactor / _initialScale,
                       view.maxScaleFactor / _initialScale);
    // Keep the original top PDF coordinate under the viewport edge. The
    // document ends constrain that anchor in the same way as the clip view.
    const double offset =
        std::clamp(_scrollTop * ratio, 0.0,
                   std::max(0.0, _document.size.height * ratio - height));
    double xOrigin = _insets.left + width / 2 - NSMidX(_viewport) * ratio;

    if (_mode == ZoomMode::Manual) {
        // At fixed zoom keep the left reading coordinate while there is room
        // to pan. Center the document once it fits in the viewport.
        const double extraWidth = width - NSWidth(_document);
        const double scrollX =
            std::clamp(_scrollLeft, 0.0, std::max(0.0, -extraWidth));
        xOrigin = _insets.left + std::max(0.0, extraWidth / 2) - scrollX -
                  NSMinX(_document);
    }
    [self showPagesAtRatio:ratio offset:offset xOrigin:xOrigin height:height];
}
- (void)zoomTo:(double)scale around:(NSPoint)point {
    PDFView *view = _pdf;
    const double ratio = scale / _initialScale;
    const double direction = view.isFlipped ? 1 : -1;
    const double viewportTop =
        view.isFlipped ? NSMinY(_viewport) : NSMaxY(_viewport);
    const double height = NSHeight(_viewport);
    const double width = NSWidth(_viewport);
    // Keep the document point under the cursor fixed. The scroll comes from
    // the logical anchor, not from PDFKit's frozen clip.
    const double cursorTop = direction * (point.y - viewportTop);
    const double offset =
        std::clamp((_scrollTop + cursorTop) * ratio - cursorTop, 0.0,
                   std::max(0.0, NSHeight(_document) * ratio - height));
    const double extraWidth = width - NSWidth(_document) * ratio;
    const double cursorLeft = point.x - NSMinX(_viewport);
    const double scrollX =
        std::clamp((_scrollLeft + cursorLeft) * ratio - cursorLeft, 0.0,
                   std::max(0.0, -extraWidth));
    const double xOrigin = _insets.left + std::max(0.0, extraWidth / 2) -
                           scrollX - NSMinX(_document) * ratio;
    _interactiveZoom = YES;
    // Reuse tiles through small changes, but never magnify a low-density
    // bitmap. Half-octave steps bound both oversampling and cache churn.
    const double density = scale * view.window.backingScaleFactor;
    _rasterScale = std::pow(2.0, std::ceil(2 * std::log2(density)) / 2);
    [self showPagesAtRatio:ratio offset:offset xOrigin:xOrigin height:height];
}
// Tiles use display-oriented page coordinates with a bottom-left origin,
// matching the whole-page bitmap path. Only the viewport intersection is
// rasterized, so even maximum zoom has a bounded working set.
- (CALayer *)zoomLayerForPage:(PDFPage *)page
                        index:(NSUInteger)index
                        frame:(CGRect)frame {
    NSSize size = [page boundsForBox:kPDFDisplayBoxCropBox].size;
    if (page.rotation % 180) std::swap(size.width, size.height);
    const CGRect viewport = CGRectMake(_insets.left, _insets.bottom,
                                       NSWidth(_viewport), NSHeight(_viewport));
    const CGRect visible = CGRectIntersection(frame, viewport);
    if (CGRectIsEmpty(visible)) return nil;
    const double sx = NSWidth(frame) / size.width;
    const double sy = NSHeight(frame) / size.height;
    const double edge = tilePixels / _rasterScale;
    const int firstX = std::max(
        0, int(std::floor((CGRectGetMinX(visible) - CGRectGetMinX(frame)) / sx /
                          edge)));
    const int firstY = std::max(
        0, int(std::floor((CGRectGetMinY(visible) - CGRectGetMinY(frame)) / sy /
                          edge)));
    const int endX = int(
        std::ceil((CGRectGetMaxX(visible) - CGRectGetMinX(frame)) / sx / edge));
    const int endY = int(
        std::ceil((CGRectGetMaxY(visible) - CGRectGetMinY(frame)) / sy / edge));
    CALayer *paper = [CALayer layer];
    paper.frame = frame;
    for (int y = firstY; y < endY; ++y) {
        for (int x = firstX; x < endX; ++x) {
            const NSRect tile = NSMakeRect(
                x * edge, y * edge, std::min(edge, size.width - x * edge),
                std::min(edge, size.height - y * edge));
            NSString *key = [NSString stringWithFormat:@"%lu:%a:%d:%d",
                                                       (unsigned long)index,
                                                       _rasterScale, x, y];
            CALayer *layer = [_zoomTiles objectForKey:key];
            if (!layer) {
                double density = _rasterScale;
                CGImageRef image = drawPageImage(
                    tile.size, density, _pdf.window.colorSpace.CGColorSpace,
                    ^(CGContextRef context) {
                      CGContextTranslateCTM(context, -tile.origin.x,
                                            -tile.origin.y);
                      [_pdf drawPage:page toBitmapContext:context];
                    });
                if (!image) continue;
                layer = [CALayer layer];
                const auto width = CGImageGetWidth(image);
                const auto height = CGImageGetHeight(image);
                const double usedHeight = tile.size.height * density / height;
                layer.contentsRect =
                    CGRectMake(0, 1 - usedHeight,
                               tile.size.width * density / width, usedHeight);
                layer.contents = CFBridgingRelease(image);
                [_zoomTiles setObject:layer forKey:key cost:width * height * 4];
            }
            layer.frame =
                CGRectMake(tile.origin.x * sx, tile.origin.y * sy,
                           tile.size.width * sx, tile.size.height * sy);
            [paper addSublayer:layer];
        }
    }
    return paper;
}
- (void)showPagesAtRatio:(double)ratio
                  offset:(double)offset
                 xOrigin:(double)xOrigin
                  height:(double)height {
    PDFView *view = _pdf;
    PDFDocument *document = view.document;
    const bool flipped = view.isFlipped;
    const double direction = flipped ? 1.0 : -1.0;
    const double documentTop = flipped ? NSMinY(_document) : NSMaxY(_document);
    const double top = documentTop + direction * offset / ratio;

    if (_pageLookupTop != top) {
        const auto viewPoint = NSMakePoint(NSMidX(_viewport), top);
        const NSPoint point = [view.documentView convertPoint:viewPoint
                                                     fromView:view];
        const auto first = firstPageAtTop(view, point.y);

        if (first) {
            _firstPage = *first;
        } else {
            // PDFKit can still locate the page if some geometry is missing.
            PDFPage *page = [view pageForPoint:viewPoint nearest:YES];

            if (!page) return;
            _firstPage = [document indexForPage:page];
        }
        _pageLookupTop = top;
    }
    NSMutableArray<CALayer *> *visible = [NSMutableArray new];
    const NSUInteger count = document.pageCount;

    for (NSUInteger i = _firstPage; i < count; ++i) {
        PDFPage *page = [document pageAtIndex:i];
        const NSRect rect =
            [view convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                     fromPage:page];
        const double pageTop = flipped ? NSMinY(rect) : NSMaxY(rect);
        const double y = direction * (pageTop - documentTop) * ratio - offset;
        const double h = rect.size.height * ratio;

        if (y >= height) break;
        if (y + h <= 0) continue;
        const double x = xOrigin + NSMinX(rect) * ratio;
        const CGRect frame =
            CGRectMake(x, NSHeight(self.bounds) - _insets.top - y - h,
                       rect.size.width * ratio, h);
        CALayer *layer = _interactiveZoom
                             ? [self zoomLayerForPage:page index:i frame:frame]
                             : [self layerForPage:page index:i];

        if (!layer) continue;
        layer.frame = frame;
        [visible addObject:layer];
    }
    // Reuse the same layers and images as the width changes. Only the visible
    // layers participate in compositing, even when the document has many pages.
    if (![self.layer.sublayers isEqualToArray:visible])
        self.layer.sublayers = visible;
}
@end
