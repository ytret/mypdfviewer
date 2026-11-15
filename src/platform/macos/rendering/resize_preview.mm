#include "page_raster.h"
#include "page_raster_source.h"
#include "platform/macos/view/pdf_support.h"
#include "platform/macos/view/read_only_pdf_view.h"
#include "resize_preview.h"

#include <algorithm>
#include <cmath>
#include <optional>

#import <QuartzCore/QuartzCore.h>

static constexpr double zoomRasterInterval = 1.0 / 20;

@interface ZoomPageFrame : NSObject
@property(nonatomic, strong) CALayer *layer;
@property(nonatomic) double scale;
@end
@implementation ZoomPageFrame
@end

@interface ResizePageLayer : CALayer
@property(nonatomic) double rasterScale;
@end
@implementation ResizePageLayer
@end

@implementation ResizePreview {
    __weak ReadOnlyPDFView *_pdf;
    NSRect _viewport;
    NSRect _document;
    NSCache<NSNumber *, CALayer *> *_pages;
    NSCache<NSString *, CALayer *> *_zoomTiles;
    BOOL _interactiveZoom;
    PageRasterSource *_zoomSource;
    NSOperationQueue *_zoomQueue;
    NSMutableDictionary<NSNumber *, ZoomPageFrame *> *_sharpZoomPages;
    NSMutableDictionary<NSNumber *, id> *_zoomPublishers;
    NSTimer *_zoomRefreshTimer;
    double _nextZoomRasterTime;
    NSPoint _zoomPoint;
    double _rasterScale;
    // Density of the captured layout, used for whole-page fallbacks. The
    // interactive path caps it at the display's own density; sharp tiles
    // cover the fallback within the first raster refresh.
    double _pageScale;
    double _initialScale;
    double _displayScale;
    // Reading position inside the captured document layout. PDFKit's own clip
    // is stale while previews cover it, so the scroll comes from the logical
    // anchor instead of the native document frame.
    double _scrollTop;
    double _scrollLeft;
    // Preserve the native raster's displayed position while the logical
    // anchor continues to follow the reader during a resize.
    NSPoint _resizePhase;
    NSEdgeInsets _insets;
    ZoomMode _mode;
    NSSize _fitPageSize;
    std::optional<double> _pageLookupTop;
    NSUInteger _firstPage;
    NSMutableDictionary<NSNumber *, NSValue *> *_pageFrames;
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
        if (view.interactionSettled && view.interactionSettled()) {
            NSRect displayed = view.displayedPageFrame
                                   ? view.displayedPageFrame(state.anchor.page)
                                   : NSZeroRect;
            if (NSIsEmptyRect(displayed)) displayed = pageFrame;
            const double direction = view.isFlipped ? 1 : -1;
            const double top =
                view.isFlipped ? NSMinY(viewport) : NSMaxY(viewport);
            const double documentTop =
                view.isFlipped ? NSMinY(_document) : NSMaxY(_document);
            _resizePhase.y = std::clamp(direction * (top - documentTop), 0.0,
                                        std::max(0.0, NSHeight(_document) -
                                                          NSHeight(viewport))) -
                             _scrollTop;
            const double margin =
                std::max(0.0, (NSWidth(viewport) - NSWidth(_document)) / 2);
            _resizePhase.x =
                NSMinX(_document) - NSMinX(viewport) - margin + _scrollLeft;
            if (_mode != ZoomMode::Manual) _resizePhase.x = 0;
            _resizePhase.x += NSMinX(displayed) - NSMinX(pageFrame);
            const double pageTop =
                view.isFlipped ? NSMinY(pageFrame) : NSMaxY(pageFrame);
            const double displayedTop =
                view.isFlipped ? NSMinY(displayed) : NSMaxY(displayed);
            _resizePhase.y += direction * (pageTop - displayedTop);
        }
        _insets.left = NSMinX(viewport) - NSMinX(view.bounds);
        _insets.right = NSMaxX(view.bounds) - NSMaxX(viewport);
        _insets.top = view.isFlipped ? NSMinY(viewport) - NSMinY(view.bounds)
                                     : NSMaxY(view.bounds) - NSMaxY(viewport);
        _insets.bottom =
            view.bounds.size.height - viewport.size.height - _insets.top;
        _rasterScale = view.window.backingScaleFactor * _initialScale;
        _pageScale = _rasterScale;

        if (_mode == ZoomMode::FitPage) {
            _fitPageSize = pageFrame.size;

            if (_fitPageSize.width <= 0 || _fitPageSize.height <= 0) return nil;
        }

        _pageFrames = [NSMutableDictionary new];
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
    ResizePageLayer *layer = (ResizePageLayer *)[_pages objectForKey:key];

    if (layer) return layer;
    NSSize size = [page boundsForBox:kPDFDisplayBoxCropBox].size;

    if (page.rotation % 180) std::swap(size.width, size.height);
    if (_interactiveZoom)
        return [self fallbackLayerForPage:page index:index size:size];
    double scale = _pageScale;
    CGImageRef image = drawPageImage(_pdf, page, size, scale);

    if (!image) return nil;
    layer = [ResizePageLayer layer];
    const auto width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    // Keep the bitmap's pixel pitch instead of stretching its fractional
    // edge padding into the paper. Only resize scales the frozen contents.
    layer.rasterScale = scale;
    layer.contentsScale = scale / _initialScale;
    layer.contentsGravity = kCAGravityBottomLeft;
    layer.masksToBounds = YES;
    layer.contents = CFBridgingRelease(image);
    [_pages setObject:layer forKey:key cost:width * height * 4];

    return layer;
}
// A fallback only has to cover the gap until sharp tiles publish, but it is
// also the first frame of a pinch. Draw it at no more than the display's own
// density into a shared surface: a page at the live zoom density costs a
// display interval to draw on the main thread, and a copied bitmap adds its
// own upload to the commit. Sharp tiles restore device resolution within the
// first raster refresh.
- (ResizePageLayer *)fallbackLayerForPage:(PDFPage *)page
                                    index:(NSUInteger)index
                                     size:(NSSize)size {
    ResizePageLayer *layer = [ResizePageLayer layer];
    layer.contentsGravity = kCAGravityBottomLeft;
    layer.masksToBounds = YES;
    const double cap = _pdf.window.backingScaleFactor;
    auto draw = ^(CGContextRef context) {
      [_pdf drawPage:page toBitmapContext:context];
    };
    double density = std::min(_pageScale, cap);
    id pixels =
        drawScrollPageSurface(size, density, _pdf.window.colorSpace, draw);

    if (!pixels)
        pixels = CFBridgingRelease(drawPageImage(
            size, density, _pdf.window.colorSpace.CGColorSpace, draw));
    if (!pixels) return nil;
    layer.rasterScale = density;
    layer.contentsScale = density / _initialScale;
    layer.contents = pixels;
    [_pages
        setObject:layer
           forKey:@(index)
             cost:(size_t)(size.width * density * size.height * density * 4)];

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
        std::clamp((_scrollTop + _resizePhase.y) * ratio, 0.0,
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
    xOrigin += _resizePhase.x * ratio;
    [self showPagesAtRatio:ratio offset:offset xOrigin:xOrigin height:height];
}
- (void)prepareInteractiveZoom:(PdfRevision)revision {
    _sharpZoomPages = [NSMutableDictionary new];
    _zoomPublishers = [NSMutableDictionary new];
    _zoomSource =
        [[PageRasterSource alloc] initWithRevision:std::move(revision)];
    _zoomQueue = [NSOperationQueue new];
    _zoomQueue.maxConcurrentOperationCount = 1;
    _zoomQueue.qualityOfService = NSQualityOfServiceUserInitiated;
}
- (void)dealloc {
    [_zoomRefreshTimer invalidate];
    [_zoomQueue cancelAllOperations];
}
- (void)finishInteractiveZoom {
    [_zoomRefreshTimer invalidate];
    _zoomRefreshTimer = nil;
    if (_rasterScale == _displayScale * _pdf.window.backingScaleFactor) {
        // Keep an already exact composed frame untouched, including its
        // device-pixel rounding at the native handoff.
        _nextZoomRasterTime =
            NSProcessInfo.processInfo.systemUptime + zoomRasterInterval;
        return;
    }
    _nextZoomRasterTime = 0;
    // Resolve the last scale before PDFKit changes the captured layout. The
    // handoff cover must not have a delayed refresh against that new layout.
    [self zoomTo:_displayScale around:_zoomPoint];
}
- (NSRect)frameForPageAtIndex:(NSUInteger)index {
    return [_pageFrames[@(index)] rectValue];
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
    const double initialMargin =
        std::max(0.0, (width - NSWidth(_document)) / 2);
    const double cursorLeft = point.x - NSMinX(_viewport);
    const double documentX = _scrollLeft + cursorLeft - initialMargin;
    const double scrollX = std::clamp(documentX * ratio - cursorLeft, 0.0,
                                      std::max(0.0, -extraWidth));
    const double xOrigin = _insets.left + std::max(0.0, extraWidth / 2) -
                           scrollX - NSMinX(_document) * ratio;
    _interactiveZoom = YES;
    _displayScale = scale;
    _zoomPoint = point;
    const double rasterScale = scale * view.window.backingScaleFactor;
    const double now = NSProcessInfo.processInfo.systemUptime;
    if (!_zoomSource || now >= _nextZoomRasterTime) {
        [_zoomRefreshTimer invalidate];
        _zoomRefreshTimer = nil;
        if (_zoomSource && rasterScale != _rasterScale) {
            [_zoomQueue cancelAllOperations];
            [_zoomTiles removeAllObjects];
        }
        // Geometry follows every display frame; PDF rasterization runs at
        // most 20 Hz. Reuse these tiles between samples instead of throwing
        // away a mostly finished page on each 120 Hz mouse update.
        _rasterScale = rasterScale;
        _nextZoomRasterTime = now + zoomRasterInterval;
    } else if (rasterScale != _rasterScale && !_zoomRefreshTimer) {
        __weak ResizePreview *weakSelf = self;
        _zoomRefreshTimer =
            [NSTimer timerWithTimeInterval:_nextZoomRasterTime - now
                                   repeats:NO
                                     block:^(NSTimer *) {
                                       ResizePreview *preview = weakSelf;
                                       if (!preview) return;
                                       preview->_zoomRefreshTimer = nil;
                                       [preview zoomTo:preview->_displayScale
                                                around:preview->_zoomPoint];
                                     }];
        [NSRunLoop.mainRunLoop addTimer:_zoomRefreshTimer
                                forMode:NSRunLoopCommonModes];
    }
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
    const double sx = _displayScale;
    const double sy = _displayScale;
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
    paper.masksToBounds = YES;
    NSMutableArray<CALayer *> *fallbacks = [NSMutableArray new];
    NSMutableArray<CALayer *> *tiles = [NSMutableArray new];
    if (_zoomSource) {
        CALayer *base = [self layerForPage:page index:index];
        base.contentsScale =
            ((ResizePageLayer *)base).rasterScale / _displayScale;
        base.frame = CGRectMake(0, 0, NSWidth(frame), NSHeight(frame));
        if (base) {
            [fallbacks addObject:base];
            [paper addSublayer:base];
        }
        ZoomPageFrame *sharp = _sharpZoomPages[@(index)];
        if (sharp) {
            // Carry the last completed detail forward while the new scale is
            // rendered. Restarting from the original whole-page image on
            // every mouse event makes a continuous drag pulse soft/sharp.
            const double ratio = _displayScale / sharp.scale;
            for (CALayer *tile in sharp.layer.sublayers) {
                CALayer *copy = [CALayer layer];
                copy.contents = tile.contents;
                copy.contentsRect = tile.contentsRect;
                copy.frame = CGRectMake(tile.frame.origin.x * ratio,
                                        tile.frame.origin.y * ratio,
                                        tile.frame.size.width * ratio,
                                        tile.frame.size.height * ratio);
                [fallbacks addObject:copy];
                [paper addSublayer:copy];
            }
        }
    }
    const double scale = _displayScale;
    __weak ResizePreview *weakSelf = self;
    __weak CALayer *weakPaper = paper;
    void (^publish)(void) = ^{
      ResizePreview *preview = weakSelf;
      CALayer *target = weakPaper;
      if (!preview || !target || !tiles.count) return;
      for (CALayer *tile in tiles)
          if (!tile.contents) return;
      // Publish a complete page of tiles in one transaction. A mixture of
      // sharp patches and the fallback is visible as moving text boundaries.
      [CATransaction begin];
      [CATransaction setDisableActions:YES];
      for (CALayer *tile in tiles)
          tile.hidden = NO;
      for (CALayer *fallback in fallbacks)
          [fallback removeFromSuperlayer];
      [fallbacks removeAllObjects];
      ZoomPageFrame *sharp = [ZoomPageFrame new];
      sharp.layer = target;
      sharp.scale = scale;
      preview->_sharpZoomPages[@(index)] = sharp;
      [CATransaction commit];
    };
    if (_zoomSource) _zoomPublishers[@(index)] = [publish copy];
    paper.backgroundColor =
        (_pdf.invertPageColors ? NSColor.blackColor : NSColor.whiteColor)
            .CGColor;
    for (int y = firstY; y < endY; ++y) {
        for (int x = firstX; x < endX; ++x) {
            // Include a guard pixel on every side. Filtering a tile at a
            // fractional device position must sample page pixels, not paper
            // or transparent pixels outside the neighboring tile.
            const double guard = 1 / _rasterScale;
            const NSRect tile = NSIntersectionRect(
                NSMakeRect(x * edge - guard, y * edge - guard, edge + 2 * guard,
                           edge + 2 * guard),
                NSMakeRect(0, 0, size.width, size.height));
            NSString *key = [NSString stringWithFormat:@"%lu:%a:%d:%d",
                                                       (unsigned long)index,
                                                       _rasterScale, x, y];
            CALayer *layer = [_zoomTiles objectForKey:key];
            if (!layer) {
                double density = _rasterScale;
                if (_zoomSource) {
                    layer = [CALayer layer];
                    layer.hidden = YES;
                    [_zoomTiles
                        setObject:layer
                           forKey:key
                             cost:(tilePixels + 2) * (tilePixels + 2) * 4];
                    PageRasterSource *source = _zoomSource;
                    NSColorSpace *space = _pdf.window.colorSpace;
                    const BOOL inverted = _pdf.invertPageColors;
                    __weak CALayer *weakLayer = layer;
                    [_zoomQueue addOperationWithBlock:^{
                      @autoreleasepool {
                          id pixels = [source zoomTileAtIndex:index
                                                         rect:tile
                                                        scale:density
                                                   colorSpace:space
                                                     inverted:inverted];
                          if (!pixels) return;
                          dispatch_async(dispatch_get_main_queue(), ^{
                            CALayer *target = weakLayer;
                            if (!target) return;
                            CGImageRef image = (__bridge CGImageRef)pixels;
                            const double w = CGImageGetWidth(image);
                            const double h = CGImageGetHeight(image);
                            const double usedHeight =
                                tile.size.height * density / h;
                            [CATransaction begin];
                            [CATransaction setDisableActions:YES];
                            target.contentsRect = CGRectMake(
                                0, 1 - usedHeight,
                                tile.size.width * density / w, usedHeight);
                            target.contents = pixels;
                            ResizePreview *preview = weakSelf;
                            if (preview) {
                                void (^currentPublish)(void) =
                                    preview->_zoomPublishers[@(index)];
                                if (currentPublish) currentPublish();
                            }
                            [CATransaction commit];
                          });
                      }
                    }];
                } else {
                    CGImageRef image = drawPageImage(
                        tile.size, density, _pdf.window.colorSpace.CGColorSpace,
                        ^(CGContextRef context) {
                          CGContextTranslateCTM(context, -tile.origin.x,
                                                -tile.origin.y);
                          alignPageRasterTransform(context);
                          CGContextConcatCTM(
                              context,
                              CGPDFPageGetDrawingTransform(
                                  page.pageRef, kCGPDFCropBox,
                                  CGRectMake(0, 0, size.width, size.height), 0,
                                  true));
                          CGContextDrawPDFPage(context, page.pageRef);
                          if (_pdf.invertPageColors) invertBitmap(context);
                        });
                    if (!image) continue;
                    layer = [CALayer layer];
                    const auto width = CGImageGetWidth(image);
                    const auto height = CGImageGetHeight(image);
                    const double usedHeight =
                        tile.size.height * density / height;
                    layer.contentsRect = CGRectMake(
                        0, 1 - usedHeight, tile.size.width * density / width,
                        usedHeight);
                    layer.contents = CFBridgingRelease(image);
                    [_zoomTiles setObject:layer
                                   forKey:key
                                     cost:width * height * 4];
                }
            }
            layer.frame =
                CGRectMake(tile.origin.x * sx, tile.origin.y * sy,
                           tile.size.width * sx, tile.size.height * sy);
            [paper addSublayer:layer];
            [tiles addObject:layer];
        }
    }
    if (_zoomSource) publish();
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
    [_pageFrames removeAllObjects];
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
        CGRect frame =
            CGRectMake(x, NSHeight(self.bounds) - _insets.top - y - h,
                       rect.size.width * ratio, h);
        // Once the resize changes the page scale, keep the composed page on
        // the device-pixel grid the native handoff will use. A fractional
        // frame leaves up to half a pixel of disagreement, which the
        // readiness alignment cannot resolve and which shows up as a
        // one-pixel jump when the preview disappears. At the original ratio
        // the captured native phase already matches, so leave it untouched.
        if (_interactiveZoom || std::abs(ratio - 1) > 1e-6) {
            const double backing = view.window.backingScaleFactor;
            NSRect host = [self convertRect:frame toView:self.superview];
            host.origin.x = std::round(host.origin.x * backing) / backing;
            const bool flipped = self.superview.isFlipped;
            const double top = flipped ? NSMinY(host) : NSMaxY(host);
            host.size.width = std::round(host.size.width * backing) / backing;
            host.size.height = std::round(host.size.height * backing) / backing;
            host.origin.y = std::round(top * backing) / backing -
                            (flipped ? 0 : host.size.height);
            frame = [self convertRect:host fromView:self.superview];
        }
        CALayer *layer = _interactiveZoom
                             ? [self zoomLayerForPage:page index:i frame:frame]
                             : [self layerForPage:page index:i];

        if (!layer) continue;
        if (!_interactiveZoom)
            layer.contentsScale = ((ResizePageLayer *)layer).rasterScale /
                                  (_initialScale * ratio);
        layer.frame = frame;
        _pageFrames[@(i)] = [NSValue valueWithRect:frame];
        [visible addObject:layer];
    }
    for (NSNumber *index in _sharpZoomPages.allKeys)
        if (!_pageFrames[index]) [_sharpZoomPages removeObjectForKey:index];
    for (NSNumber *index in _zoomPublishers.allKeys)
        if (!_pageFrames[index]) [_zoomPublishers removeObjectForKey:index];
    // Reuse the same layers and images as the width changes. Only the visible
    // layers participate in compositing, even when the document has many pages.
    if (![self.layer.sublayers isEqualToArray:visible])
        self.layer.sublayers = visible;
}
@end
