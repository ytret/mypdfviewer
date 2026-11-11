#include "documents/file_snapshot.h"
#include "pdf_view.h"

#include <QApplication>
#include <QShowEvent>
#include <QStyleHints>
#include <QThread>
#include <QTimer>
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <utility>

#import <AppKit/AppKit.h>
#import <PDFKit/PDFKit.h>
#import <QuartzCore/QuartzCore.h>

static char pageLayerObservation;

@class NativePageLayers;

@interface ReadOnlyPDFView : PDFView
@property(nonatomic, copy) void (^linkIntent)
    (PDFDestination *, NSEventModifierFlags);
@property(nonatomic, copy) void (^geometryChanged)(void);
@property(nonatomic, copy) void (^geometryWillChange)(void);
@property(nonatomic, copy) void (^frameSizeChanged)(void);
@property(nonatomic, copy) BOOL (^canPreviewResize)(void);
@property(nonatomic, copy) void (^focusIntent)(void);
@property(nonatomic) BOOL consumedLink;
@property(nonatomic, strong) NativePageLayers *pageLayers;
@property(atomic) BOOL invertPageColors;
- (void)drawPage:(PDFPage *)page toBitmapContext:(CGContextRef)context;
- (void)finishResizePreview;
@end

namespace {
constexpr int largeDocumentPages = 4000;

NSClipView *clipView(PDFView *view) {
    return view.documentView.enclosingScrollView.contentView;
}

bool isPaperWhite(CGColorRef color) {
    if (!color || CGColorGetAlpha(color) != 1) return false;
    CGColorSpaceRef space = CGColorGetColorSpace(color);
    if (!space) return false;
    const auto model = CGColorSpaceGetModel(space);
    const auto *components = CGColorGetComponents(color);
    if (model == kCGColorSpaceModelMonochrome) return components[0] == 1;
    return model == kCGColorSpaceModelRGB && components[0] == 1 &&
           components[1] == 1 && components[2] == 1;
}

CGImageRef drawPageImage(NSSize size, double &scale, CGColorSpaceRef space,
                        void (^draw)(CGContextRef)) CF_RETURNS_RETAINED {
    const double w = size.width, h = size.height;
    if (!std::isfinite(w) || !std::isfinite(h) || w <= 0 || h <= 0 ||
        !std::isfinite(scale) || scale <= 0)
        return nullptr;
    constexpr double maxPixels = 8 * 1024 * 1024;
    scale = std::min({scale, 4094.0 / w, 4094.0 / h,
                      std::sqrt((maxPixels - 16384) / (w * h))});
    // Avoid adding a pixel when multiplication only exceeds an integer by
    // floating-point roundoff (for example 600 * 2.7).
    const size_t width = std::ceil(w * scale - 1e-7);
    const size_t height = std::ceil(h * scale - 1e-7);
    if (!width || !height) return nullptr;
    const bool fallback = !space;
    if (fallback) space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(
        nullptr, width, height, 8, width * 4, space,
        static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst) |
            kCGBitmapByteOrder32Little);
    if (fallback) CGColorSpaceRelease(space);
    if (!context) return nullptr;
    CGContextSetRGBFillColor(context, 1, 1, 1, 1);
    CGContextFillRect(context, CGRectMake(0, 0, width, height));
    CGContextScaleCTM(context, scale, scale);
    draw(context);
    CGImageRef pixels = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    return pixels;
}

CGImageRef drawPageImage(ReadOnlyPDFView *view, PDFPage *page, NSSize size,
                         double &scale) CF_RETURNS_RETAINED {
    return drawPageImage(size, scale, view.window.colorSpace.CGColorSpace,
                         ^(CGContextRef context) {
                           [view drawPage:page toBitmapContext:context];
                         });
}

void invertBitmap(CGContextRef context) {
    // The temporary bitmap is opaque, with tightly packed BGRA pixels.
    // Invert the color bytes in place and keep glyph coverage and alpha.
    auto *pixels =
        static_cast<std::uint32_t *>(CGBitmapContextGetData(context));
    const size_t count =
        CGBitmapContextGetWidth(context) * CGBitmapContextGetHeight(context);
    for (size_t i = 0; i < count; ++i)
        pixels[i] ^= 0x00ffffff;
}

PDFDocument *makeRasterDocument(PdfRevision revision);
} // namespace

@interface NativePageImage : NSObject
@property(nonatomic, strong) NSImage *source;
@property(nonatomic, strong) id pixels;
@property(nonatomic, strong) NSColorSpace *colorSpace;
@property(nonatomic, weak) PDFPage *page;
@property(nonatomic, weak) CALayer *targetLayer;
@property(nonatomic) double requestedScale;
@property(nonatomic) double rasterScale;
@property(nonatomic) CGRect bounds;
@property(nonatomic) CGRect documentRect;
@property(nonatomic, weak) CALayer *documentLayer;
@property(nonatomic) BOOL inverted;
@end
@implementation NativePageImage
@end

@interface NativePagePreview : CALayer
@property(nonatomic, weak) CALayer *thumbnail;
@property(nonatomic) float thumbnailOpacity;
@end
@implementation NativePagePreview
@end

@interface PreparedScrollPage : CALayer
@end
@implementation PreparedScrollPage
@end

// Only the worker queue opens and renders this copy of the document. It
// shares immutable PDF bytes with the reader and owns its own page objects.
@interface PageRasterSource : NSObject
- (instancetype)initWithRevision:(PdfRevision)revision;
- (BOOL)hasRevision:(const PdfRevision &)revision;
- (NativePageImage *)rasterAtIndex:(NSUInteger)index
                            scale:(double)scale
                       colorSpace:(NSColorSpace *)colorSpace
                         inverted:(BOOL)inverted;
@end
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
- (NativePageImage *)rasterAtIndex:(NSUInteger)index
                            scale:(double)scale
                       colorSpace:(NSColorSpace *)colorSpace
                         inverted:(BOOL)inverted {
    if (!_document) _document = makeRasterDocument(_revision);
    PDFPage *page = [_document pageAtIndex:index];
    if (!page || page.rotation % 360 != 0) return nil;
    NSRect bounds = [page boundsForBox:kPDFDisplayBoxCropBox];
    if (!NSEqualPoints(bounds.origin, NSZeroPoint)) return nil;
    double density = scale;
    auto pixels = drawPageImage(
        bounds.size, density, colorSpace.CGColorSpace, ^(CGContextRef context) {
          [page drawWithBox:kPDFDisplayBoxCropBox toContext:context];
          if (inverted) invertBitmap(context);
        });
    if (!pixels) return nil;
    if (density != scale) {
        CGImageRelease(pixels);
        return nil;
    }
    NativePageImage *raster = [NativePageImage new];
    raster.pixels = CFBridgingRelease(pixels);
    raster.colorSpace = colorSpace;
    raster.requestedScale = scale;
    raster.rasterScale = density;
    raster.inverted = inverted;
    raster.bounds = bounds;
    return raster;
}
@end

// PDFKit shows a paper background and a temporary page image independently of
// its tile drawing hook. Match these layers to PDF pages using their geometry.
@interface NativePageLayers : NSObject {
    NSHashTable<CALayer *> *_layers;
    NSMapTable<CALayer *, NativePageImage *> *_images;
    NSMapTable<CALayer *, id> *_paperColors;
    NSMapTable<CALayer *, NativePagePreview *> *_previews;
    PageRasterSource *_rasterSource;
    dispatch_queue_t _rasterQueue;
    NSMutableDictionary<NSNumber *, NativePageImage *> *_preparedRasters;
    PreparedScrollPage *_scrollPreview;
    NSArray<NSNumber *> *_nearbyPages;
    NSColorSpace *_rasterColorSpace;
    double _rasterScale;
    BOOL _rasterPending;
    BOOL _inverted;
    BOOL _updating;
}
@property(nonatomic, weak) ReadOnlyPDFView *pdfView;
- (void)watchLayer:(CALayer *)layer;
- (void)setInverted:(BOOL)inverted;
- (void)prefetchNearVisiblePages:(PdfRevision)revision;
- (void)resetRasterSource;
- (BOOL)showScrollPreview:(NSUInteger)index inRect:(NSRect)rect;
- (void)removeScrollPreview;
@end
@implementation NativePageLayers
- (instancetype)init {
    if ((self = [super init])) {
        _layers = [NSHashTable weakObjectsHashTable];
        _images = [NSMapTable weakToStrongObjectsMapTable];
        _paperColors = [NSMapTable weakToStrongObjectsMapTable];
        _previews = [NSMapTable weakToStrongObjectsMapTable];
    }
    return self;
}
- (void)dealloc {
    for (CALayer *layer in _previews) {
        for (NSString *key in @[ @"opacity", @"hidden" ])
            [layer removeObserver:self
                       forKeyPath:key
                          context:&pageLayerObservation];
    }
    for (CALayer *layer in _layers.allObjects) {
        [layer removeObserver:self
                   forKeyPath:@"contents"
                      context:&pageLayerObservation];
        [layer removeObserver:self
                   forKeyPath:@"sublayers"
                      context:&pageLayerObservation];
        [layer removeObserver:self
                   forKeyPath:@"backgroundColor"
                      context:&pageLayerObservation];
    }
}
- (void)prefetchNearVisiblePages:(PdfRevision)revision {
    ReadOnlyPDFView *view = self.pdfView;
    if (view.currentSelection || view.highlightedSelections.count) return;
    PDFDocument *document = view.document;
    NSArray<PDFPage *> *visible = view.visiblePages;
    if (!visible.count) return;
    NSUInteger first = [document indexForPage:visible.firstObject];
    NSUInteger last = [document indexForPage:visible.lastObject];
    if (first >= document.pageCount || last >= document.pageCount) return;
    if (first > last) std::swap(first, last);
    NSMutableArray<NSNumber *> *nearby = [NSMutableArray new];
    if (last + 1 < document.pageCount) [nearby addObject:@(last + 1)];
    if (first > 0) [nearby addObject:@(first - 1)];
    const double scale = view.scaleFactor * view.window.backingScaleFactor;
    NSColorSpace *colorSpace = view.window.colorSpace;
    if (!std::isfinite(scale) || scale <= 0 || !colorSpace) return;
    if (!_rasterQueue) {
        _rasterQueue = dispatch_queue_create("pdf.page.preview",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                   QOS_CLASS_USER_INITIATED, 0));
        _preparedRasters = [NSMutableDictionary new];
    }
    if (![_rasterSource hasRevision:revision]) {
        _rasterSource = [[PageRasterSource alloc] initWithRevision:revision];
        [_preparedRasters removeAllObjects];
        _nearbyPages = nil;
    }
    if (scale != _rasterScale || ![_rasterColorSpace isEqual:colorSpace]) {
        [_preparedRasters removeAllObjects];
        _rasterScale = scale;
        _rasterColorSpace = colorSpace;
        _nearbyPages = nil;
    }
    if ([_nearbyPages isEqualToArray:nearby]) return;
    _nearbyPages = [nearby copy];
    // Retain at most the pages directly adjacent to the viewport.
    for (NSNumber *index in _preparedRasters.allKeys)
        if (![nearby containsObject:index])
            [_preparedRasters removeObjectForKey:index];
    [self startRasterPrefetch];
}
- (void)resetRasterSource {
    _rasterSource = nil;
    _nearbyPages = nil;
    [_preparedRasters removeAllObjects];
}
- (void)startRasterPrefetch {
    if (_rasterPending || !_nearbyPages.count) return;
    NSArray<NSNumber *> *pages = _nearbyPages;
    PageRasterSource *source = _rasterSource;
    NSColorSpace *colorSpace = _rasterColorSpace;
    const double scale = _rasterScale;
    const BOOL inverted = _inverted;
    NSDictionary<NSNumber *, NativePageImage *> *prepared =
        [_preparedRasters copy];
    _rasterPending = YES;
    __weak NativePageLayers *weakSelf = self;
    dispatch_async(_rasterQueue, ^{
      NSMutableDictionary<NSNumber *, NativePageImage *> *results =
          [NSMutableDictionary new];
      for (NSNumber *index in pages) {
          @autoreleasepool {
              auto *raster = prepared[index];
              if (!raster)
                  raster = [source rasterAtIndex:index.unsignedIntegerValue
                                           scale:scale
                                      colorSpace:colorSpace
                                        inverted:inverted];
              if (raster) results[index] = raster;
          }
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        NativePageLayers *layers = weakSelf;
        if (!layers) return;
        layers->_rasterPending = NO;
        if (source == layers->_rasterSource &&
            scale == layers->_rasterScale && inverted == layers->_inverted &&
            [colorSpace isEqual:layers->_rasterColorSpace]) {
            for (NSNumber *index in layers->_nearbyPages)
                if (auto *raster = results[index])
                    layers->_preparedRasters[index] = raster;
        }
        if (pages != layers->_nearbyPages) [layers startRasterPrefetch];
      });
    });
}
- (BOOL)showScrollPreview:(NSUInteger)index inRect:(NSRect)rect {
    ReadOnlyPDFView *view = self.pdfView;
    NativePageImage *raster = _preparedRasters[@(index)];
    CALayer *root = view.documentView.layer;
    const double scale = view.scaleFactor;
    if (_scrollPreview || !raster || !root || view.currentSelection ||
        view.highlightedSelections.count || raster.inverted != _inverted ||
        raster.requestedScale != scale * view.window.backingScaleFactor ||
        ![raster.colorSpace isEqual:view.window.colorSpace] ||
        std::abs(rect.size.width - raster.bounds.size.width) > .001 ||
        std::abs(rect.size.height - raster.bounds.size.height) > .001)
        return NO;
    PreparedScrollPage *preview = [PreparedScrollPage layer];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    preview.frame = rect;
    preview.contents = raster.pixels;
    preview.contentsScale = raster.rasterScale;
    preview.contentsGravity = kCAGravityBottomLeft;
    preview.masksToBounds = YES;
    _updating = YES;
    [root addSublayer:preview];
    _updating = NO;
    [CATransaction commit];
    _scrollPreview = preview;
    return YES;
}
- (void)removeScrollPreview {
    if (!_scrollPreview) return;
    _updating = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [_scrollPreview removeFromSuperlayer];
    [CATransaction commit];
    _updating = NO;
    _scrollPreview = nil;
}
- (void)refreshLayer:(CALayer *)layer {
    Q_ASSERT(NSThread.isMainThread);
    ReadOnlyPDFView *view = self.pdfView;
    NSWindow *window = view.window;
    const double requestedScale = view.scaleFactor * window.backingScaleFactor;
    if (!window || !view.layer || !std::isfinite(requestedScale) ||
        requestedScale <= 0)
        return;
    id contents = layer.contents;
    NativePageImage *cached = [_images objectForKey:layer];
    const bool replacement = cached && contents == cached.pixels;
    if (replacement) contents = cached.source;
    const bool hasImage = [contents isKindOfClass:NSImage.class];
    CGColorRef paper = layer.backgroundColor;
    const bool whitePaper = isPaperWhite(paper);
    const bool invertPaper = _inverted && whitePaper;
    // The temporary image layer can be present with only its paper color
    // during continuous scrolling. Match it to the underlying paper layer.
    CALayer *paperLayer = nil;
    NativePagePreview *preview = [_previews objectForKey:layer];
    if (hasImage || preview || whitePaper || [_paperColors objectForKey:layer]) {
        CALayer *first = layer.superlayer.sublayers.firstObject;
        if (first && first != layer &&
            !CGRectIsEmpty(layer.frame) &&
            CGRectContainsRect(first.frame, layer.frame) &&
            (isPaperWhite(first.backgroundColor) ||
             [_paperColors objectForKey:first]))
            paperLayer = first;
    }
    const bool emptyImage = !contents && paperLayer;
    if (!hasImage && !invertPaper && !emptyImage && !preview) {
        if (cached && !replacement) [_images removeObjectForKey:layer];
        return;
    }
    // A full-size thumbnail can have its own rotation transform. Use the
    // paper geometry only when the native thumbnail covers a smaller area.
    const bool smallerThumbnail =
        paperLayer &&
        (layer.frame.size.width + .5 < paperLayer.frame.size.width ||
         layer.frame.size.height + .5 < paperLayer.frame.size.height);
    CALayer *geometry = smallerThumbnail ? paperLayer : layer;
    const CGRect rect = [view.layer convertRect:geometry.bounds
                                      fromLayer:geometry];
    CALayer *documentLayer = view.documentView.layer;
    const CGRect documentRect = [documentLayer convertRect:geometry.bounds
                                                 fromLayer:geometry];
    PDFPage *page = cached.page;
    // The layer moves in the viewport on every scroll. Its document-space
    // geometry changes only when PDFKit lays it out or reuses it for a page.
    if (!page || page.document != view.document ||
        cached.documentLayer != documentLayer ||
        std::abs(cached.requestedScale - requestedScale) >= .00001 ||
        !CGRectEqualToRect(documentRect, cached.documentRect)) {
        page = [view
            pageForPoint:NSMakePoint(CGRectGetMidX(rect), CGRectGetMidY(rect))
                 nearest:NO];
        if (!page) return;
        const NSRect expected =
            [view convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                     fromPage:page];
        if (std::abs(rect.size.width - expected.size.width) > .5 ||
            std::abs(rect.size.height - expected.size.height) > .5)
            return;
    }
    if (invertPaper) {
        [_paperColors setObject:(__bridge id)paper forKey:layer];
        // Color the blank paper before any tiles arrive, without animating
        // through intermediate shades as new pages enter the viewport.
        _updating = YES;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        [CATransaction commit];
        _updating = NO;
    }
    CALayer *target = layer;
    if (paperLayer) {
        // PDFKit can publish a thumbnail or change its pixel density after
        // the layer becomes visible. Keep the replacement at paper scale on
        // a separate layer and let the native tiles draw over it.
        if (!preview) {
            preview = [NativePagePreview layer];
            preview.thumbnail = layer;
            preview.thumbnailOpacity = layer.opacity;
            [_previews setObject:preview forKey:layer];
            for (NSString *key in @[ @"opacity", @"hidden" ])
                [layer addObserver:self
                        forKeyPath:key
                           options:0
                           context:&pageLayerObservation];
        }
        [self hidePreview:layer];
        [self placePreview:preview beside:layer matching:geometry];
        target = preview;
    }
    if (!hasImage &&
        !((emptyImage || preview) && NSIntersectsRect(rect, view.bounds)))
        return;
    NSColorSpace *colorSpace = window.colorSpace;
    // Reuse the raster when PDFKit delivers its first temporary image or
    // clears it while changing between temporary images and tiles.
    const bool reusable =
        cached &&
        (target != layer || replacement || !contents || !cached.source) &&
        cached.page == page && cached.inverted == _inverted &&
        cached.targetLayer == target &&
        std::abs(cached.requestedScale - requestedScale) < .00001 &&
        CGRectEqualToRect(cached.bounds, target.bounds) &&
        (cached.colorSpace == colorSpace || [cached.colorSpace
                                                isEqual:colorSpace]);
    if (reusable && target.contents == cached.pixels) return;
    const int rotation = ((page.rotation % 360) + 360) % 360;
    if (!reusable) {
        cached = nil;
        if (!rotation && _preparedRasters.count && !view.currentSelection &&
            !view.highlightedSelections.count) {
            NSNumber *index = @([view.document indexForPage:page]);
            NativePageImage *prepared = _preparedRasters[index];
            if (prepared && prepared.requestedScale == requestedScale &&
                prepared.inverted == _inverted &&
                [prepared.colorSpace isEqual:colorSpace] &&
                NSEqualSizes(prepared.bounds.size, target.bounds.size)) {
                cached = prepared;
                [_preparedRasters removeObjectForKey:index];
                cached.page = page;
                cached.bounds = target.bounds;
            }
        }
        if (!cached)
            cached = [self renderPage:page
                               bounds:target.bounds
                       requestedScale:requestedScale
                             rotation:rotation];
        if (!cached) return;
        cached.targetLayer = target;
        [_images setObject:cached forKey:layer];
    }
    cached.source = contents;
    cached.documentRect = documentRect;
    cached.documentLayer = documentLayer;
    _updating = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    target.contentsScale = cached.rasterScale;
    // Keep the raster's exact pixel pitch and clip fractional edge padding.
    target.contentsGravity = rotation == 90    ? kCAGravityBottomRight
                             : rotation == 180 ? kCAGravityTopRight
                             : rotation == 270 ? kCAGravityTopLeft
                                               : kCAGravityBottomLeft;
    target.contentsRect = CGRectMake(0, 0, 1, 1);
    target.masksToBounds = YES;
    target.contents = cached.pixels;
    [CATransaction commit];
    _updating = NO;
}
- (void)hidePreview:(CALayer *)layer {
    if (layer.opacity == 0) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.opacity = 0;
    [CATransaction commit];
}
- (void)placePreview:(NativePagePreview *)preview
              beside:(CALayer *)layer
            matching:(CALayer *)geometry {
    CALayer *parent = layer.superlayer;
    const auto anchor = geometry.anchorPoint;
    const auto position = geometry.position;
    const auto bounds = geometry.bounds;
    const auto transform = geometry.transform;
    const auto depth = layer.zPosition;
    const bool hidden = layer.hidden;
    if (preview.superlayer == parent &&
        CGPointEqualToPoint(preview.anchorPoint, anchor) &&
        CGPointEqualToPoint(preview.position, position) &&
        CGRectEqualToRect(preview.bounds, bounds) &&
        CATransform3DEqualToTransform(preview.transform, transform) &&
        preview.hidden == hidden && preview.zPosition == depth)
        return;
    _updating = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    preview.anchorPoint = anchor;
    preview.position = position;
    preview.bounds = bounds;
    preview.transform = transform;
    preview.zPosition = depth;
    preview.hidden = hidden;
    if (preview.superlayer != parent)
        [parent insertSublayer:preview below:layer];
    [CATransaction commit];
    _updating = NO;
}
- (NativePageImage *)renderPage:(PDFPage *)page
                         bounds:(CGRect)bounds
                 requestedScale:(double)requestedScale
                       rotation:(int)rotation {
    ReadOnlyPDFView *view = self.pdfView;
    const bool quarterTurn = rotation == 90 || rotation == 270;
    const NSSize size = bounds.size;
    double scale = requestedScale;
    CGImageRef pixels = drawPageImage(
        view, page, quarterTurn ? NSMakeSize(size.height, size.width) : size,
        scale);
    if (pixels && rotation) {
        // Native tiles rasterize in the displayed orientation. Keep that glyph
        // hinting, then undo the fallback layer's rotation by rotating pixels.
        const size_t width = CGImageGetWidth(pixels);
        const size_t height = CGImageGetHeight(pixels);
        const size_t outputW = quarterTurn ? height : width;
        const size_t outputH = quarterTurn ? width : height;
        CGAffineTransform undo = CGAffineTransformIdentity;
        if (rotation == 90)
            undo = CGAffineTransformMake(0, 1, -1, 0, height, 0);
        if (rotation == 180)
            undo = CGAffineTransformMake(-1, 0, 0, -1, width, height);
        if (rotation == 270)
            undo = CGAffineTransformMake(0, -1, 1, 0, 0, width);
        CGContextRef context = CGBitmapContextCreate(
            nullptr, outputW, outputH, 8, outputW * 4,
            CGImageGetColorSpace(pixels),
            static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst) |
                kCGBitmapByteOrder32Little);
        if (!context) {
            CGImageRelease(pixels);
            return nil;
        }
        CGContextConcatCTM(context, undo);
        CGContextSetInterpolationQuality(context, kCGInterpolationNone);
        CGContextDrawImage(context, CGRectMake(0, 0, width, height), pixels);
        CGImageRelease(pixels);
        pixels = CGBitmapContextCreateImage(context);
        CGContextRelease(context);
    }
    if (!pixels) return nil;
    NativePageImage *image = [NativePageImage new];
    image.page = page;
    image.pixels = CFBridgingRelease(pixels);
    image.inverted = _inverted;
    image.requestedScale = requestedScale;
    image.rasterScale = scale;
    image.bounds = bounds;
    image.colorSpace = view.window.colorSpace;
    return image;
}
- (void)setInverted:(BOOL)inverted {
    Q_ASSERT(NSThread.isMainThread);
    const bool restorePaper = _inverted && !inverted;
    if (_inverted != inverted) {
        [_preparedRasters removeAllObjects];
        _nearbyPages = nil;
    }
    _inverted = inverted;
    if (restorePaper) {
        _updating = YES;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        for (CALayer *thumbnail in _previews) {
            NativePagePreview *preview = [_previews objectForKey:thumbnail];
            for (NSString *key in @[ @"opacity", @"hidden" ])
                [thumbnail removeObserver:self
                               forKeyPath:key
                                  context:&pageLayerObservation];
            thumbnail.opacity = preview.thumbnailOpacity;
            [preview removeFromSuperlayer];
            [_images removeObjectForKey:thumbnail];
        }
        [_previews removeAllObjects];
        for (CALayer *layer in _paperColors) {
            CGColorRef color = layer.backgroundColor;
            if (color && CGColorEqualToColor(
                             color, CGColorGetConstantColor(kCGColorBlack)))
                layer.backgroundColor =
                    (__bridge CGColorRef)[_paperColors objectForKey:layer];
        }
        [_paperColors removeAllObjects];
        [CATransaction commit];
        _updating = NO;
    }
    for (CALayer *layer in _layers.allObjects)
        [self refreshLayer:layer];
}
- (void)watchLayer:(CALayer *)layer {
    Q_ASSERT(NSThread.isMainThread);
    if (!layer || [layer isKindOfClass:PreparedScrollPage.class]) return;
    if ([layer isKindOfClass:NativePagePreview.class]) {
        auto *preview = (NativePagePreview *)layer;
        if (preview.superlayer != preview.thumbnail.superlayer) {
            _updating = YES;
            [preview removeFromSuperlayer];
            _updating = NO;
        }
        return;
    }
    if (![_layers containsObject:layer]) {
        [_layers addObject:layer];
        [layer addObserver:self
                forKeyPath:@"contents"
                   options:0
                   context:&pageLayerObservation];
        [layer addObserver:self
                forKeyPath:@"sublayers"
                   options:0
                   context:&pageLayerObservation];
        [layer addObserver:self
                forKeyPath:@"backgroundColor"
                   options:0
                   context:&pageLayerObservation];
    }
    [self refreshLayer:layer];
    for (CALayer *child in layer.sublayers)
        [self watchLayer:child];
}
- (void)observeValueForKeyPath:(NSString *)key
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context {
    if (context != &pageLayerObservation) {
        [super observeValueForKeyPath:key
                             ofObject:object
                               change:change
                              context:context];
        return;
    }
    CALayer *layer = object;
    if ([key isEqualToString:@"opacity"]) {
        // Only recognized preview layers have this observer. Do not let an
        // asynchronous fade expose their native contents.
        [self hidePreview:layer];
        return;
    }
    if (!NSThread.isMainThread) {
        // Tile backing-store updates can arrive off the main thread. They
        // expose no image contents. Never call AppKit or wait for its thread
        // while Core Animation is notifying us from a tile-rendering thread.
        if ([key isEqualToString:@"contents"] && !layer.contents) return;
        __weak NativePageLayers *weakSelf = self;
        __weak CALayer *weakLayer = layer;
        dispatch_async(dispatch_get_main_queue(),
                       ^{ [weakSelf watchLayer:weakLayer]; });
        return;
    }
    if (_updating) return;
    if ([key isEqualToString:@"backgroundColor"] && !_inverted &&
        !isPaperWhite(layer.backgroundColor))
        return;
    if ([key isEqualToString:@"hidden"]) {
        NativePagePreview *preview = [_previews objectForKey:layer];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        preview.hidden = layer.hidden;
        [CATransaction commit];
        return;
    }
    if ([key isEqualToString:@"sublayers"])
        for (CALayer *child in layer.sublayers)
            [self watchLayer:child];
    else
        [self refreshLayer:layer];
}
@end

// Relaying out every page in a large continuous document on each mouse event
// blocks AppKit's resize loop. Keep the native layout frozen during the drag.
// Compose the visible pages at the new size, then hand back to PDFKit once.
@interface FitWidthResizePreview : NSView
- (instancetype)initWithPDFView:(ReadOnlyPDFView *)view;
- (void)resizeTo:(NSSize)size;
@end

@implementation FitWidthResizePreview {
    __weak ReadOnlyPDFView *_pdf;
    NSRect _viewport;
    NSRect _document;
    NSCache<NSNumber *, CALayer *> *_pages;
    double _rasterScale;
    double _initialScale;
    NSEdgeInsets _insets;
}
- (instancetype)initWithPDFView:(ReadOnlyPDFView *)view {
    NSClipView *clip = clipView(view);
    if (!view.document || !clip) return nil;
    NSRect viewport = [view convertRect:clip.bounds fromView:clip];
    if (viewport.size.width < 2 || viewport.size.height < 2 ||
        view.scaleFactor <= 0)
        return nil;
    if ((self = [super initWithFrame:view.frame])) {
        _pdf = view;
        _viewport = viewport;
        _document = [view convertRect:view.documentView.bounds
                             fromView:view.documentView];
        _initialScale = view.scaleFactor;
        _insets.left = NSMinX(viewport) - NSMinX(view.bounds);
        _insets.right = NSMaxX(view.bounds) - NSMaxX(viewport);
        _insets.top = view.isFlipped ? NSMinY(viewport) - NSMinY(view.bounds)
                                     : NSMaxY(view.bounds) - NSMaxY(viewport);
        _insets.bottom =
            view.bounds.size.height - viewport.size.height - _insets.top;
        // Leave headroom for widening without rendering a full-screen bitmap
        // on the first drag event of a small window.
        const double maxWidth = view.window.screen.visibleFrame.size.width -
                                _insets.left - _insets.right;
        _rasterScale = view.window.backingScaleFactor * _initialScale *
                       std::clamp(maxWidth / viewport.size.width, 1.0, 1.5);
        _pages = [NSCache new];
        _pages.totalCostLimit = 96 * 1024 * 1024;
        self.wantsLayer = YES;
        self.layer.masksToBounds = YES;
        self.layer.backgroundColor = view.backgroundColor.CGColor;
    }
    return self;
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
    PDFView *view = _pdf;
    PDFDocument *document = view.document;
    const double width =
        std::max(1.0, size.width - _insets.left - _insets.right);
    const double height =
        std::max(1.0, size.height - _insets.top - _insets.bottom);
    const double ratio =
        std::clamp(_initialScale * width / _viewport.size.width,
                   view.minScaleFactor, view.maxScaleFactor) /
        _initialScale;
    const bool flipped = view.isFlipped;
    const double documentTop = flipped ? NSMinY(_document) : NSMaxY(_document);
    const double viewportTop = flipped ? NSMinY(_viewport) : NSMaxY(_viewport);
    const double direction = flipped ? 1.0 : -1.0;
    // Keep the original top PDF coordinate under the viewport edge. The
    // document ends constrain that anchor in the same way as the clip view.
    const double offset =
        std::clamp(direction * (viewportTop - documentTop) * ratio, 0.0,
                   std::max(0.0, _document.size.height * ratio - height));
    const NSPoint top = NSMakePoint(NSMidX(_viewport),
                                    documentTop + direction * offset / ratio);
    PDFPage *first = [view pageForPoint:top nearest:YES];
    if (!first) return;
    NSMutableArray<CALayer *> *visible = [NSMutableArray new];
    const NSUInteger start = [document indexForPage:first];
    const NSUInteger count = document.pageCount;
    for (NSUInteger i = start; i < count; ++i) {
        PDFPage *page = [document pageAtIndex:i];
        const NSRect rect =
            [view convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                     fromPage:page];
        const double pageTop = flipped ? NSMinY(rect) : NSMaxY(rect);
        const double y = direction * (pageTop - documentTop) * ratio - offset;
        const double h = rect.size.height * ratio;
        if (y >= height) break;
        if (y + h <= 0) continue;
        CALayer *layer = [self layerForPage:page index:i];
        if (!layer) continue;
        const double x = _insets.left + width / 2 +
                         (NSMinX(rect) - NSMidX(_viewport)) * ratio;
        layer.frame = CGRectMake(x, size.height - _insets.top - y - h,
                                 rect.size.width * ratio, h);
        [visible addObject:layer];
    }
    // Reuse the same layers and images as the width changes. Only the visible
    // layers participate in compositing, even when the document has many pages.
    if (![self.layer.sublayers isEqualToArray:visible])
        self.layer.sublayers = visible;
}
@end

@implementation ReadOnlyPDFView {
    FitWidthResizePreview *_resizePreview;
    BOOL _liveResize;
}
- (void)drawPage:(PDFPage *)page toContext:(CGContextRef)context {
    const BOOL inverted = self.invertPageColors;
    if (inverted) {
        // Invert in PDFKit's native tile context, preserving antialiased glyph
        // coverage without filtering a flattened document surface. PDFKit may
        // draw tiles off the main thread; read the atomic mode once per draw.
        CGContextSaveGState(context);
        CGContextBeginTransparencyLayer(context, nullptr);
        CGContextSetRGBFillColor(context, 1, 1, 1, 1);
        CGContextFillRect(context, CGContextGetClipBoundingBox(context));
    }
    [super drawPage:page toContext:context];
    if (inverted) {
        CGContextSetBlendMode(context, kCGBlendModeDifference);
        CGContextSetRGBFillColor(context, 1, 1, 1, 1);
        CGContextFillRect(context, CGContextGetClipBoundingBox(context));
        CGContextEndTransparencyLayer(context);
        CGContextRestoreGState(context);
    }
}
- (void)drawPage:(PDFPage *)page toBitmapContext:(CGContextRef)context {
    [super drawPage:page toContext:context];
    if (self.invertPageColors) invertBitmap(context);
}
- (NSMenu *)menuForEvent:(NSEvent *)event {
    (void)event;
    return nil;
}
- (void)setNativeFrameSize:(NSSize)size {
    if (NSEqualSizes(size, self.frame.size)) return;
    if (self.geometryWillChange) self.geometryWillChange();
    [super setFrameSize:size];
    if (self.frameSizeChanged) self.frameSizeChanged();
}
- (void)setFrameSize:(NSSize)size {
    const BOOL previewing =
        _liveResize &&
        (_resizePreview || (self.canPreviewResize && self.canPreviewResize()));
    // AppKit's autoresizing mask adds each host-size delta to our frame.
    // During the drag that frame is frozen, so use the actual host bounds.
    if (previewing) size = self.superview.bounds.size;
    if (!_resizePreview && NSEqualSizes(size, self.frame.size)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (previewing && !_resizePreview) {
        _resizePreview = [[FitWidthResizePreview alloc] initWithPDFView:self];
        if (_resizePreview)
            [self.superview addSubview:_resizePreview
                            positioned:NSWindowAbove
                            relativeTo:self];
    }
    if (_liveResize && _resizePreview) {
        [_resizePreview resizeTo:size];
    } else
        [self setNativeFrameSize:size];
    [CATransaction commit];
}
- (void)viewWillStartLiveResize {
    [super viewWillStartLiveResize];
    _liveResize = YES;
}
- (void)viewDidEndLiveResize {
    _liveResize = NO;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [super viewDidEndLiveResize];
    [self finishResizePreview];
    [CATransaction commit];
}
- (void)finishResizePreview {
    if (!_resizePreview) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self setNativeFrameSize:_resizePreview.frame.size];
    [_resizePreview removeFromSuperview];
    _resizePreview = nil;
    [CATransaction commit];
}
- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    if (self.geometryChanged) self.geometryChanged();
}
- (void)mouseDown:(NSEvent *)event {
    if (self.focusIntent) self.focusIntent();
    self.consumedLink = NO;
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    PDFPage *page = [self pageForPoint:point nearest:NO];
    PDFAnnotation *annotation =
        [page annotationAtPoint:[self convertPoint:point toPage:page]];
    if ([annotation.type isEqualToString:@"Link"]) {
        // Consume before PDFKit sees the gesture, including destination-only
        // links. Cmd-click must never first move the source view.
        self.consumedLink = YES;
        PDFDestination *destination = annotation.destination;
        if ([annotation.action isKindOfClass:[PDFActionGoTo class]])
            destination = ((PDFActionGoTo *)annotation.action).destination;
        if (destination && self.linkIntent)
            self.linkIntent(destination, event.modifierFlags);
        else if ([annotation.action isKindOfClass:[PDFActionURL class]])
            [self performAction:annotation.action];
        return;
    }
    [super mouseDown:event];
}
- (void)mouseDragged:(NSEvent *)event {
    if (!self.consumedLink) [super mouseDragged:event];
}
- (void)mouseUp:(NSEvent *)event {
    if (self.consumedLink) {
        self.consumedLink = NO;
        return;
    }
    [super mouseUp:event];
}
- (void)performAction:(PDFAction *)action {
    if ([action isKindOfClass:[PDFActionGoTo class]] && self.linkIntent)
        self.linkIntent(((PDFActionGoTo *)action).destination,
                        NSApp.currentEvent.modifierFlags);
    else if ([action isKindOfClass:[PDFActionURL class]]) {
        NSURL *url = ((PDFActionURL *)action).URL;
        NSString *scheme = url.scheme.lowercaseString;
        if ([scheme isEqualToString:@"https"] ||
            [scheme isEqualToString:@"http"])
            [[NSWorkspace sharedWorkspace] openURL:url];
    }
    // Never execute remote-file, JavaScript, print, or editing actions.
}
// Application history will own Back/Forward; never use PDFKit's stack.
- (void)goBack:(id)sender {
    (void)sender;
}
- (void)goForward:(id)sender {
    (void)sender;
}
@end

@interface ReadOnlyPDFDocument : PDFDocument
@end

@interface ReadOnlyPDFPage : PDFPage
@end
@implementation ReadOnlyPDFDocument
- (Class)pageClass {
    return [ReadOnlyPDFPage class];
}
@end

@implementation ReadOnlyPDFPage
- (NSArray<PDFAnnotation *> *)annotations {
    NSArray<PDFAnnotation *> *annotations = [super annotations];
    for (PDFAnnotation *annotation in annotations)
        if ([annotation.type isEqualToString:@"Widget"])
            annotation.readOnly = YES;
    return annotations;
}
@end

namespace {
void assertGuiThread() { Q_ASSERT(QThread::currentThread() == qApp->thread()); }
bool sameViewport(NSSize a, NSSize b) {
    // PDFKit's huge continuous document coordinates lose a few fractional
    // bits as the clip origin moves. That is not a viewport resize.
    return std::abs(a.width - b.width) < .001 &&
           std::abs(a.height - b.height) < .001;
}

// Transform PDF coordinates to a rotated, top-left crop-box fraction.
QPointF normalizedPoint(PDFPage *page, NSPoint point) {
    NSRect box = [page boundsForBox:kPDFDisplayBoxCropBox];
    double x = (point.x - NSMinX(box)) / box.size.width;
    double y = (point.y - NSMinY(box)) / box.size.height;
    switch ((page.rotation % 360 + 360) % 360) {
    case 90:
        return {y, x};
    case 180:
        return {1 - x, y};
    case 270:
        return {1 - y, 1 - x};
    default:
        return {x, 1 - y};
    }
}
std::optional<Destination> convertDestination(PDFDocument *document,
                                              PDFDestination *native) {
    if (!native || !native.page) return std::nullopt;
    NSUInteger index = [document indexForPage:native.page];
    if (index == NSNotFound || index >= document.pageCount) return std::nullopt;
    NSPoint point = native.point;
    NSRect box = [native.page boundsForBox:kPDFDisplayBoxCropBox];
    // PDFKit uses kPDFDestinationUnspecifiedValue for omitted coordinates.
    if (!std::isfinite(point.x) || point.x == kPDFDestinationUnspecifiedValue)
        point.x = NSMinX(box);
    if (!std::isfinite(point.y) || point.y == kPDFDestinationUnspecifiedValue)
        point.y = NSMaxY(box);
    Destination result{
        {static_cast<int>(index), normalizedPoint(native.page, point)},
        std::nullopt};
    if (std::isfinite(native.zoom) && native.zoom > 0 &&
        native.zoom != kPDFDestinationUnspecifiedValue)
        result.zoom = ZoomState{ZoomMode::Manual, native.zoom};
    return result;
}
ReadOnlyPDFDocument *makeDocument(const QByteArray &bytes) {
    NSData *data = [NSData dataWithBytes:bytes.constData() length:bytes.size()];
    return [[ReadOnlyPDFDocument alloc] initWithData:data];
}

PDFDocument *makeRasterDocument(PdfRevision revision) {
    // The source bytes are immutable for the lifetime of this NSData.
    const auto &bytes = revision->bytes();
    NSData *data = [[NSData alloc]
        initWithBytesNoCopy:const_cast<char *>(bytes.constData())
                     length:bytes.size()
                deallocator:^(void *, NSUInteger) { (void)revision; }];
    return [[ReadOnlyPDFDocument alloc] initWithData:data];
}

Qt::KeyboardModifiers modifiers(NSEventModifierFlags flags) {
    Qt::KeyboardModifiers result;
    // Qt maps macOS Command to ControlModifier, Control to MetaModifier.
    if (flags & NSEventModifierFlagCommand) result |= Qt::ControlModifier;
    if (flags & NSEventModifierFlagControl) result |= Qt::MetaModifier;
    if (flags & NSEventModifierFlagShift) result |= Qt::ShiftModifier;
    if (flags & NSEventModifierFlagOption) result |= Qt::AltModifier;
    return result;
}

class MacPdfView final : public PdfView {
  public:
    MacPdfView() {
        assertGuiThread();
        setFocusPolicy(Qt::StrongFocus);
        // Keep the Qt host window responsible for native focus and menus.
        setAttribute(Qt::WA_OpaquePaintEvent);
        setAttribute(Qt::WA_NoSystemBackground);
        connect(qApp->styleHints(), &QStyleHints::colorSchemeChanged, this,
                [this] { updateChrome(); });
        scrollIdle_.setSingleShot(true);
        // Consecutive swipes and the handoff to momentum can have a short
        // pause. Keep prepared pages available across that pause so the next
        // swipe does not have to wait for PDFKit to catch up.
        scrollIdle_.setInterval(160);
        connect(&scrollIdle_, &QTimer::timeout, this,
                [this] { finishScroll(); });
        installNativeView();
    }
    ~MacPdfView() override {
        assertGuiThread();
        // Context-bound queued Qt callbacks are cancelled by QObject teardown.
        removeNativeView();
    }

  private:
    void installNativeView() {
        observers_ = [NSMutableArray new];
        NSView *host = (__bridge NSView *)(reinterpret_cast<void *>(winId()));
        view_ = [[ReadOnlyPDFView alloc] initWithFrame:host.bounds];
        view_.pageLayers = [NativePageLayers new];
        view_.pageLayers.pdfView = view_;
        view_.invertPageColors = inverted_;
        [view_.pageLayers setInverted:inverted_];
        view_.displayMode = kPDFDisplaySinglePageContinuous;
        view_.displayDirection = kPDFDisplayDirectionVertical;
        view_.displayBox = kPDFDisplayBoxCropBox;
        view_.minScaleFactor = 0.1;
        view_.maxScaleFactor = 10.0;
        view_.autoScales = NO;
        updateChrome();
        view_.linkIntent =
            ^(PDFDestination *destination, NSEventModifierFlags flags) {
              if (auto target = convertDestination(view_.document, destination))
                  emit navigationRequested(*target, modifiers(flags));
            };
        view_.geometryWillChange = ^{
          finishScroll();
          // Preserve PDF coordinates before PDFKit changes its viewport/layout.
          // Keep the same intent through subsequent native layout callbacks.
          if (ready_ && !applying_ && !pending_ && isVisible()) {
              auto state = captureState();
              // Native scroll origins are rounded to backing pixels. Reuse the
              // unrounded PDF anchor if the reader has not scrolled since our
              // last apply, rather than accumulating that rounding on resize.
              if (appliedAnchor_ && state.anchor.page == appliedAnchor_->page &&
                  state.anchor.position == appliedAnchor_->position)
                  state.anchor = requestedAnchor_;
              resizeState_ = state;
          }
        };
        view_.frameSizeChanged = ^{
          if (resizeState_) {
              const auto state = *resizeState_;
              resizeState_.reset();
              NSClipView *clip = clipView(view_);
              if (clip.bounds.size.width >= 2 && clip.bounds.size.height >= 2) {
                  // Fit and restore the anchor before AppKit presents the
                  // resized window, including during its mouse tracking loop.
                  apply(state, false);
                  viewportSize_ = clip.bounds.size;
                  geometryDirty_ = false;
                  [view_.pageLayers watchLayer:view_.documentView.layer];
                  scheduleUpdate(false);
                  return;
              }
              pending_ = state;
          }
          scheduleUpdate(true);
        };
        view_.canPreviewResize = ^BOOL {
          return ready_ && !applying_ && !pending_ && isVisible() &&
                 zoom_.mode == ZoomMode::FitWidth;
        };
        view_.geometryChanged = ^{ scheduleUpdate(true); };
        view_.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [host addSubview:view_];
        view_.focusIntent = ^{
          finishScroll();
          focusDocument();
        };
        observe(PDFViewPageChangedNotification, view_, false);
        observe(PDFViewScaleChangedNotification, view_, false);
        observe(PDFViewDocumentChangedNotification, view_, true);
        observe(PDFViewVisiblePagesChangedNotification, view_, false);
    }
    void removeNativeView() {
        view_.linkIntent = nil;
        view_.geometryChanged = nil;
        view_.geometryWillChange = nil;
        view_.frameSizeChanged = nil;
        view_.canPreviewResize = nil;
        view_.focusIntent = nil;
        for (id token in observers_)
            [[NSNotificationCenter defaultCenter] removeObserver:token];
        finishScroll();
        observedClip_ = nil;
        clipObserver_ = nil;
        liveScrollObserver_ = nil;
        [view_ finishResizePreview];
        [view_ removeFromSuperview];
        view_.document = nil;
        view_ = nil;
    }

  public:
    bool attachRevision(PdfRevision revision, QString &error) override {
        assertGuiThread();
        if (!revision || revision->pageCount() <= 0) {
            error = "No valid document revision supplied.";
            return false;
        }
        // Independent PDFKit objects avoid selection/form/cache interaction
        // between views. Immutable backing bytes and metadata remain shared.
        ReadOnlyPDFDocument *candidate = makeDocument(revision->bytes());
        if (!candidate || candidate.isLocked ||
            candidate.pageCount !=
                static_cast<NSUInteger>(revision->pageCount())) {
            error = "PDFKit could not attach this revision.";
            return false;
        }
        [view_ finishResizePreview];
        finishScroll();
        ready_ = false;
        appliedAnchor_.reset();
        revision_ = std::move(revision);
        pending_ = ViewState{};
        [view_.pageLayers resetRasterSource];
        view_.invertPageColors = inverted_;
        [view_.pageLayers setInverted:inverted_];
        view_.document = candidate;
        observeClip();
        scheduleUpdate(true);
        return true;
    }
    PdfRevision revision() const override { return revision_; }
    bool isReady() const override { return ready_; }
    ViewState captureState() const override {
        // A queued navigation/restore is already the tab's intended state.
        // Preserve it if a checkpoint or quit occurs before the native update.
        if (pending_) return *pending_;
        ViewState result;
        result.zoom = zoom_;
        result.zoom.factor = view_.scaleFactor;
        result.appearance = appearance_;
        NSClipView *clip = clipView(view_);
        if (!revision_ || !clip) return result;
        NSView *documentView = view_.documentView;
        NSRect visible = clip.documentVisibleRect;
        NSPoint topLeft = NSMakePoint(NSMinX(visible), documentView.isFlipped
                                                           ? NSMinY(visible)
                                                           : NSMaxY(visible));
        NSPoint inView = [view_ convertPoint:topLeft fromView:documentView];
        // Use the viewport's horizontal center to identify the top page.
        // A wide preceding (rotated) page can otherwise be nearer to the left
        // margin than the page actually occupying the viewport.
        inView.x = NSMidX(view_.bounds);
        // Fit Page can expose the preceding page's edge above PDFKit's page
        // gutter, especially at the end of the document. Ignore that gutter
        // when choosing the page, but retain the true viewport origin below.
        const double inset = std::min(16.0, view_.bounds.size.height / 4);
        inView.y += view_.isFlipped ? inset : -inset;
        const NSPoint inDocument = [documentView convertPoint:inView
                                                     fromView:view_];
        PDFPage *page = anchorPage_;
        NSRect rect = NSZeroRect;
        if (page && page.document == view_.document) rect = pageRect(page);
        if (!NSPointInRect(inDocument, rect)) {
            page = [view_ pageForPoint:inView nearest:YES];
            if (!page) return result;
            rect = pageRect(page);
            anchorPage_ = page;
        }
        result.anchor.page =
            static_cast<int>([view_.document indexForPage:page]);
        result.anchor.position = {
            (topLeft.x - NSMinX(rect)) / rect.size.width,
            documentView.isFlipped
                ? (topLeft.y - NSMinY(rect)) / rect.size.height
                : (NSMaxY(rect) - topLeft.y) / rect.size.height};
        return result;
    }
    void restoreState(const ViewState &state) override {
        [view_ finishResizePreview];
        finishScroll();
        pending_ = state;
        scheduleUpdate(true);
    }
    bool navigate(const Destination &destination) override {
        if (!revision_ || destination.anchor.page < 0 ||
            destination.anchor.page >= pageCount() ||
            !std::isfinite(destination.anchor.position.x()) ||
            !std::isfinite(destination.anchor.position.y()))
            return false;
        ViewState state = pending_.value_or(captureState());
        state.anchor = destination.anchor;
        if (destination.zoom) state.zoom = *destination.zoom;
        restoreState(state);
        return true;
    }
    void setZoom(ZoomState zoom) override {
        ViewState state = pending_.value_or(captureState());
        state.zoom = zoom;
        restoreState(state);
    }
    void setAppearanceMode(AppearanceMode mode) override {
        appearance_ = mode;
        if (pending_) pending_->appearance = mode;
    }
    void setInverted(bool inverted) override {
        inverted_ = inverted;
        updateDocumentAppearance();
    }

    void copySelection() override { [view_ copy:nil]; }
    void focusDocument() override {
        setFocus(Qt::OtherFocusReason);
        [view_.window makeFirstResponder:view_];
    }

    void focusControl(QWidget *control) override {
        control->setFocus(Qt::OtherFocusReason);
        NSView *host = (__bridge NSView *)(reinterpret_cast<void *>(
            control->window()->winId()));
        [host.window makeFirstResponder:host];
    }

  protected:
    void showEvent(QShowEvent *event) override {
        PdfView::showEvent(event);
        scheduleUpdate(true);
    }
    void hideEvent(QHideEvent *event) override {
        finishScroll();
        PdfView::hideEvent(event);
    }

  private:
    void updateChrome() {
        // Native chrome follows the UI, independently of the PDF override.
        const bool dark =
            qApp->styleHints()->colorScheme() == Qt::ColorScheme::Dark;
        if (chromeDocument_ == view_.documentView && chromeDark_ == dark)
            return;
        chromeDocument_ = view_.documentView;
        chromeDark_ = dark;
        view_.appearance =
            [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua
                                               : NSAppearanceNameAqua];
        [view_.appearance performAsCurrentDrawingAppearance:^{
          view_.backgroundColor = NSColor.windowBackgroundColor;
          NSScrollView *scroll = [view_.documentView enclosingScrollView];
          scroll.backgroundColor = NSColor.windowBackgroundColor;
          scroll.contentView.backgroundColor = NSColor.windowBackgroundColor;
        }];
    }
    void updateDocumentAppearance() {
        if (view_.invertPageColors == inverted_) return;
        [view_ finishResizePreview];
        auto document = view_.document;
        if (!document) {
            view_.invertPageColors = inverted_;
            [view_.pageLayers setInverted:inverted_];
            return;
        }
        // Reattaching the same document makes PDFKit spend progressively
        // longer updating page visibility. A fresh view also draws all its
        // tiles in the new appearance, while the PDFDocument and selection
        // stay available.
        const auto state = captureState();
        auto selection = view_.currentSelection;
        NSResponder *responder = view_.window.firstResponder;
        const bool focused = [responder isKindOfClass:NSView.class] &&
                             [(NSView *)responder isDescendantOf:view_];
        applying_ = true;
        removeNativeView();
        installNativeView();
        view_.document = document;
        view_.currentSelection = selection;
        if (focused) [view_.window makeFirstResponder:view_];
        applying_ = false;
        restoreState(state);
    }

    NSRect pageRect(PDFPage *page) const {
        NSRect rect =
            [view_ convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                      fromPage:page];
        return [view_.documentView convertRect:rect fromView:view_];
    }
    void observe(NSString *name, id object, bool geometry) {
        id token = [[NSNotificationCenter defaultCenter]
            addObserverForName:name
                        object:object
                         queue:nil
                    usingBlock:^(NSNotification *) {
                      // A native zoom also changes the clip size as scrollers
                      // appear. Record the gesture before that later geometry
                      // update can reapply the previous fit mode.
                      if ([name isEqualToString:
                                    PDFViewScaleChangedNotification] &&
                          !applying_ && !pending_ && !resizeState_ && revision_)
                          zoom_ = {ZoomMode::Manual, view_.scaleFactor};
                      scheduleUpdate(geometry);
                    }];
        [observers_ addObject:token];
    }
    void observeClip() {
        NSClipView *clip = clipView(view_);
        if (clip == observedClip_) return;
        finishScroll();
        for (id token : {clipObserver_, liveScrollObserver_}) {
            if (!token) continue;
            [NSNotificationCenter.defaultCenter removeObserver:token];
            [observers_ removeObject:token];
        }
        clipObserver_ = nil;
        liveScrollObserver_ = nil;
        observedClip_ = clip;
        if (!clip) return;
        clip.postsBoundsChangedNotifications = YES;
        clipObserver_ = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSViewBoundsDidChangeNotification
                        object:clip
                         queue:nil
                    usingBlock:^(NSNotification *) { scheduleUpdate(false); }];
        [observers_ addObject:clipObserver_];

        auto *center = NSNotificationCenter.defaultCenter;
        NSScrollView *scroll = view_.documentView.enclosingScrollView;
        liveScrollObserver_ =
            [center addObserverForName:NSScrollViewDidLiveScrollNotification
                                object:scroll
                                 queue:nil
                            usingBlock:^(NSNotification *) { liveScrolled(); }];
        [observers_ addObject:liveScrollObserver_];
    }
    void finishScroll() {
        scrollViewport_.reset();
        scrollHasPreview_ = false;
        NSClipView *clip = scrollClip_;
        if (!clip) return;
        scrollClip_ = nil;
        scrollIdle_.stop();
        // AppKit sends a bounds change for movement since notifications were
        // paused, letting PDFKit catch up to the latest scroll position.
        clip.postsBoundsChangedNotifications = YES;
        [view_.pageLayers removeScrollPreview];
    }
    void liveScrolled() {
        // Visibility checks scale with the number of pages in PDFKit's
        // continuous layout. Coalesce them only for very large documents.
        if (pageCount() < largeDocumentPages || applying_ || pending_ ||
            resizeState_ || !isVisible())
            return;
        NSClipView *clip = observedClip_;
        if (!clip) return;
        const NSRect visible = clip.documentVisibleRect;
        const bool vertical = scrollViewport_ &&
                              visible.origin.x == scrollViewport_->origin.x &&
                              sameViewport(visible.size, scrollViewport_->size);
        const double step =
            vertical ? NSMinY(visible) - NSMinY(*scrollViewport_) : 0;
        const bool canCoalesce =
            vertical && std::abs(step) < visible.size.height / 4;
        const auto withinPages = [visible](NSRect pages) {
            return !NSIsEmptyRect(pages) &&
                   NSMinY(visible) >= NSMinY(pages) &&
                   NSMaxY(visible) <= NSMaxY(pages);
        };
        if (scrollClip_ == clip && canCoalesce) {
            if (withinPages(scrollPages_) &&
                (!scrollHasPreview_ ||
                 NSIntersectsRect(scrollNativePages_, visible))) {
                scrollViewport_ = visible;
                scrollIdle_.start();
                return;
            }
            const bool before = NSMinY(visible) < NSMinY(scrollPages_);
            PDFDocument *document = view_.document;
            const bool towardFirst = before == view_.documentView.isFlipped;
            // The raster covers the incoming page while PDFKit still owns
            // the outgoing page. Reconcile once the outgoing page has left.
            if (!scrollHasPreview_ &&
                (towardFirst ? scrollFirst_ > 0
                             : scrollLast_ + 1 < document.pageCount)) {
                const auto next =
                    towardFirst ? scrollFirst_ - 1 : scrollLast_ + 1;
                const NSRect rect = pageRect([document pageAtIndex:next]);
                const NSRect extended = NSUnionRect(scrollPages_, rect);
                if (withinPages(extended) &&
                    [view_.pageLayers showScrollPreview:next inRect:rect]) {
                    scrollHasPreview_ = true;
                    scrollPages_ = extended;
                    scrollViewport_ = visible;
                    scrollIdle_.start();
                    return;
                }
            }
        }
        // Reconcile PDFKit once the viewport leaves prepared coverage.
        finishScroll();
        scrollViewport_ = visible;
        if (!canCoalesce) return;
        NSRect pages = NSZeroRect;
        PDFDocument *document = view_.document;
        NSUInteger first = document.pageCount;
        NSUInteger last = 0;
        for (PDFPage *page in view_.visiblePages) {
            const auto rect = pageRect(page);
            if (NSIntersectsRect(rect, visible)) {
                pages = NSUnionRect(pages, rect);
                const auto index = [document indexForPage:page];
                first = std::min(first, index);
                last = std::max(last, index);
            }
        }
        if (NSIsEmptyRect(pages)) return;
        scrollFirst_ = first;
        scrollLast_ = last;
        scrollNativePages_ = pages;
        // The gap around a prepared page can scroll into view without any
        // drawing. Extend up to the next paper edge in each direction.
        NSView *documentView = view_.documentView;
        const bool flipped = documentView.isFlipped;
        double start = NSMinY(documentView.bounds);
        double end = NSMaxY(documentView.bounds);
        if (first > 0) {
            const auto previous = pageRect([document pageAtIndex:first - 1]);
            if (flipped)
                start = NSMaxY(previous);
            else
                end = NSMinY(previous);
        }
        if (last + 1 < document.pageCount) {
            const auto next = pageRect([document pageAtIndex:last + 1]);
            if (flipped)
                end = NSMinY(next);
            else
                start = NSMaxY(next);
        }
        if (start <= NSMinY(pages) && end >= NSMaxY(pages)) {
            pages.origin.y = start;
            pages.size.height = end - start;
        }
        if (!withinPages(pages)) return;
        scrollPages_ = pages;
        scrollClip_ = clip;
        clip.postsBoundsChangedNotifications = NO;
        scrollIdle_.start();
    }
    void scheduleUpdate(bool geometry) {
        if (applying_ || resizeState_) return;
        // A scale gesture can resize the clip before PDFKit announces its new
        // scale. Let that layout settle before applying the saved zoom intent.
        NSClipView *clip = clipView(view_);
        if (clip && !sameViewport(clip.bounds.size, viewportSize_))
            geometry = true;
        if (geometry) finishScroll();
        geometryDirty_ |= geometry;
        if (scheduled_) return;
        scheduled_ = true;
        QTimer::singleShot(0, this, [this] {
            scheduled_ = false;
            if (!revision_) return;
            observeClip();
            // Scrolling must not reset the native appearance.
            if (geometryDirty_ || chromeDocument_ != view_.documentView) {
                updateChrome();
            }
            NSClipView *clip = clipView(view_);
            if (!isVisible() || !view_.window || !clip ||
                clip.bounds.size.width < 2 || clip.bounds.size.height < 2)
                return;
            const bool first = !ready_;
            ready_ = true;
            // PDFKit can resize its clip view after the outer frame callback.
            // Treat that final viewport change as geometry, not a zoom gesture.
            const NSSize viewport = clip.bounds.size;
            const bool viewportChanged = !sameViewport(viewport, viewportSize_);
            viewportSize_ = viewport;
            const bool geometry =
                std::exchange(geometryDirty_, false) || viewportChanged;
            if (pending_ || geometry) {
                const bool navigate = pending_.has_value();
                ViewState state = pending_.value_or(captureState());
                pending_.reset();
                apply(state, navigate);
                viewportSize_ = clip.bounds.size;
            } else if (!applying_ &&
                       std::abs(view_.scaleFactor - zoom_.factor) > 0.00001) {
                zoom_ = {ZoomMode::Manual, view_.scaleFactor};
            }
            // apply() can change the scale while suppressing native geometry
            // notifications. Refresh after it, so temporary images never keep
            // the previous zoom's pixel density until another scroll occurs.
            [view_.pageLayers watchLayer:view_.documentView.layer];
            if (pageCount() >= largeDocumentPages)
                [view_.pageLayers prefetchNearVisiblePages:revision_];
            if (first) emit readyForRestore();
            emit stateChanged();
        });
    }
    void apply(ViewState state, bool navigate) {
        applying_ = true;
        state.anchor.page = std::clamp(state.anchor.page, 0, pageCount() - 1);
        if (!std::isfinite(state.anchor.position.x()) ||
            !std::isfinite(state.anchor.position.y()))
            state.anchor.position = {};
        appearance_ = state.appearance;
        zoom_ = state.zoom;
        PDFPage *page = [view_.document pageAtIndex:state.anchor.page];
        if (navigate) [view_ goToPage:page];
        NSClipView *clip = clipView(view_);
        double factor = zoom_.factor;
        if (zoom_.mode == ZoomMode::FitWidth)
            factor = view_.scaleFactorForSizeToFit;
        if (zoom_.mode == ZoomMode::FitPage) {
            NSRect rect = pageRect(page);
            factor = view_.scaleFactor *
                     std::min(clip.bounds.size.width / rect.size.width,
                              clip.bounds.size.height / rect.size.height);
        }
        if (!std::isfinite(factor) || factor <= 0) factor = 1;
        view_.scaleFactor = std::clamp(factor, 0.1, 10.0);
        [view_ layoutDocumentView];
        // PDFKit's proposed fit factor can use the pre-resize viewport,
        // before a vertical scroller takes space. Fit the laid-out document
        // against the final clip width, including page-break margins.
        if (zoom_.mode != ZoomMode::Manual) {
            for (int attempt = 0; attempt < 3; ++attempt) {
                const double available = clip.bounds.size.width;
                const double documentWidth =
                    view_.documentView.frame.size.width;
                if (documentWidth <= available + .5) break;
                const auto margins = view_.pageBreakMargins;
                const double gutter =
                    view_.displaysPageBreaks ? margins.left + margins.right : 0;
                const double corrected = view_.scaleFactor *
                                         std::max(1.0, available - gutter - 1) /
                                         std::max(1.0, documentWidth - gutter);
                view_.scaleFactor = std::clamp(corrected, 0.1, 10.0);
                [view_ layoutDocumentView];
            }
        }
        zoom_.factor = view_.scaleFactor;
        NSRect rect = pageRect(page);
        NSView *doc = view_.documentView;
        NSPoint point = NSMakePoint(
            NSMinX(rect) + state.anchor.position.x() * rect.size.width,
            doc.isFlipped
                ? NSMinY(rect) + state.anchor.position.y() * rect.size.height
                : NSMaxY(rect) - state.anchor.position.y() * rect.size.height -
                      clip.bounds.size.height);
        [clip
            scrollToPoint:[clip
                              constrainBoundsRect:NSMakeRect(
                                                      point.x, point.y,
                                                      clip.bounds.size.width,
                                                      clip.bounds.size.height)]
                              .origin];
        [[doc enclosingScrollView] reflectScrolledClipView:clip];
        applying_ = false;
        requestedAnchor_ = state.anchor;
        appliedAnchor_ = captureState().anchor;
    }
    ReadOnlyPDFView *__strong view_;
    NSMutableArray *__strong observers_;
    NSClipView *__weak observedClip_;
    mutable PDFPage *__weak anchorPage_;
    NSView *__weak chromeDocument_;
    NSSize viewportSize_ = NSZeroSize;
    id __strong clipObserver_;
    id __strong liveScrollObserver_;
    NSClipView *__weak scrollClip_;
    std::optional<NSRect> scrollViewport_;
    NSRect scrollPages_ = NSZeroRect;
    NSRect scrollNativePages_ = NSZeroRect;
    NSUInteger scrollFirst_ = 0;
    NSUInteger scrollLast_ = 0;
    bool scrollHasPreview_ = false;
    QTimer scrollIdle_;
    PdfRevision revision_;
    std::optional<ViewState> pending_;
    std::optional<ViewState> resizeState_;
    std::optional<Anchor> appliedAnchor_;
    Anchor requestedAnchor_;
    ZoomState zoom_;
    AppearanceMode appearance_ = AppearanceMode::FollowSystem;
    bool ready_ = false, scheduled_ = false, geometryDirty_ = false,
         applying_ = false;
    bool inverted_ = false, chromeDark_ = false;
};
} // namespace

PdfRevision preparePdfDocument(const QString &path, RevisionId revision,
                               QString &error) {
    assertGuiThread();
    auto snapshot = readFileSnapshot(path);
    error = snapshot.error;
    if (!error.isEmpty()) return {};
    return preparePdfDocumentBytes(std::move(snapshot.bytes), revision, error);
}

PdfRevision preparePdfDocumentBytes(QByteArray bytes, RevisionId revision,
                                    QString &error) {
    assertGuiThread();
    error.clear();
    PDFDocument *document = makeDocument(bytes);
    if (!document) {
        error = "PDFKit could not load this file as a PDF.";
        return {};
    }
    if (document.isLocked) {
        error = "Password-protected PDFs are unsupported.";
        return {};
    }
    if (!document.pageCount) {
        error = "This PDF contains no pages.";
        return {};
    }
    QVector<QString> labels;
    for (NSUInteger index = 0; index < document.pageCount; ++index)
        labels.append(
            QString::fromNSString(([document pageAtIndex:index].label
                                       ? [document pageAtIndex:index].label
                                       : @"")));
    quint64 id = 0;
    auto extract = [&](auto &&self, PDFOutline *parent,
                       int depth) -> QVector<OutlineNode> {
        QVector<OutlineNode> nodes;
        if (depth > 128) return nodes;
        for (NSUInteger i = 0; i < parent.numberOfChildren; ++i) {
            PDFOutline *child = [parent childAtIndex:i];
            PDFDestination *destination = child.destination;
            if ([child.action isKindOfClass:[PDFActionGoTo class]])
                destination = ((PDFActionGoTo *)child.action).destination;
            nodes.append(
                {++id, QString::fromNSString((child.label ? child.label : @"")),
                 convertDestination(document, destination),
                 self(self, child, depth + 1)});
        }
        return nodes;
    };
    auto outline = extract(extract, document.outlineRoot, 0);
    return std::make_shared<const PdfDocument>(
        revision, std::move(bytes), std::move(labels), std::move(outline));
}

std::unique_ptr<PdfView> createPdfView() {
    return std::make_unique<MacPdfView>();
}
