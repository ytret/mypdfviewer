#include "documents/file_snapshot.h"
#include "pdf_readiness.h"
#include "pdf_view.h"
#include "preview_host.h"

#include <QApplication>
#include <QFileInfo>
#include <QShowEvent>
#include <QStyleHints>
#include <QThread>
#include <QTimer>
#include <QVBoxLayout>
#include <QWindow>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <limits>
#include <memory>
#include <utility>

#import <AppKit/AppKit.h>
#import <IOSurface/IOSurface.h>
#import <PDFKit/PDFKit.h>
#include <QElapsedTimer>
#import <QuartzCore/QuartzCore.h>

@interface ReadOnlyPDFView : PDFView <PdfTileDrawReporting>
@property(nonatomic, copy, nullable) PdfTileDrawBlock pageTileDrawn;
@property(nonatomic, copy) void (^linkIntent)
    (PDFDestination *, NSEventModifierFlags);
@property(nonatomic, copy) void (^geometryChanged)(void);
@property(nonatomic, copy) void (^geometryWillChange)(void);
@property(nonatomic, copy) void (^frameSizeChanged)(void);
@property(nonatomic, copy) std::optional<ViewState> (^resizePreviewState)(void);
@property(nonatomic, copy) std::optional<Anchor> (^currentAnchor)(void);
@property(nonatomic, copy) void (^focusIntent)(void);
@property(nonatomic) BOOL consumedLink;
@property(nonatomic, weak) NSScrollView *scrollSurface;
@property(nonatomic, copy) void (^scrollIntent)(void);
@property(nonatomic, copy) BOOL (^interactionReady)(void);
@property(nonatomic, copy) BOOL (^interactionSettled)(void);
@property(nonatomic, copy) void (^deferredClickIntent)(NSEvent *, NSEvent *);
@property(atomic) BOOL invertPageColors;
- (void)drawPage:(PDFPage *)page toBitmapContext:(CGContextRef)context;
- (BOOL)usesBrowseTool;
- (void)setPointerTool:(PointerTool)tool;
- (void)cancelPan;
- (void)refreshHoverArea;
- (void)setPreviewOffset:(preview::Point)preview;
// Live position of the frozen native viewport in document coordinates.
@property(nonatomic, copy) preview::Point (^nativeOffsetProvider)(void);
- (void)setPaneResizeActive:(BOOL)active;
- (void)finishResizePreview;
- (void)completeResizeHandoff;
- (void)holdPreviewForHandoff:(NSView *)preview;
@end

namespace {
NSClipView *clipView(PDFView *view) {
    return view.documentView.enclosingScrollView.contentView;
}

NSRect pageRect(PDFView *view, PDFPage *page) {
    if (!page) return NSZeroRect;
    const NSRect rect =
        [view convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                 fromPage:page];

    return [view.documentView convertRect:rect fromView:view];
}

std::optional<NSUInteger> firstPageAtTop(PDFView *view, double top) {
    PDFDocument *document = view.document;
    const bool flipped = view.documentView.isFlipped;
    NSUInteger lower = 0;
    NSUInteger upper = document.pageCount;

    while (lower < upper) {
        const auto middle = lower + (upper - lower) / 2;
        const NSRect rect = pageRect(view, [document pageAtIndex:middle]);

        if (NSIsEmptyRect(rect)) return std::nullopt;
        const bool before = flipped ? NSMaxY(rect) <= top : NSMinY(rect) >= top;

        if (before)
            lower = middle + 1;
        else
            upper = middle;
    }

    return lower;
}

constexpr auto pageBitmapFormat =
    static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst) |
    kCGBitmapByteOrder32Little;

// A whole page cannot spend more than this on one raster. Rasters that would
// exceed it are rendered as a crop of the reading area instead, so text stays
// at device resolution however far the reader zooms in.
constexpr double rasterMaxSide = 4094.0;
constexpr double rasterMaxPixels = 8 * 1024 * 1024;
// Sharp crops are tiles, so scrolling renders only the newly exposed strips
// and a late tile repairs a small patch instead of the whole viewport.
constexpr double tilePixels = 1024;
// Bounds the memory one page can claim while the viewport is very large.
constexpr int tileBudgetPerPage = 24;

bool rasterOverBudget(double width, double height) {
    return width > rasterMaxSide || height > rasterMaxSide ||
           width * height > rasterMaxPixels - 16384;
}

std::pair<size_t, size_t> pageBitmapSize(NSSize size, double &scale) {
    const double w = size.width, h = size.height;

    if (!std::isfinite(w) || !std::isfinite(h) || w <= 0 || h <= 0 ||
        !std::isfinite(scale) || scale <= 0)
        return {};
    scale = std::min({scale, rasterMaxSide / w, rasterMaxSide / h,
                      std::sqrt((rasterMaxPixels - 16384) / (w * h))});
    // Avoid adding a pixel when multiplication only exceeds an integer by
    // floating-point roundoff (for example 600 * 2.7).
    return {static_cast<size_t>(std::ceil(w * scale - 1e-7)),
            static_cast<size_t>(std::ceil(h * scale - 1e-7))};
}

// PDFKit's tile transforms can differ from the requested scale by a few
// floating-point units. Glyphs on pixel boundaries then snap differently from
// the worker's tiles. Use the same device grid for both drawing paths.
void alignPageRasterTransform(CGContextRef context) {
    const auto original = CGContextGetCTM(context);
    auto aligned = original;
    const auto scale = [](double value) {
        return std::round(value * 1e9) / 1e9;
    };
    aligned.a = scale(original.a);
    aligned.b = scale(original.b);
    aligned.c = scale(original.c);
    aligned.d = scale(original.d);
    aligned.tx = std::round(original.tx);
    aligned.ty = std::round(original.ty);
    CGContextConcatCTM(context, CGAffineTransformInvert(original));
    CGContextConcatCTM(context, aligned);
}

// PDFKit's paper and tile layers independently cover a fractional last pixel,
// leaving white paper visible beside inverted content. Clip the composed page
// to the same whole-pixel extent used by the preview, without moving its text.
void alignNativePageEdges(CALayer *root, double density) {
    if ([NSStringFromClass(root.class) isEqualToString:@"PDFPageLayer"]) {
        CGRect bounds = root.bounds;
        bounds.size.width = std::round(bounds.size.width * density) / density;
        bounds.size.height = std::round(bounds.size.height * density) / density;
        CALayer *mask = root.mask ? root.mask : [CALayer layer];
        mask.frame = bounds;
        mask.backgroundColor = NSColor.blackColor.CGColor;
        root.mask = mask;
        return;
    }
    for (CALayer *child in root.sublayers)
        alignNativePageEdges(child, density);
}

void paintPageBitmap(CGContextRef context, size_t width, size_t height,
                     double scale, void (^draw)(CGContextRef)) {
    CGContextSetRGBFillColor(context, 1, 1, 1, 1);
    CGContextFillRect(context, CGRectMake(0, 0, width, height));
    CGContextScaleCTM(context, scale, scale);
    draw(context);
}

CGImageRef drawPageImage(NSSize size, double &scale, CGColorSpaceRef space,
                         void (^draw)(CGContextRef)) CF_RETURNS_RETAINED {
    const auto [width, height] = pageBitmapSize(size, scale);

    if (!width || !height) return nullptr;
    const bool fallback = !space;

    if (fallback) space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(
        nullptr, width, height, 8, width * 4, space, pageBitmapFormat);

    if (fallback) CGColorSpaceRelease(space);
    if (!context) return nullptr;
    paintPageBitmap(context, width, height, scale, draw);
    CGImageRef pixels = CGBitmapContextCreateImage(context);
    CGContextRelease(context);

    return pixels;
}

id drawScrollPageSurface(NSSize size, double &scale, NSColorSpace *space,
                         void (^draw)(CGContextRef)) {
    const auto [width, height] = pageBitmapSize(size, scale);
    NSData *profile = space.ICCProfileData;

    if (!width || !height || !profile) return nil;
    constexpr std::uint32_t bgra = 0x42475241;
    NSDictionary *properties = @{
        (__bridge NSString *)kIOSurfaceWidth : @(width),
        (__bridge NSString *)kIOSurfaceHeight : @(height),
        (__bridge NSString *)kIOSurfaceBytesPerElement : @4,
        (__bridge NSString *)kIOSurfaceBytesPerRow :
            @(IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4)),
        (__bridge NSString *)kIOSurfacePixelFormat : @(bgra)
    };
    IOSurfaceRef surface =
        IOSurfaceCreate((__bridge CFDictionaryRef)properties);

    if (!surface) return nil;
    id retained = CFBridgingRelease(surface);

    if (IOSurfaceLock(surface, 0, nullptr) != kIOReturnSuccess) return nil;
    CGContextRef context = CGBitmapContextCreate(
        IOSurfaceGetBaseAddress(surface), width, height, 8,
        IOSurfaceGetBytesPerRow(surface), space.CGColorSpace, pageBitmapFormat);

    if (context) {
        paintPageBitmap(context, width, height, scale, draw);
        CGContextRelease(context);
    }
    const auto status = IOSurfaceUnlock(surface, 0, nullptr);

    if (!context || status != kIOReturnSuccess) return nil;
    IOSurfaceSetValue(surface, CFSTR("IOSurfaceColorSpace"),
                      (__bridge CFDataRef)profile);

    return retained;
}

CGImageRef drawPageImage(ReadOnlyPDFView *view, PDFPage *page, NSSize size,
                         double &scale) CF_RETURNS_RETAINED {
    return drawPageImage(size, scale, view.window.colorSpace.CGColorSpace,
                         ^(CGContextRef context) {
                           [view drawPage:page toBitmapContext:context];
                         });
}

void invertBitmap(CGContextRef context) {
    // The bitmap is opaque. A shared surface can have padding after each row.
    // Invert the color bytes in place and keep glyph coverage and alpha.
    auto *pixels =
        static_cast<std::uint32_t *>(CGBitmapContextGetData(context));
    const auto width = CGBitmapContextGetWidth(context);
    const auto height = CGBitmapContextGetHeight(context);
    const auto stride =
        CGBitmapContextGetBytesPerRow(context) / sizeof(*pixels);

    for (size_t y = 0; y < height; ++y) {
        auto *row = pixels + y * stride;

        for (size_t x = 0; x < width; ++x)
            row[x] ^= 0x00ffffff;
    }
}

PDFDocument *makeRasterDocument(PdfRevision revision);
} // namespace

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
@implementation NativePageImage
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
// Device-resolution crop of one page for the area the reader is looking at.
// `covered` is normalized to the page with a top-left origin; the result
// reports the rect it actually rendered after fitting the raster budget.
- (NativePageImage *)previewSliceAtIndex:(NSUInteger)index
                                   scale:(double)scale
                          normalizedRect:(CGRect)covered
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
      CGContextConcatCTM(context, CGPDFPageGetDrawingTransform(
                                      page.pageRef, kCGPDFCropBox,
                                      CGRectMake(0, 0, size.width, size.height),
                                      0, true));
      alignPageRasterTransform(context);
      CGContextDrawPDFPage(context, page.pageRef);

      if (inverted) invertBitmap(context);
    };
    id pixels = drawScrollPageSurface(size, density, space, draw);

    if (!pixels)
        pixels = CFBridgingRelease(
            drawPageImage(size, density, space.CGColorSpace, draw));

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
      CGContextConcatCTM(context, CGPDFPageGetDrawingTransform(
                                      page.pageRef, kCGPDFCropBox,
                                      CGRectMake(0, 0, size.width, size.height),
                                      0, true));
      // Move the crop's bottom-left to the bitmap origin, then keep only it.
      CGContextTranslateCTM(context, -NSMinX(slice), -sliceTop);
      CGContextClipToRect(context, CGRectMake(NSMinX(slice), sliceTop,
                                              NSWidth(slice), NSHeight(slice)));
      alignPageRasterTransform(context);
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

std::vector<preview::PageLayout> CapturePreviewLayouts(PDFView *view) {
    NSCAssert(NSThread.isMainThread, @"Main thread required");
    std::vector<preview::PageLayout> layouts;
    const double height = NSHeight(view.documentView.bounds);
    const double factor = NSWidth([view convertRect:view.documentView.bounds
                                           fromView:view.documentView]) /
                          NSWidth(view.documentView.bounds);
    NSClipView *clip = clipView(view);
    const double padX = std::max(
        0.0, (NSWidth(clip.bounds) - NSWidth(view.documentView.bounds)) *
                 factor / 2);
    const double padY = std::max(
        0.0, (NSHeight(clip.bounds) - NSHeight(view.documentView.bounds)) *
                 factor / 2);

    for (NSUInteger i = 0; i < view.document.pageCount; ++i) {
        PDFPage *page = [view.document pageAtIndex:i];
        NSRect rect = pageRect(view, page);
        auto origin =
            preview::fromNative({rect.origin.x, rect.origin.y}, height,
                                rect.size.height, view.documentView.isFlipped);
        layouts.push_back(
            {static_cast<unsigned>(i),
             {{origin.x * factor + padX, origin.y * factor + padY},
              {rect.size.width * factor, rect.size.height * factor}},
             static_cast<int>(page.rotation),
             view.window ? view.window.backingScaleFactor : 1});
    }

    return layouts;
}

// Bitmap dimensions include fractional edge padding. Preserve their pixel
// pitch instead of stretching that padding across the entire paper layer.
static void installPreviewRaster(CALayer *page, NativePageImage *raster) {
    page.contentsGravity = raster.rasterScale < raster.requestedScale
                               ? kCAGravityResize
                               : kCAGravityBottomLeft;
    page.masksToBounds = YES;
    page.contents = raster.pixels;
}

// Independent of PDFKit's private page-layer tree. All layer/cache work is
// main-thread only.
@implementation PreviewHost {
    std::vector<preview::PageLayout> _layouts;
    PageRasterSource *_source;
    dispatch_queue_t _queue;
    NSMutableDictionary<NSString *, NativePageImage *> *_cache;
    NSMutableDictionary<NSString *, NSNumber *> *_costs;
    NSMutableArray<NSString *> *_lru;
    NSString *_signature;
    size_t _bytes;
    NSMutableDictionary<NSNumber *, CALayer *> *_pages;
    // Sharp crops drawn over page rasters that had to be downscaled at high
    // zoom. Keyed by page and then by tile, which is anchored to a grid in
    // page space. `_tileWanted` holds the tiles the current viewport needs, so
    // a raster that arrives late is dropped instead of being installed.
    NSMutableDictionary<NSNumber *,
                        NSMutableDictionary<NSString *, CALayer *> *> *_tiles;
    NSMutableDictionary<NSNumber *, NSMutableSet<NSString *> *> *_tileWanted;
    std::shared_ptr<std::atomic_bool> _cancel;
    std::uint64_t _generation, _request;
    preview::Point _offset;
    NSUInteger _renderedCrops;
    BOOL _failed;
    dispatch_source_t _memoryPressure;
}
- (instancetype)initWithFrame:(NSRect)frame revision:(PdfRevision)revision {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        _source =
            [[PageRasterSource alloc] initWithRevision:std::move(revision)];
        _queue =
            dispatch_queue_create("pdf.sibling.preview", DISPATCH_QUEUE_SERIAL);
        _cache = [NSMutableDictionary new];
        _costs = [NSMutableDictionary new];
        _lru = [NSMutableArray new];
        _pages = [NSMutableDictionary new];
        _tiles = [NSMutableDictionary new];
        _tileWanted = [NSMutableDictionary new];
        _memoryPressure = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
            DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
            dispatch_get_main_queue());
        __weak PreviewHost *weakSelf = self;
        dispatch_source_set_event_handler(_memoryPressure,
                                          ^{ [weakSelf purgeRasterCache]; });
        dispatch_resume(_memoryPressure);
    }

    return self;
}
- (BOOL)isFlipped {
    return YES;
}
- (BOOL)isOpaque {
    return YES;
}
- (void)dealloc {
    if (_cancel) _cancel->store(true);
    if (_memoryPressure) dispatch_source_cancel(_memoryPressure);
}
- (void)reportPagesReady {
    if (!_pages.count) return;
    for (CALayer *page in _pages.allValues)
        if (!page.contents) return;
    if (self.pagesReady) self.pagesReady();
}
- (NSUInteger)displayedPageCount {
    return _pages.count;
}
- (NSRect)frameForPageAtIndex:(NSUInteger)index {
    return _pages[@(index)] ? _pages[@(index)].frame : NSZeroRect;
}
- (NSUInteger)cachedRasterBytes {
    return _bytes;
}
- (NSUInteger)renderedCrops {
    return _renderedCrops;
}
- (void)setPageLayouts:(std::vector<preview::PageLayout>)pages {
    NSAssert(NSThread.isMainThread, @"Main thread required");

    if (_cancel) _cancel->store(true);
    ++_request;
    _signature = nil;
    _layouts = std::move(pages);

    for (CALayer *page in _pages.allValues)
        [page removeFromSuperlayer];
    [_pages removeAllObjects];

    for (NSNumber *index in _tiles.allKeys)
        [self dropTilesForPage:index];
    [_tiles removeAllObjects];
    [_tileWanted removeAllObjects];
}
- (void)purgeRasterCache {
    [_cache removeAllObjects];
    [_costs removeAllObjects];
    [_lru removeAllObjects];
    _bytes = 0;
    _signature = nil;
}
- (void)setHandoffFailed:(BOOL)failed {
    _failed = failed;

    for (CALayer *page in _pages.allValues) {
        page.sublayers = nil;

        if (failed && !page.contents) {
            CATextLayer *message = [CATextLayer layer];
            message.string = @"Page unavailable";
            message.fontSize = 16;
            message.alignmentMode = kCAAlignmentCenter;
            message.frame = CGRectMake(0, 20, page.bounds.size.width, 30);
            message.foregroundColor = NSColor.systemRedColor.CGColor;
            [page addSublayer:message];
        }
    }
}
// Raster cache with a byte budget shared by page rasters and sharp crops.
- (void)rememberRaster:(NativePageImage *)raster forKey:(NSString *)key {
    CFTypeRef pixels = (__bridge CFTypeRef)raster.pixels;
    const size_t cost = CFGetTypeID(pixels) == IOSurfaceGetTypeID()
                            ? IOSurfaceGetAllocSize((IOSurfaceRef)pixels)
                            : CGImageGetBytesPerRow((CGImageRef)pixels) *
                                  CGImageGetHeight((CGImageRef)pixels);
    constexpr size_t budget = 128 * 1024 * 1024;

    while (_bytes + cost > budget && _lru.count) {
        NSString *oldest = _lru.firstObject;
        _bytes -= _costs[oldest].unsignedLongLongValue;
        [_cache removeObjectForKey:oldest];
        [_costs removeObjectForKey:oldest];
        [_lru removeObjectAtIndex:0];
    }

    if (cost > budget) return;
    _cache[key] = raster;
    _costs[key] = @(cost);
    [_lru addObject:key];
    _bytes += cost;
}
- (NSMutableDictionary<NSString *, CALayer *> *)tilesForPage:(NSNumber *)index {
    NSMutableDictionary<NSString *, CALayer *> *tiles = _tiles[index];

    if (!tiles) {
        tiles = [NSMutableDictionary new];
        _tiles[index] = tiles;
    }

    return tiles;
}
- (void)dropTilesForPage:(NSNumber *)index {
    for (CALayer *tile in _tiles[index].allValues)
        [tile removeFromSuperlayer];
    [_tiles removeObjectForKey:index];
    [_tileWanted removeObjectForKey:index];
}
// Places a tile on the page as the reader sees it now. Tiles are anchored to
// the page, so every scroll has to move them exactly like the page rasters; a
// tile left at the offset it was requested at lags behind the page and spills
// into the gap between pages.
- (BOOL)placeTile:(CALayer *)layer
          covered:(CGRect)covered
             page:(NSNumber *)index {
    const auto layout = std::find_if(
        _layouts.begin(), _layouts.end(), [&](const preview::PageLayout &p) {
            return p.index == index.unsignedIntegerValue;
        });

    if (layout == _layouts.end()) return NO;
    const double backing = layout->backingScale;
    const CGRect pageRect = CGRectMake(
        layout->crop.origin.x - _offset.x, layout->crop.origin.y - _offset.y,
        layout->crop.size.width, layout->crop.size.height);
    const auto origin = preview::aligned(
        {pageRect.origin.x + covered.origin.x * pageRect.size.width,
         pageRect.origin.y + covered.origin.y * pageRect.size.height},
        backing);
    const auto size =
        preview::aligned({covered.size.width * pageRect.size.width,
                          covered.size.height * pageRect.size.height},
                         backing);
    layer.frame = CGRectMake(origin.x, origin.y, size.x, size.y);
    layer.contentsScale = backing;

    return YES;
}
- (void)installTile:(NativePageImage *)raster
                key:(NSString *)key
              index:(NSNumber *)index {
    if (!_pages[index]) return;
    CALayer *layer = [self tilesForPage:index][key];

    if (!layer) {
        layer = [CALayer layer];
        [self tilesForPage:index][key] = layer;
        // Tiles refine the page rasters, which stay directly below them.
        layer.zPosition = 1;
        layer.name = key;
        [self.layer addSublayer:layer];
    }

    if (![self placeTile:layer covered:raster.covered page:index]) return;
    installPreviewRaster(layer, raster);
}
// Requests (or reuses) one device-resolution tile of a page. The page raster
// behind the tiles keeps the reader oriented while a tile is missing.
- (void)requestTile:(NSString *)key
              index:(NSNumber *)index
            covered:(CGRect)covered
              scale:(double)scale
         colorSpace:(NSColorSpace *)space
           inverted:(BOOL)inverted {
    if (_tiles[index][key]) return;
    NativePageImage *cached = [_cache objectForKey:key];

    if (cached) {
        [self installTile:cached key:key index:index];

        return;
    }
    const auto generation = _generation;
    PageRasterSource *source = _source;
    __weak PreviewHost *weakSelf = self;
    ++_renderedCrops;
    dispatch_async(_queue, ^{
      @autoreleasepool {
          NativePageImage *raster =
              [source previewSliceAtIndex:index.unsignedIntegerValue
                                    scale:scale
                           normalizedRect:covered
                               colorSpace:space
                                 inverted:inverted];

          if (!raster) return;
          dispatch_async(dispatch_get_main_queue(), ^{
            PreviewHost *host = weakSelf;

            if (!host || host->_generation != generation ||
                ![host->_tileWanted[index] containsObject:key])
                return;
            [host rememberRaster:raster forKey:key];
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            [host installTile:raster key:key index:index];
            [CATransaction commit];
          });
      }
    });
}
// Keeps device-resolution tiles over the part of an over-budget page the reader
// can see, plus one tile of slack. Tiles are anchored to a grid in page space,
// so scrolling renders only the newly exposed strips and the sharp area always
// covers the viewport instead of trailing behind it.
- (void)updateTilesForIndex:(NSNumber *)index
                     layout:(const preview::PageLayout &)layout
                     offset:(preview::Point)offset
               viewportRect:(CGRect)viewport
                      scale:(double)scale
                 colorSpace:(NSColorSpace *)space
                   inverted:(BOOL)inverted {
    const CGRect pageRect = CGRectMake(
        layout.crop.origin.x - offset.x, layout.crop.origin.y - offset.y,
        layout.crop.size.width, layout.crop.size.height);

    if (!rasterOverBudget(pageRect.size.width * layout.backingScale,
                          pageRect.size.height * layout.backingScale)) {
        [self dropTilesForPage:index];

        return;
    }
    const double backing = layout.backingScale;
    const double pageWidth = layout.crop.size.width * backing / scale;
    const double pageHeight = layout.crop.size.height * backing / scale;

    if (!(pageWidth > 0) || !(pageHeight > 0)) return;
    CGRect seen = CGRectIntersection(pageRect, viewport);
    // A narrow pane still needs sharp text. Only skip pages that are entirely
    // outside the viewport; a visible area smaller than one tile is valid.
    if (CGRectIsEmpty(seen)) {
        [self dropTilesForPage:index];

        return;
    }
    // One tile of slack on the leading edge: the reader scrolls into sharp
    // pixels instead of blur followed by a late repair.
    const double tilePoints = tilePixels / scale;
    const double nx = tilePoints / pageWidth;
    const double ny = tilePoints / pageHeight;
    seen = CGRectIntersection(CGRectInset(seen, -nx * pageRect.size.width,
                                          -ny * pageRect.size.height),
                              pageRect);
    const int across = std::max(1, int(std::ceil(1 / nx - 1e-9)));
    const int down = std::max(1, int(std::ceil(1 / ny - 1e-9)));
    const auto tileX = [&](double x) {
        return std::clamp(
            int(std::floor((x - pageRect.origin.x) / pageRect.size.width / nx)),
            0, across - 1);
    };
    const auto tileY = [&](double y) {
        return std::clamp(int(std::floor((y - pageRect.origin.y) /
                                         pageRect.size.height / ny)),
                          0, down - 1);
    };
    const int x0 = tileX(NSMinX(seen)), x1 = tileX(NSMaxX(seen) - 0.5);
    const int y0 = tileY(NSMinY(seen)), y1 = tileY(NSMaxY(seen) - 0.5);
    const double centreX = NSMidX(viewport), centreY = NSMidY(viewport);
    std::vector<std::pair<double, std::pair<int, int>>> order;

    for (int y = y0; y <= y1; ++y)
        for (int x = x0; x <= x1; ++x) {
            const double cx =
                pageRect.origin.x + (x + .5) * nx * pageRect.size.width;
            const double cy =
                pageRect.origin.y + (y + .5) * ny * pageRect.size.height;
            order.push_back({std::hypot(cx - centreX, cy - centreY), {x, y}});
        }
    std::sort(order.begin(), order.end());
    NSMutableSet<NSString *> *wanted = [NSMutableSet new];
    _tileWanted[index] = wanted;

    if (int(order.size()) > tileBudgetPerPage) order.resize(tileBudgetPerPage);
    for (const auto &[distance, at] : order) {
        const auto [x, y] = at;
        const double left = x * nx, top = y * ny;
        const CGRect covered = CGRectMake(left, top, std::min(nx, 1 - left),
                                          std::min(ny, 1 - top));
        NSString *key =
            [NSString stringWithFormat:@"T:%@:%a:%@:%d:%d:%d", index, scale,
                                       space.ICCProfileData, inverted, x, y];
        [wanted addObject:key];
        CALayer *existing = [self tilesForPage:index][key];

        if (existing) {
            [self placeTile:existing covered:covered page:index];
            continue;
        }
        [self requestTile:key
                    index:index
                  covered:covered
                    scale:scale
               colorSpace:space
                 inverted:inverted];
    }

    for (NSString *key in [self tilesForPage:index].allKeys)
        if (![wanted containsObject:key]) {
            [[self tilesForPage:index][key] removeFromSuperlayer];
            [[self tilesForPage:index] removeObjectForKey:key];
        }
}
- (void)updateOffset:(preview::Point)offset
            viewport:(preview::Size)viewport
               scale:(double)scale
          colorSpace:(NSColorSpace *)space
            inverted:(BOOL)inverted
          generation:(std::uint64_t)generation
         towardFirst:(BOOL)towardFirst {
    NSAssert(NSThread.isMainThread, @"Main thread required");

    if (!std::isfinite(scale) || scale <= 0 || !space) return;
    auto first =
        std::lower_bound(_layouts.begin(), _layouts.end(), offset.y,
                         [](const preview::PageLayout &p, double y) {
                             return p.crop.origin.y + p.crop.size.height <= y;
                         });
    auto end = first;

    while (end != _layouts.end() &&
           end->crop.origin.y < offset.y + viewport.height)
        ++end;
    NSMutableSet<NSNumber *> *visible = [NSMutableSet new];
    NSMutableArray<NSNumber *> *requests = [NSMutableArray new];
    NSMutableDictionary<NSNumber *, NSString *> *keys =
        [NSMutableDictionary new];
    // A crop of the reading area is what keeps zoomed text sharp: the page
    // raster behind it is bounded by the shared budget and gets stretched.
    const CGRect viewportRect =
        CGRectMake(0, 0, viewport.width, viewport.height);
    _generation = generation;
    _offset = offset;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
      self.layer.backgroundColor = NSColor.windowBackgroundColor.CGColor;
    }];

    for (auto it = first; it != end; ++it) {
        NSNumber *index = @(it->index);
        [visible addObject:index];
        CALayer *page = _pages[index];

        if (!page) {
            page = [CALayer layer];
            _pages[index] = page;
            [self.layer addSublayer:page];
        }
        const CGRect pageRect = CGRectMake(
            it->crop.origin.x - offset.x, it->crop.origin.y - offset.y,
            it->crop.size.width, it->crop.size.height);
        const auto a = preview::aligned({pageRect.origin.x, pageRect.origin.y},
                                        it->backingScale);
        const auto size = preview::aligned(
            {pageRect.size.width, pageRect.size.height}, it->backingScale);
        page.frame = CGRectMake(a.x, a.y, size.x, size.y);
        page.contentsScale = it->backingScale;
        page.backgroundColor =
            (inverted ? NSColor.blackColor : NSColor.whiteColor).CGColor;
        [requests addObject:index];
        [self updateTilesForIndex:index
                           layout:*it
                           offset:offset
                     viewportRect:viewportRect
                            scale:scale
                       colorSpace:space
                         inverted:inverted];
    }

    for (NSNumber *index in _pages.allKeys)
        if (![visible containsObject:index]) {
            [_pages[index] removeFromSuperlayer];
            [_pages removeObjectForKey:index];
        }

    for (NSNumber *index in _tiles.allKeys)
        if (![visible containsObject:index]) [self dropTilesForPage:index];
    // Visible pages first, followed by two neighbors in the travel direction.
    for (int distance = 1; distance <= 2; ++distance) {
        for (bool before : {bool(towardFirst), !bool(towardFirst)}) {
            auto available =
                before ? first - _layouts.begin() : _layouts.end() - end;

            if (distance <= available) {
                auto it = before ? first - distance : end + distance - 1;
                [requests addObject:@(it->index)];
            }
        }
    }
    NSMutableArray<NSNumber *> *missing = [NSMutableArray new];

    for (NSNumber *index in requests) {
        NSString *key =
            [NSString stringWithFormat:@"%@:%a:%@:%d", index, scale,
                                       space.ICCProfileData, inverted];
        keys[index] = key;
        NativePageImage *raster = [_cache objectForKey:key];
        CALayer *page = _pages[index];

        if (![page.name isEqual:key]) page.contents = nil;
        page.name = key;

        if (raster) installPreviewRaster(page, raster);
        if (!raster && !page.contents) [missing addObject:index];
    }
    [self setHandoffFailed:_failed];
    [CATransaction commit];
    NSString *signature =
        [NSString stringWithFormat:@"%@:%a:%@:%d:%llu", requests, scale,
                                   space.ICCProfileData, inverted,
                                   (unsigned long long)generation];
    [self reportPagesReady];

    if ([_signature isEqual:signature]) return;
    _signature = signature;

    if (_cancel) _cancel->store(true);
    auto cancel = std::make_shared<std::atomic_bool>(false);
    _cancel = cancel;
    _generation = generation;
    const auto request = ++_request;
    PageRasterSource *source = _source;
    __weak PreviewHost *weakSelf = self;
    dispatch_async(_queue, ^{
      for (NSNumber *index in missing) {
          if (cancel->load()) break;
          @autoreleasepool {
              NativePageImage *raster =
                  [source previewRasterAtIndex:index.unsignedIntegerValue
                                         scale:scale
                                    colorSpace:space
                                      inverted:inverted];

              if (!raster && !cancel->load())
                  raster =
                      [source previewRasterAtIndex:index.unsignedIntegerValue
                                             scale:scale
                                        colorSpace:space
                                          inverted:inverted];

              if (cancel->load()) continue;
              if (!raster) {
                  dispatch_async(dispatch_get_main_queue(), ^{
                    PreviewHost *host = weakSelf;

                    if (host && !cancel->load() &&
                        host->_generation == generation &&
                        host->_request == request && host->_pages[index] &&
                        host.rasterFailed)
                        host.rasterFailed(generation);
                  });
                  continue;
              }
              dispatch_async(dispatch_get_main_queue(), ^{
                PreviewHost *host = weakSelf;

                if (!host || cancel->load() ||
                    host->_generation != generation ||
                    host->_request != request)
                    return;
                [host rememberRaster:raster forKey:keys[index]];
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                installPreviewRaster(host->_pages[index], raster);
                host->_pages[index].sublayers = nil;
                [host reportPagesReady];
                [CATransaction commit];
              });
          }
      }
    });
}
- (NSView *)hitTest:(NSPoint)point {
    (void)point;
    // The preview is purely visual. Clicks must fall through to the frozen
    // PDFView, which owns Browse panning and the demand-sync router.
    return nil;
}
@end

// The only native scroll surface. Page hits pass through while its scrollers
// remain interactive; the input router forwards wheel/key events here.
@interface ScrollDocument : NSView
@end
@implementation ScrollDocument
- (BOOL)isFlipped {
    return YES;
}
@end
@interface OverlayScrollView : NSScrollView
@property(nonatomic) BOOL suppressMomentum;
@property(nonatomic, copy) void (^inputBegan)(void);
@property(nonatomic, copy) BOOL (^acceptWheel)(void);
- (void)stopMomentum;
@end
@implementation OverlayScrollView
- (void)setScrollerStyle:(NSScrollerStyle)style {
    (void)style;
    // AppKit reapplies the user's preferred (possibly legacy) style on attach.
    // Keep the overlay geometry identical to the frozen native viewport.
    [super setScrollerStyle:NSScrollerStyleOverlay];
}
- (NSView *)hitTest:(NSPoint)point {
    NSView *hit = [super hitTest:point];

    if ([hit isKindOfClass:NSScroller.class] ||
        [hit isDescendantOf:self.verticalScroller] ||
        [hit isDescendantOf:self.horizontalScroller])
        return hit;

    return nil;
}
- (void)scrollWheel:(NSEvent *)event {
    if (event.momentumPhase != NSEventPhaseNone && self.suppressMomentum)
        return;

    if (self.acceptWheel && !self.acceptWheel()) return;
    if (event.momentumPhase == NSEventPhaseNone) self.suppressMomentum = NO;
    if (self.inputBegan) self.inputBegan();
    [super scrollWheel:event];
}
- (void)stopMomentum {
    self.suppressMomentum = YES;
    [self.contentView.layer removeAllAnimations];
}
@end

@interface PdfPaneHost : NSView
@property(nonatomic, copy) void (^fileDrop)(const QStringList &);
@end

namespace {
QStringList droppedFilePaths(id<NSDraggingInfo> sender) {
    QStringList paths;

    if (!(sender.draggingSourceOperationMask & NSDragOperationCopy))
        return paths;

    auto *pasteboard = sender.draggingPasteboard;
    NSArray<NSURL *> *urls = [pasteboard
        readObjectsForClasses:@[ [NSURL class] ]
                      options:@{
                          NSPasteboardURLReadingFileURLsOnlyKey : @YES
                      }];

    for (NSURL *url in urls) {
        const auto path = QString::fromNSString(url.path);

        if (QFileInfo(path).isFile()) paths.append(path);
    }

    return paths;
}
} // namespace

@implementation PdfPaneHost
- (BOOL)isFlipped {
    // The frozen PDFView must stay attached to the top of the pane. In
    // bottom-origin coordinates a shorter pane pushes its upper edge toward
    // the window chrome before AppKit presents the resized preview.
    return YES;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    return self.fileDrop && !droppedFilePaths(sender).isEmpty()
               ? NSDragOperationCopy
               : NSDragOperationNone;
}
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    return [self draggingEntered:sender];
}
- (BOOL)wantsPeriodicDraggingUpdates {
    return NO;
}
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender {
    return [self draggingEntered:sender] == NSDragOperationCopy;
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    const auto paths = droppedFilePaths(sender);

    if (!self.fileDrop || paths.isEmpty()) return NO;
    self.fileDrop(paths);

    return YES;
}
@end

// Relaying out every page in a large continuous document on each mouse event
// blocks AppKit's resize loop. Keep the native layout frozen during the drag.
// Compose the visible pages at the new size, then hand back to PDFKit once.
@interface ResizePreview : NSView
@property(nonatomic, copy) std::optional<Anchor> (^anchorSource)(void);
- (instancetype)initWithPDFView:(ReadOnlyPDFView *)view
                          state:(const ViewState &)state;
- (void)resizeTo:(NSSize)size;
- (void)zoomTo:(double)scale around:(NSPoint)point;
@end

@implementation ResizePreview {
    __weak ReadOnlyPDFView *_pdf;
    NSRect _viewport;
    NSRect _document;
    NSCache<NSNumber *, CALayer *> *_pages;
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
    // Interactive zoom only needs a preview; PDFKit draws the sharp result.
    _rasterScale = std::min(1.0, scale * view.window.backingScaleFactor);
    [self showPagesAtRatio:ratio offset:offset xOrigin:xOrigin height:height];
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
        CALayer *layer = [self layerForPage:page index:i];

        if (!layer) continue;
        const double x = xOrigin + NSMinX(rect) * ratio;
        layer.frame = CGRectMake(x, NSHeight(self.bounds) - _insets.top - y - h,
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
    ResizePreview *_resizePreview;
    NSView *_resizeHandoffPreview;
    BOOL _liveResize;
    BOOL _paneResize;
    PointerTool _pointerTool;
    NSEvent *_panPress;
    NSPoint _panOrigin;
    BOOL _panned;
    PDFAreaOfInterest _hoverArea;
    // The preview surface draws the document at one offset while the frozen
    // PDFView still holds another. Hit tests must ask about the offset that is
    // on screen, so both are kept here.
    preview::Point _previewOffset;
    BOOL _havePreviewOffset;
    // Last place the pointer was seen. The hover hit test uses it instead of
    // the live cursor position so the answer always matches a delivered event.
    NSPoint _hoverPoint;
    BOOL _haveHoverPoint;
    NSTrackingArea *_hoverTracking;
}
- (void)drawPage:(PDFPage *)page toContext:(CGContextRef)context {
    CGContextSaveGState(context);
    alignPageRasterTransform(context);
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
    CGContextRestoreGState(context);
    [self reportTileDraw:page];
}
- (void)drawPage:(PDFPage *)page toBitmapContext:(CGContextRef)context {
    CGContextSaveGState(context);
    alignPageRasterTransform(context);
    [super drawPage:page toContext:context];

    if (self.invertPageColors) invertBitmap(context);
    CGContextRestoreGState(context);
}
- (void)reportTileDraw:(PDFPage *)page {
    // PDFKit renders tiles on its own threads. The hook is nil unless a
    // readiness experiment attached one.
    auto report = self.pageTileDrawn;

    if (report) report(page);
}
- (id)accessibilityHitTest:(NSPoint)point {
    if (self.interactionReady && !self.interactionReady())
        return self.superview;

    return [super accessibilityHitTest:point];
}
- (NSArray *)accessibilityChildren {
    if (self.interactionReady && !self.interactionReady()) return @[];
    return [super accessibilityChildren];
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
    const bool resizing = _liveResize || _paneResize;
    std::optional<ViewState> state;

    if (resizing && !_resizePreview && self.resizePreviewState)
        state = self.resizePreviewState();
    // AppKit's autoresizing mask adds each host-size delta to our frame.
    // During the drag that frame is frozen, so use the actual host bounds.
    if (resizing && (_resizePreview || state))
        size = self.superview.bounds.size;

    if (!_resizePreview && NSEqualSizes(size, self.frame.size)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    if (state) {
        _resizePreview = [[ResizePreview alloc] initWithPDFView:self
                                                          state:*state];

        if (_resizePreview) {
            _resizePreview.anchorSource = self.currentAnchor;
            [self completeResizeHandoff];
            [self.superview addSubview:_resizePreview
                            positioned:NSWindowAbove
                            relativeTo:nil];
        }
    }

    if (resizing && _resizePreview) {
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

    if (!_paneResize) [self finishResizePreview];
    [CATransaction commit];
    // PDFKit's resize handoff can leave cursor rectangles disabled after a
    // native Fill/Zoom action. Restore tracking after the final geometry so
    // AppKit does not replace a briefly displayed hand with the arrow.
    [self.window enableCursorRects];
    [self refreshHoverArea];
}
- (void)setPaneResizeActive:(BOOL)active {
    _paneResize = active;

    if (!active && !_liveResize) [self finishResizePreview];
}
- (void)finishResizePreview {
    if (!_resizePreview) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [_resizePreview resizeTo:_resizePreview.frame.size];
    const NSSize size = _resizePreview.frame.size;
    // Geometry is ready before PDFKit tiles or sibling rasters are drawable.
    // Keep the composed pages above both until the native readiness barrier.
    [self completeResizeHandoff];
    // Synchronize the old geometry before arming the new handoff: its
    // readiness callbacks must not dismiss the cover for the new layout.
    if (self.geometryWillChange) self.geometryWillChange();
    _resizeHandoffPreview = _resizePreview;
    _resizePreview = nil;
    // Even a drag back to the frozen frame's original size needs a fresh
    // layout/readiness cycle to apply the reading position and release cover.
    [super setFrameSize:size];
    if (self.frameSizeChanged) self.frameSizeChanged();
    [CATransaction commit];
}
- (void)holdPreviewForHandoff:(NSView *)preview {
    [self completeResizeHandoff];
    _resizeHandoffPreview = preview;
}
- (void)completeResizeHandoff {
    [_resizeHandoffPreview removeFromSuperview];
    _resizeHandoffPreview = nil;
}
- (void)layout {
    [super layout];
    NSScrollView *scroll = self.documentView.enclosingScrollView;
    scroll.scrollerStyle = NSScrollerStyleOverlay;
    scroll.verticalScroller.alphaValue = 0;
    scroll.horizontalScroller.alphaValue = 0;
    scroll.verticalScroller.enabled = NO;
    scroll.horizontalScroller.enabled = NO;
}
- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];

    if (self.geometryChanged) self.geometryChanged();
}
- (BOOL)usesBrowseTool {
    return _pointerTool == PointerTool::Browse;
}
- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    self.window.acceptsMouseMovedEvents = YES;
    [self.window invalidateCursorRectsForView:self];
}
- (void)setPointerTool:(PointerTool)tool {
    if (_pointerTool == tool) return;
    _pointerTool = tool;
    [self cancelPan];
    [self.window invalidateCursorRectsForView:self];
    NSClipView *clip = clipView(self);
    NSWindow *window = self.window;
    const NSPoint mouse = window.mouseLocationOutsideOfEventStream;

    if (window.isKeyWindow && clip &&
        NSPointInRect([clip convertPoint:mouse fromView:nil],
                      clip.visibleRect)) {
        const NSPoint point = [self convertPoint:mouse fromView:nil];
        [self setCursorForAreaOfInterest:[self areaOfInterestForPoint:point]];
    }
}
- (void)cancelPan {
    _panPress = nil;
    [self refreshHoverArea];
}
// Browse shows an open hand and only closes it while the page is actually
// being panned. Cursor rects own the state, so leaving the pane (or the window)
// restores the arrow instead of leaving a grabbing hand behind.
- (NSCursor *)browseCursor {
    if (_panPress) return NSCursor.closedHandCursor;
    // A Browse click follows links, so hovering one promises that.
    if (_hoverArea & kPDFLinkArea) return NSCursor.pointingHandCursor;
    return NSCursor.openHandCursor;
}
- (void)updateBrowseCursor {
    if (_pointerTool != PointerTool::Browse) return;
    [self.window invalidateCursorRectsForView:self];
    // Deferred viewport updates can arrive after the pointer left this pane.
    // Never overwrite the cursor belonging to another view or window.
    NSWindow *window = self.window;

    if (!window.isKeyWindow ||
        !NSPointInRect([self
                           convertPoint:window.mouseLocationOutsideOfEventStream
                               fromView:nil],
                       self.visibleRect))
        return;
    [self.browseCursor set];
}
- (void)resetCursorRects {
    [super resetCursorRects];

    if (_pointerTool == PointerTool::Browse)
        [self addCursorRect:self.visibleRect cursor:self.browseCursor];
}
- (void)setCursorForAreaOfInterest:(PDFAreaOfInterest)area {
    if (_pointerTool == PointerTool::Browse)
        [self refreshHoverArea];
    else
        [super setCursorForAreaOfInterest:area];
}
- (void)setPreviewOffset:(preview::Point)preview {
    _previewOffset = preview;
    _havePreviewOffset = YES;
}

// PDFKit re-tests its area of interest only when that area changes, which is
// no help when the page moves under a stationary pointer. Browse keeps its own
// record of the pointer and re-tests whenever the viewport changes.
- (void)updateTrackingAreas {
    [super updateTrackingAreas];

    if (_hoverTracking) [self removeTrackingArea:_hoverTracking];
    _hoverTracking = [[NSTrackingArea alloc]
        initWithRect:NSZeroRect
             options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited |
                     NSTrackingCursorUpdate | NSTrackingActiveInKeyWindow |
                     NSTrackingInVisibleRect
               owner:self
            userInfo:nil];
    [self addTrackingArea:_hoverTracking];
}
- (void)cursorUpdate:(NSEvent *)event {
    if (_pointerTool != PointerTool::Browse) {
        [super cursorUpdate:event];

        return;
    }
    // Cursor updates can run inside AppKit's structural update cycle. Set the
    // cursor directly here without invalidating cursor rects again.
    NSPoint point =
        [self convertPoint:self.window.mouseLocationOutsideOfEventStream
                  fromView:nil];

    if (!self.window.isKeyWindow || !NSPointInRect(point, self.visibleRect))
        return;
    _hoverArea = [self displayedAreaOfInterestAtPoint:point];
    [self.browseCursor set];
}
- (void)mouseEntered:(NSEvent *)event {
    [super mouseEntered:event];
    [self rememberHoverPoint:event];
    [self refreshHoverArea];
}
- (void)mouseExited:(NSEvent *)event {
    [super mouseExited:event];
    _haveHoverPoint = NO;
    _hoverArea = kPDFNoArea;
    [self.window invalidateCursorRectsForView:self];
}
- (void)rememberHoverPoint:(NSEvent *)event {
    _hoverPoint = [self convertPoint:event.locationInWindow fromView:nil];
    _haveHoverPoint = YES;
}
- (void)mouseMoved:(NSEvent *)event {
    [self rememberHoverPoint:event];
    [super mouseMoved:event];

    if (_pointerTool == PointerTool::Browse) [self refreshHoverArea];
}
// PDFKit hit-tests the frozen viewport, which may be showing a different part
// of the document than the preview surface on top of it. Shift the point by the
// difference between the two offsets so the answer describes what is visible.
- (PDFAreaOfInterest)displayedAreaOfInterestAtPoint:(NSPoint)point {
    NSPoint query = point;
    auto provider = self.nativeOffsetProvider;

    if (_havePreviewOffset && provider) {
        const preview::Point native = provider();
        query.x += _previewOffset.x - native.x;
        // Scroll offsets grow downward; PDFView normally grows upward.
        // Applying the same sign would move the hit region against the page.
        query.y += (self.isFlipped ? 1 : -1) * (_previewOffset.y - native.y);
    }

    return [self areaOfInterestForPoint:query];
}
// Preview handoffs move the page under a stationary pointer, and PDFKit only
// re-tests the area of interest when the mouse moves. Ask again once the native
// viewport has caught up so the cursor never describes where the page was.
- (void)refreshHoverArea {
    if (_pointerTool != PointerTool::Browse) return;
    NSPoint point = _hoverPoint;

    if (!_haveHoverPoint) {
        NSWindow *window = self.window;

        if (!window.isKeyWindow) return;
        point = [self convertPoint:window.mouseLocationOutsideOfEventStream
                          fromView:nil];
    }

    if (!NSPointInRect(point, self.visibleRect)) return;
    _hoverArea = [self displayedAreaOfInterestAtPoint:point];
    [self updateBrowseCursor];
}
- (BOOL)followLink:(NSEvent *)event {
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    PDFPage *page = [self pageForPoint:point nearest:NO];

    if (!page) return NO;
    PDFAnnotation *annotation =
        [page annotationAtPoint:[self convertPoint:point toPage:page]];

    if ([annotation.type isEqualToString:@"Link"]) {
        PDFDestination *destination = annotation.destination;

        if ([annotation.action isKindOfClass:[PDFActionGoTo class]])
            destination = ((PDFActionGoTo *)annotation.action).destination;

        if (destination && self.linkIntent)
            self.linkIntent(destination, event.modifierFlags);
        else if ([annotation.action isKindOfClass:[PDFActionURL class]])
            [self performAction:annotation.action];

        return YES;
    }

    return NO;
}
- (void)mouseDown:(NSEvent *)event {
    if (self.focusIntent) self.focusIntent();
    self.consumedLink = NO;

    if (_pointerTool == PointerTool::Browse) {
        _panPress = event;
        _panOrigin = self.scrollSurface.contentView.bounds.origin;
        _panned = NO;
        [self clearSelection];
        [self updateBrowseCursor];

        return;
    }
    // Consume links before PDFKit can navigate the source view on Cmd-click.
    self.consumedLink = [self followLink:event];

    if (!self.consumedLink) [super mouseDown:event];
}
- (void)panToEvent:(NSEvent *)event {
    NSClipView *clip = self.scrollSurface.contentView;

    if (!_panPress || !clip) return;
    const NSPoint start = _panPress.locationInWindow;
    const NSPoint end = event.locationInWindow;

    if (!_panned && std::abs(end.x - start.x) + std::abs(end.y - start.y) <
                        QApplication::startDragDistance())
        return;
    _panned = YES;

    if (self.scrollIntent) self.scrollIntent();
    const NSPoint clipStart = [clip convertPoint:start fromView:nil];
    const NSPoint clipEnd = [clip convertPoint:end fromView:nil];
    NSRect bounds = clip.bounds;
    bounds.origin = NSMakePoint(_panOrigin.x + clipStart.x - clipEnd.x,
                                _panOrigin.y + clipStart.y - clipEnd.y);
    [clip scrollToPoint:[clip constrainBoundsRect:bounds].origin];
    [self.scrollSurface reflectScrolledClipView:clip];
}
- (void)mouseDragged:(NSEvent *)event {
    if (_pointerTool == PointerTool::Browse) {
        [self rememberHoverPoint:event];
        [self panToEvent:event];
    } else if (!self.consumedLink)
        [super mouseDragged:event];
}
- (void)mouseUp:(NSEvent *)event {
    if (_pointerTool == PointerTool::Browse) {
        [self rememberHoverPoint:event];
        [self panToEvent:event];
        NSEvent *press = _panPress;
        [self cancelPan];

        if (press && !_panned) {
            // While previews cover a frozen PDFView, a plain click is replayed
            // after a demand sync so links still resolve at the visible offset.
            if (self.interactionSettled && !self.interactionSettled() &&
                self.deferredClickIntent)
                self.deferredClickIntent(press, event);
            else
                [self followLink:press];
        }

        return;
    }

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
@property(atomic) BOOL inverted;
@end

@interface ReadOnlyPDFPage : PDFPage
@end
@implementation ReadOnlyPDFDocument
- (Class)pageClass {
    return [ReadOnlyPDFPage class];
}
@end

@implementation ReadOnlyPDFPage
- (NSImage *)thumbnailOfSize:(NSSize)size forBox:(PDFDisplayBox)box {
    NSImage *image = [super thumbnailOfSize:size forBox:box];

    if (!((ReadOnlyPDFDocument *)self.document).inverted) return image;
    CGImageRef original = [image CGImageForProposedRect:nullptr
                                                context:nil
                                                  hints:nil];

    if (!original) return image;
    const size_t width = CGImageGetWidth(original),
                 height = CGImageGetHeight(original);
    CGContextRef context =
        CGBitmapContextCreate(nullptr, width, height, 8, 0,
                              CGImageGetColorSpace(original), pageBitmapFormat);

    if (!context) return image;
    CGContextSetRGBFillColor(context, 1, 1, 1, 1);
    CGContextFillRect(context, CGRectMake(0, 0, width, height));
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), original);
    invertBitmap(context);
    CGImageRef inverted = CGBitmapContextCreateImage(context);
    NSImage *result = [[NSImage alloc] initWithCGImage:inverted
                                                  size:image.size];
    CGImageRelease(inverted);
    CGContextRelease(context);

    return result;
}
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
        setAttribute(Qt::WA_OpaquePaintEvent);
        setAttribute(Qt::WA_NoSystemBackground);
        // A native QWidget makes Qt copy the backing store to the PDF host
        // and its native ancestors on every resize. PDFKit paints its own view.
        host_ = [[PdfPaneHost alloc] initWithFrame:NSZeroRect];
        [host_ registerForDraggedTypes:@[ NSPasteboardTypeFileURL ]];
        host_.fileDrop =
            ^(const QStringList &paths) { emit filesDropped(paths); };
        // PDFKit's scrolling layers can extend beyond the foreign view.
        // Clip them at the pane edge so they cannot cover the Qt chrome.
        host_.wantsLayer = YES;
        host_.clipsToBounds = YES;
        host_.layer.masksToBounds = YES;
        auto *window =
            QWindow::fromWinId(reinterpret_cast<WId>((__bridge void *)host_));
        container_ = QWidget::createWindowContainer(window, this);
        // Let the main window handle file drops over the read-only PDF pane.
        container_->setAcceptDrops(false);
        auto *layout = new QVBoxLayout(this);
        layout->setContentsMargins(0, 0, 0, 0);
        layout->addWidget(container_);
        connect(qApp->styleHints(), &QStyleHints::colorSchemeChanged, this,
                [this] { updateChrome(); });
        scrollIdle_.setSingleShot(true);
        // Consecutive swipes and the handoff to momentum can have a short
        // pause. Keep prepared pages available across that pause so the next
        // swipe does not have to wait for PDFKit to catch up.
        scrollIdle_.setInterval(preview::ScrollSession::settleDelay);
        // The settle deadline is measured from the last input, but the timer is
        // armed a moment later and a coarse timer may fire up to 5% early, so a
        // single shot can arrive just short of the deadline. That used to leave
        // the session in Settling forever: no state update for the page number,
        // and no idle preview, until the reader clicked the page.
        scrollIdle_.setTimerType(Qt::PreciseTimer);
        connect(&scrollIdle_, &QTimer::timeout, this, [this] {
            session_.tick(now());

            if (session_.state() == preview::State::PreviewIdle) {
                [view_ refreshHoverArea];
                emit stateChanged();

                if (rasterFailure_) {
                    rasterFailure_ = false;
                    demandSync();
                }

                return;
            }

            if (session_.state() == preview::State::Scrolling ||
                session_.state() == preview::State::Settling)
                scrollIdle_.start(settleRetryDelay);
        });
        zoomFrame_.setTimerType(Qt::PreciseTimer);
        zoomFrame_.setInterval(16);
        connect(&zoomFrame_, &QTimer::timeout, this,
                [this] { drawZoomFrame(); });
        zoomIdle_.setSingleShot(true);
        zoomIdle_.setInterval(140);
        connect(&zoomIdle_, &QTimer::timeout, this,
                [this] { finishGestureZoom(); });
        clock_.start();
        sync_ = std::make_unique<preview::SyncController>(
            session_, [this](preview::Point point) { moveNative(point); },
            [this] { return nativeReady(); },
            [this](bool ok) { completeSync(ok); });
        syncTimer_.setInterval(8);
        connect(&syncTimer_, &QTimer::timeout, this, [this] {
            sync_->poll(now());

            if (session_.state() != preview::State::Syncing) syncTimer_.stop();
        });
        installNativeView();
        // PDFKit's inner scroll view can consume wheel events before they
        // reach PDFView. Intercept zoom gestures before AppKit dispatches them.
        zoomEventMonitor_ = [NSEvent
            addLocalMonitorForEventsMatchingMask:NSEventMaskScrollWheel |
                                                 NSEventMaskMagnify |
                                                 NSEventMaskOtherMouseDown |
                                                 NSEventMaskOtherMouseDragged |
                                                 NSEventMaskOtherMouseUp |
                                                 NSEventMaskLeftMouseDown |
                                                 NSEventMaskLeftMouseUp |
                                                 NSEventMaskRightMouseDown |
                                                 NSEventMaskRightMouseUp |
                                                 NSEventMaskKeyDown
                                         handler:^NSEvent *(NSEvent *event) {
                                           return (routeInput(event) ||
                                                   handleZoomEvent(event))
                                                      ? nil
                                                      : event;
                                         }];
    }
    ~MacPdfView() override {
        assertGuiThread();
        // Context-bound queued Qt callbacks are cancelled by QObject teardown.
        if (zoomEventMonitor_) [NSEvent removeMonitor:zoomEventMonitor_];
        host_.fileDrop = nil;
        removeNativeView();
        delete container_;
    }

  private:
    void installNativeView() {
        observers_ = [NSMutableArray new];
        view_ = [[ReadOnlyPDFView alloc] initWithFrame:host_.bounds];
        // Match the shadow-free page layers used during scrolling.
        [view_ enablePageShadows:NO];
        // PDFKit registers as a file drop target by default. Let the host
        // receive those drops so they open tabs in the reader window.
        [view_ unregisterDraggedTypes];
        view_.invertPageColors = inverted_;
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
          finishGestureZoom();
          demandSync();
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
                  scheduleUpdate(false);

                  return;
              }
              pending_ = state;
          }
          scheduleUpdate(true);
        };
        view_.resizePreviewState = ^std::optional<ViewState> {
            if (!ready_ || applying_ || pending_ || !isVisible())
                return std::nullopt;

            return captureState();
        };
        view_.currentAnchor = ^std::optional<Anchor> {
            if (!geometry_ || !ready_ || applying_ || pending_)
                return std::nullopt;

            return captureState().anchor;
        };
        view_.geometryChanged = ^{ scheduleUpdate(true); };
        view_.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [host_ addSubview:view_];
        overlay_ = [[OverlayScrollView alloc] initWithFrame:host_.bounds];
        // Resize with the controlled native layout, under the notification
        // guard.
        overlay_.autoresizingMask = NSViewNotSizable;
        overlay_.drawsBackground = NO;
        overlay_.contentView.drawsBackground = NO;
        overlay_.hasVerticalScroller = YES;
        overlay_.hasHorizontalScroller = YES;
        overlay_.autohidesScrollers = NO;
        overlay_.scrollerStyle = NSScrollerStyleOverlay;
        overlay_.documentView =
            [[ScrollDocument alloc] initWithFrame:host_.bounds];
        overlay_.inputBegan = ^{ beginInput(); };
        overlay_.acceptWheel = ^BOOL {
          // Mouse smoothers can keep sending ordinary wheel events after
          // zoom takes over. Retain ownership through the active drag or
          // the Command-wheel gesture's idle deadline.
          if (middleDragY_ ||
              (gestureZoom_ && gestureZoom_->input == ZoomInput::Wheel))
              return NO;

          if (gestureZoom_) finishGestureZoom();
          return YES;
        };
        view_.scrollSurface = overlay_;
        view_.scrollIntent = ^{ beginInput(); };
        view_.interactionReady = ^BOOL {
          if (session_.state() == preview::State::Settled) return YES;
          demandSync();

          return NO;
        };
        view_.interactionSettled =
            ^BOOL { return session_.state() == preview::State::Settled; };
        // The cursor hit test needs to know where the frozen native viewport
        // actually sits, not where it was left by the last demand sync.
        view_.nativeOffsetProvider = ^preview::Point {
            if (!geometry_) return preview::Point{0, 0};
            NSClipView *clip = clipView(view_);

            if (!clip) return preview::Point{0, 0};
            // fromNative is its own inverse, so it also maps a native scroll
            // origin back into document coordinates.
            const auto p = preview::fromNative(
                {clip.bounds.origin.x, clip.bounds.origin.y},
                NSHeight(view_.documentView.bounds), NSHeight(clip.bounds),
                view_.documentView.isFlipped);

            return preview::Point{documentPadding().x + p.x * nativeFactor(),
                                  documentPadding().y + p.y * nativeFactor()};
        };
        view_.deferredClickIntent = ^(NSEvent *press, NSEvent *release) {
          queuedPointer_ = NSEvent.mouseLocation;
          queuedClick_ = press;
          queuedRelease_ = release;
          demandSync();
        };
        [host_ addSubview:overlay_];
        id offsetObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:NSViewBoundsDidChangeNotification
                        object:overlay_.contentView
                         queue:nil
                    usingBlock:^(NSNotification *) { overlayMoved(); }];
        overlay_.contentView.postsBoundsChangedNotifications = YES;
        [observers_ addObject:offsetObserver];
        id deactivateObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:NSWindowDidResignKeyNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
                      if (note.object == view_.window) demandSync();
                    }];
        [observers_ addObject:deactivateObserver];
        view_.focusIntent = ^{
          finishGestureZoom();
          focusDocument();
        };
        observe(PDFViewPageChangedNotification, view_, false);
        observe(PDFViewScaleChangedNotification, view_, false);
        observe(PDFViewDocumentChangedNotification, view_, true);
        observe(PDFViewVisiblePagesChangedNotification, view_, false);
    }
    void removeNativeView() {
        clearGestureZoom();
        syncTimer_.stop();
        queuedClick_ = queuedRelease_ = nil;
        session_.invalidate(0, ++layoutGeneration_, session_.offset());
        view_.scrollIntent = nil;
        view_.interactionReady = nil;
        view_.interactionSettled = nil;
        view_.deferredClickIntent = nil;
        view_.nativeOffsetProvider = nil;
        overlay_.inputBegan = nil;
        overlay_.acceptWheel = nil;
        preview_.rasterFailed = nil;
        preview_.pagesReady = nil;
        [preview_ removeFromSuperview];
        preview_ = nil;
        [overlay_ removeFromSuperview];
        overlay_ = nil;
        geometry_.reset();
        view_.linkIntent = nil;
        view_.geometryChanged = nil;
        view_.geometryWillChange = nil;
        view_.frameSizeChanged = nil;
        view_.resizePreviewState = nil;
        view_.currentAnchor = nil;
        view_.focusIntent = nil;

        for (id token in observers_)
            [[NSNotificationCenter defaultCenter] removeObserver:token];
        demandSync();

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
        clearGestureZoom();
        [view_ finishResizePreview];
        demandSync();
        [view_ completeResizeHandoff];
        ready_ = false;
        middleDragY_.reset();
        appliedAnchor_.reset();
        revision_ = std::move(revision);
        queuedClick_ = queuedRelease_ = nil;
        syncTimer_.stop();
        session_.invalidate(revision_->revision(), ++layoutGeneration_, {});
        [preview_ removeFromSuperview];
        preview_ = [[PreviewHost alloc] initWithFrame:host_.bounds
                                             revision:revision_];
        preview_.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        preview_.hidden = YES;
        preview_.rasterFailed = ^(std::uint64_t generation) {
          if (generation != session_.generation()) return;
          rasterFailure_ = true;

          if (session_.state() == preview::State::PreviewIdle) {
              rasterFailure_ = false;
              demandSync();
          }
        };
        [host_ addSubview:preview_
               positioned:NSWindowBelow
               relativeTo:overlay_];
        probe_ = [PdfReadinessProbe probeWithView:view_];
        geometry_.reset();
        pending_ = ViewState{};
        view_.invertPageColors = inverted_;
        nativeInverted_ = false;
        view_.document = candidate;
        [view_ cancelPan];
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
        if (geometry_) {
            const auto offset = session_.offset();
            // Ignore the small page-break gutter when identifying the top page.
            const double inset = std::min(16.0, viewport().height / 4);
            auto anchor = geometry_->anchor({offset.x, offset.y + inset});

            if (anchor) {
                const auto &crop = geometry_->pages()[anchor->page].crop;
                anchor->normalized.y =
                    (offset.y - crop.origin.y) / crop.size.height;
                anchor->normalized.x = std::max(0.0, anchor->normalized.x);
            }

            if (anchor)
                result.anchor = {static_cast<int>(anchor->page),
                                 {anchor->normalized.x, anchor->normalized.y}};
        }

        return result;
    }
    void restoreState(const ViewState &state) override {
        clearGestureZoom();
        [view_ finishResizePreview];
        demandSync();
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
        finishGestureZoom();
        ViewState state = pending_.value_or(captureState());
        state.zoom = zoom;
        restoreState(state);
    }
    void setAppearanceMode(AppearanceMode mode) override {
        appearance_ = mode;

        if (pending_) pending_->appearance = mode;
    }
    void setInverted(bool inverted) override {
        finishGestureZoom();
        inverted_ = inverted;
        updateDocumentAppearance();
    }
    void setPointerTool(PointerTool tool) override {
        [view_ setPointerTool:tool];
    }
    void setPaneResizeActive(bool active) override {
        if (active) finishGestureZoom();
        [view_ setPaneResizeActive:active];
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
        finishGestureZoom();
        middleDragY_.reset();
        [view_ cancelPan];
        demandSync();
        PdfView::hideEvent(event);
    }

  private:
    // A settle tick that lands before the deadline retries shortly; input
    // during the retry restarts the timer at the full settle delay anyway.
    static constexpr int settleRetryDelay = 8;
    enum class ZoomInput { Wheel, Drag, Pinch };

    struct GestureZoom {
        PDFPage *__strong page;
        NSPoint pagePoint;
        NSPoint windowPoint;
        double target;
        double displayed;
        ZoomInput input;
    };

    void queueGestureZoom(double multiplier, NSPoint windowPoint,
                          ZoomInput input) {
        if (pending_ || (multiplier == 1 && input != ZoomInput::Pinch)) return;
        if (gestureZoom_ && gestureZoom_->input != input) finishGestureZoom();
        const double current =
            gestureZoom_ ? gestureZoom_->target : view_.scaleFactor;
        const double target = std::clamp(
            current * multiplier, view_.minScaleFactor, view_.maxScaleFactor);

        if (target == current && !gestureZoom_ && input != ZoomInput::Pinch)
            return;

        if (!gestureZoom_) {
            [view_ finishResizePreview];
            demandSync();
            const auto point = [view_ convertPoint:windowPoint fromView:nil];
            PDFPage *page = [view_ pageForPoint:point nearest:YES];

            if (!page) return;
            gestureZoom_ =
                GestureZoom{page,        [view_ convertPoint:point toPage:page],
                            windowPoint, target,
                            current,     input};
        }
        gestureZoom_->target = target;

        if (input == ZoomInput::Wheel) zoomIdle_.start();
        if (target != gestureZoom_->displayed && !zoomFrame_.isActive())
            zoomFrame_.start();
    }

    void drawZoomFrame() {
        if (!gestureZoom_) return;
        auto &zoom = *gestureZoom_;
        const double next = zoom.input == ZoomInput::Wheel
                                ? easeWheelZoom(zoom.displayed, zoom.target)
                                : zoom.target;

        if (next == zoom.target) zoomFrame_.stop();
        if (next == zoom.displayed) return;
        zoom.displayed = next;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];

        if (!zoomPreview_) {
            // Anchor the interactive preview at the reading position; PDFKit's
            // clip may still be catching up with the pending demand sync.
            ViewState state = captureState();
            state.zoom.mode = ZoomMode::Manual;
            zoomPreview_ = [[ResizePreview alloc] initWithPDFView:view_
                                                            state:state];

            if (zoomPreview_)
                [host_ addSubview:zoomPreview_
                       positioned:NSWindowAbove
                       relativeTo:nil];
        }
        preview_.hidden = YES;
        [zoomPreview_ zoomTo:next
                      around:[view_ convertPoint:zoom.windowPoint
                                        fromView:nil]];
        [CATransaction commit];
    }

    void clearGestureZoom() {
        zoomFrame_.stop();
        zoomIdle_.stop();
        gestureZoom_.reset();
        [zoomPreview_ removeFromSuperview];
        zoomPreview_ = nil;
    }

    void finishGestureZoom() {
        if (!gestureZoom_) return;
        const auto zoom = *gestureZoom_;

        if (zoom.target == view_.scaleFactor) {
            clearGestureZoom();
            scheduleUpdate(false);

            return;
        }
        // PDFKit lays out and redraws once. Resolve the same PDF coordinate
        // against that new layout before removing the interactive preview.
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        // Finish the composed image before changing PDFKit's frozen layout.
        [zoomPreview_ zoomTo:zoom.target
                      around:[view_ convertPoint:zoom.windowPoint
                                        fromView:nil]];
        applying_ = true;
        view_.scaleFactor = zoom.target;
        [view_ layoutDocumentView];
        NSClipView *clip = clipView(view_);
        const auto inView = [view_ convertPoint:zoom.pagePoint
                                       fromPage:zoom.page];
        const auto inClip = [clip convertPoint:inView fromView:view_];
        const auto cursor = [clip convertPoint:zoom.windowPoint fromView:nil];
        NSRect bounds = clip.bounds;
        bounds.origin.x += inClip.x - cursor.x;
        bounds.origin.y += inClip.y - cursor.y;
        const auto origin = [clip constrainBoundsRect:bounds].origin;
        auto offset = preview::fromNative(
            {origin.x, origin.y}, NSHeight(view_.documentView.bounds),
            NSHeight(clip.bounds), view_.documentView.isFlipped);
        auto layouts = CapturePreviewLayouts(view_);
        const auto size = contentSize();
        geometry_ = std::make_unique<preview::Geometry>(
            layouts, preview::Size{size.width, size.height});
        updatingOverlay_ = true;
        overlay_.documentView.frame = NSMakeRect(0, 0, size.width, size.height);
        updatingOverlay_ = false;
        offset =
            geometry_->clamp({offset.x * nativeFactor() + documentPadding().x,
                              offset.y * nativeFactor() + documentPadding().y},
                             viewport());
        session_.invalidate(revision_->revision(), ++layoutGeneration_, offset);
        setLogicalOffset(offset);
        [preview_ setPageLayouts:std::move(layouts)];
        updateNativeAppearance();
        refreshPreview();
        sync_->demand(now());
        syncTimer_.start();
        zoom_ = {ZoomMode::Manual, view_.scaleFactor};
        viewportSize_ = clip.bounds.size;
        geometryDirty_ = false;
        appliedAnchor_.reset();
        applying_ = false;
        // The new layout starts with empty sibling paper layers. Transfer the
        // zoom cover to the same readiness barrier used by live resizing;
        // releasing it here exposes blank pages while rasters are in flight.
        [view_ holdPreviewForHandoff:zoomPreview_];
        zoomPreview_ = nil;
        clearGestureZoom();
        [CATransaction commit];
        scheduleUpdate(false);
    }

    bool cursorOverPdf(NSPoint point) const {
        NSClipView *clip = clipView(view_);

        return clip && !clip.isHiddenOrHasHiddenAncestor &&
               NSPointInRect([clip convertPoint:point fromView:nil],
                             clip.visibleRect);
    }

    bool handlePinch(NSEvent *event) {
        const auto phase = event.phase;
        const auto point = event.locationInWindow;
        const bool active =
            gestureZoom_ && gestureZoom_->input == ZoomInput::Pinch;

        if (!active && (middleDragY_ || !cursorOverPdf(point))) return false;
        if (phase == NSEventPhaseCancelled) {
            if (active) {
                clearGestureZoom();
                scheduleUpdate(false);
            }

            return true;
        }

        if (phase == NSEventPhaseBegan && active) finishGestureZoom();
        if (phase == NSEventPhaseEnded && !active) return false;

        queueGestureZoom(1 + event.magnification, point, ZoomInput::Pinch);

        if (phase == NSEventPhaseEnded)
            finishGestureZoom();
        else if (phase == NSEventPhaseNone && gestureZoom_)
            zoomIdle_.start();

        return true;
    }

    bool handleZoomEvent(NSEvent *event) {
        if (!ready_ || !isVisible() || !event.window ||
            event.window != view_.window)
            return false;

        if (event.type == NSEventTypeMagnify) return handlePinch(event);
        const bool wheel = event.type == NSEventTypeScrollWheel;

        if (!wheel && event.buttonNumber != 2) return false;

        const NSPoint point = event.locationInWindow;

        if (event.type == NSEventTypeOtherMouseUp) {
            if (!std::exchange(middleDragY_, std::nullopt)) return false;
            finishGestureZoom();

            return true;
        }

        if (event.type == NSEventTypeOtherMouseDragged) {
            if (!middleDragY_) return false;
            const double steps = (point.y - *middleDragY_) / zoomPixelsPerStep;
            middleDragY_ = point.y;
            queueGestureZoom(std::pow(1.2, steps), middleDragStart_,
                             ZoomInput::Drag);

            return true;
        }

        if (!cursorOverPdf(point)) return false;
        if (wheel) {
            if (event.momentumPhase == NSEventPhaseNone) {
                const double steps =
                    event.hasPreciseScrollingDeltas
                        ? event.scrollingDeltaY / zoomPixelsPerStep
                        : event.deltaY;

                if (!middleDragY_) {
                    // A wheel packet can contain accelerated line/pixel
                    // deltas. Keep a packet within 6%, with finer changes
                    // for small precise deltas; middle-drag stays independent.
                    const double multiplier =
                        std::pow(1.06, std::clamp(steps, -1.0, 1.0));
                    queueGestureZoom(multiplier, point, ZoomInput::Wheel);
                }
            }
        } else {
            middleDragY_ = point.y;
            middleDragStart_ = point;
            [overlay_ stopMomentum];
            session_.stop();
            scrollIdle_.start();

            if (view_.focusIntent) view_.focusIntent();
        }

        return true;
    }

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
          // Resolve the semantic color once. AppKit can draw a semantic window
          // background as a material, unlike a preview's plain CALayer fill.
          NSColor *background =
              [NSColor colorWithCGColor:NSColor.windowBackgroundColor.CGColor];
          view_.backgroundColor = background;
          NSScrollView *scroll = [view_.documentView enclosingScrollView];
          scroll.backgroundColor = background;
          scroll.contentView.backgroundColor = background;
        }];
    }
    void updateDocumentAppearance() {
        updateNativeAppearance();
        refreshPreview();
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
                          !applying_ && !pending_ && !resizeState_ &&
                          revision_ &&
                          std::abs(view_.scaleFactor - zoom_.factor) > .00001) {
                          auto state = captureState();
                          zoom_ = {ZoomMode::Manual, view_.scaleFactor};
                          state.zoom = zoom_;
                          pending_ = state;
                          scheduleUpdate(true);

                          return;
                      }
                      scheduleUpdate(geometry);
                    }];
        [observers_ addObject:token];
    }
    double now() const { return clock_.elapsed(); }
    preview::Size viewport() const {
        const auto size = overlay_.contentView.bounds.size;

        return {size.width, size.height};
    }
    double nativeFactor() const {
        return NSWidth([view_ convertRect:view_.documentView.bounds
                                 fromView:view_.documentView]) /
               NSWidth(view_.documentView.bounds);
    }
    preview::Point documentPadding() const {
        const auto v = viewport();

        return {std::max(0.0, (v.width - NSWidth(view_.documentView.bounds) *
                                             nativeFactor()) /
                                  2),
                std::max(0.0, (v.height - NSHeight(view_.documentView.bounds) *
                                              nativeFactor()) /
                                  2)};
    }
    NSSize contentSize() const {
        const auto v = viewport();

        return NSMakeSize(
            std::max(v.width,
                     NSWidth(view_.documentView.bounds) * nativeFactor()),
            std::max(v.height,
                     NSHeight(view_.documentView.bounds) * nativeFactor()));
    }
    preview::Point nativeOffset() const {
        NSClipView *clip = clipView(view_);
        auto p = preview::fromNative(
            {clip.bounds.origin.x, clip.bounds.origin.y},
            NSHeight(view_.documentView.bounds), NSHeight(clip.bounds),
            view_.documentView.isFlipped);

        return {p.x * nativeFactor() + documentPadding().x,
                p.y * nativeFactor() + documentPadding().y};
    }
    void observeClip() {
        NSScrollView *native = view_.documentView.enclosingScrollView;
        // PDFKit resets hasVerticalScroller during its own layout. Disable the
        // controls themselves and use overlay style so they reserve no inset.
        native.scrollerStyle = NSScrollerStyleOverlay;
        native.verticalScroller.alphaValue = 0;
        native.horizontalScroller.alphaValue = 0;
        native.verticalScroller.enabled = NO;
        native.horizontalScroller.enabled = NO;
    }
    void refreshPreview() {
        if (!geometry_ || !preview_) return;
        NSRect frame = [host_ convertRect:clipView(view_).bounds
                                 fromView:clipView(view_)];
        __weak ReadOnlyPDFView *weakView = view_;
        preview_.pagesReady = ^{ [weakView completeResizeHandoff]; };
        // Native pixel alignment must not move the scrolling surface.
        frame.origin.x -= view_.frame.origin.x - host_.bounds.origin.x;
        frame.origin.y -= view_.frame.origin.y - host_.bounds.origin.y;
        preview_.appearance = view_.appearance;
        preview_.frame = frame;
        preview_.hidden = !session_.previewsVisible();
        [view_ setPreviewOffset:session_.offset()];
        [preview_
            updateOffset:session_.offset()
                viewport:viewport()
                   scale:view_.scaleFactor * view_.window.backingScaleFactor
              colorSpace:(view_.window.colorSpace
                              ? view_.window.colorSpace
                              : NSColorSpace.sRGBColorSpace)inverted:inverted_
              generation:session_.generation()
             towardFirst:towardFirst_];
    }
    void beginInput() {
        if (!geometry_ || applying_ || !ready_) return;
        queuedClick_ = queuedRelease_ = nil;
        syncTimer_.stop();
        session_.input(session_.offset(), now());
        // Every caller applies the new offset right after this; refreshing the
        // old one here only doubled the layer work (and every other frame
        // requested a second crop at the stale offset).
        if (preview_) preview_.hidden = !session_.previewsVisible();
        scrollIdle_.start();
    }
    void overlayMoved() {
        if (updatingOverlay_ || applying_ || !geometry_ || !ready_) return;
        if (middleDragY_ || gestureZoom_) {
            // AppKit can finish an animated wheel step after zoom takes over.
            // Keep both the clip and the zoom anchor at the takeover position.
            setLogicalOffset(session_.offset());

            return;
        }
        auto origin = overlay_.contentView.bounds.origin;
        const auto next = geometry_->clamp({origin.x, origin.y}, viewport());
        towardFirst_ = next.y < session_.offset().y;
        beginInput();
        session_.input(next, now());
        refreshPreview();
        scrollIdle_.start();
    }
    void setLogicalOffset(preview::Point p) {
        updatingOverlay_ = true;
        [overlay_.contentView scrollToPoint:NSMakePoint(p.x, p.y)];
        [overlay_ reflectScrolledClipView:overlay_.contentView];
        updatingOverlay_ = false;
    }
    void rebuildSurface() {
        if (!revision_ || !view_.documentView) return;
        observeClip();
        auto layouts = CapturePreviewLayouts(view_);
        const auto size = contentSize();
        geometry_ = std::make_unique<preview::Geometry>(
            layouts, preview::Size{size.width, size.height});
        updatingOverlay_ = true;
        overlay_.documentView.frame = NSMakeRect(0, 0, size.width, size.height);
        updatingOverlay_ = false;
        const auto offset = geometry_->clamp(nativeOffset(), viewport());
        session_.invalidate(revision_->revision(), ++layoutGeneration_, offset);
        setLogicalOffset(offset);
        [preview_ setPageLayouts:std::move(layouts)];
        updateNativeAppearance();
        refreshPreview();
        demandSync();
    }
    void moveNative(preview::Point p) {
        if (!geometry_) return;
        if (nativeInverted_ != inverted_) {
            // Refresh PDFKit's retained tiles under the opaque demand surface.
            // Appearance changes during scrolling only update worker rasters.
            applying_ = true;
            PDFDocument *document = view_.document;
            PDFSelection *selection = view_.currentSelection;
            const double scale = view_.scaleFactor;
            ((ReadOnlyPDFDocument *)document).inverted = inverted_;
            view_.document = nil;
            view_.document = document;
            view_.scaleFactor = scale;
            view_.currentSelection = selection;
            [view_ layoutDocumentView];
            nativeInverted_ = inverted_;
            applying_ = false;
        }
        observeClip();
        NSClipView *clip = clipView(view_);
        p = geometry_->clamp(p, viewport());
        auto native = preview::fromNative(
            {(p.x - documentPadding().x) / nativeFactor(),
             (p.y - documentPadding().y) / nativeFactor()},
            NSHeight(view_.documentView.bounds), NSHeight(clip.bounds),
            view_.documentView.isFlipped);
        native = preview::aligned(native, view_.window.backingScaleFactor *
                                              nativeFactor());
        expectedOrigin_ =
            [clip constrainBoundsRect:NSMakeRect(native.x, native.y,
                                                 NSWidth(clip.bounds),
                                                 NSHeight(clip.bounds))]
                .origin;
        expectedDocument_ = view_.document;
        expectedScale_ = view_.scaleFactor;
        applying_ = true;
        [clip scrollToPoint:expectedOrigin_];
        [clip.enclosingScrollView reflectScrolledClipView:clip];
        applying_ = false;
        alignmentAttempts_ = 0;
        [probe_ resetAtCurrentViewport];
    }
    bool nativeReady() {
        const bool ready =
            view_.document == expectedDocument_ &&
            view_.scaleFactor == expectedScale_ &&
            std::abs(clipView(view_).bounds.origin.x - expectedOrigin_.x) <
                .001 &&
            std::abs(clipView(view_).bounds.origin.y - expectedOrigin_.y) <
                .001 &&
            [probe_ isReadyForSignal:PdfReadinessSignalPageContents];
        if (!ready) return false;
        NSRect expected = NSZeroRect, displayed = NSZeroRect;
        double largestArea = 0;
        for (unsigned index :
             geometry_->visible(session_.offset(), viewport())) {
            const NSRect frame = [preview_ frameForPageAtIndex:index];
            const NSRect visible = NSIntersectionRect(frame, preview_.bounds);
            const double area = NSWidth(visible) * NSHeight(visible);
            if (area <= largestArea) continue;
            const NSRect native =
                [probe_ displayRectForPage:[view_.document pageAtIndex:index]];
            if (NSIsEmptyRect(native)) continue;
            expected = frame;
            displayed = native;
            largestArea = area;
        }
        if (NSIsEmptyRect(displayed)) return true;
        const NSRect actual = [preview_ convertRect:displayed fromView:view_];
        const double backing = view_.window.backingScaleFactor;
        const auto delta =
            preview::aligned({expected.origin.x - actual.origin.x,
                              expected.origin.y - actual.origin.y},
                             backing);
        if (delta.x == 0 && delta.y == 0) return true;
        if (alignmentAttempts_++ >= 4) return false;
        // PDFKit snaps page views independently of its logical page rects.
        // Align the page occupying most of the viewport, rather than a sliver
        // at the previous page's bottom edge. Move the native surface by the
        // remaining screen pixels without quantizing its scroll position a
        // second time. AppKit coordinate conversion keeps input aligned too.
        NSPoint origin = view_.frame.origin;
        origin.x += delta.x;
        origin.y += host_.isFlipped ? delta.y : -delta.y;
        [view_ setFrameOrigin:origin];
        return false;
    }

    void completeSync(bool ok) {
        syncTimer_.stop();

        if (!ok) {
            [preview_ setHandoffFailed:YES];
            queuedClick_ = queuedRelease_ = nil;
            qWarning(
                "PDFKit could not draw the requested viewport after retry");

            return;
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        alignNativePageEdges(view_.documentView.layer,
                             view_.scaleFactor *
                                 view_.window.backingScaleFactor);
        preview_.hidden = YES;
        [view_ completeResizeHandoff];
        // With the previews gone the native viewport is what the reader sees,
        // so the hit-test offset must collapse to zero.
        [view_ setPreviewOffset:session_.offset()];
        observeClip();
        [CATransaction commit];
        NSEvent *click = queuedClick_, *release = queuedRelease_;
        queuedClick_ = queuedRelease_ = nil;

        if (click && NSEqualPoints(queuedPointer_, NSEvent.mouseLocation)) {
            replayingClick_ = true;
            // PDFKit may track selection inside mouseDown. Queue an already
            // received release before entering that nested event loop.
            if (release) [NSApp postEvent:release atStart:YES];
            [NSApp sendEvent:click];
            replayingClick_ = false;
        }
        [view_ refreshHoverArea];
        emit stateChanged();
    }
    void demandSync() {
        if (!geometry_ || !revision_ || !view_ || !sync_) return;
        [overlay_ stopMomentum];
        scrollIdle_.stop();

        if (session_.state() == preview::State::Settled) return;
        [preview_ setHandoffFailed:NO];
        refreshPreview();

        if (sync_->demand(now())) syncTimer_.start();
    }
    bool routeInput(NSEvent *event) {
        const bool mouseDown = event.type == NSEventTypeLeftMouseDown ||
                               event.type == NSEventTypeRightMouseDown ||
                               event.type == NSEventTypeOtherMouseDown;

        if (mouseDown && isVisible() && event.window == view_.window) {
            const auto point = [host_ convertPoint:event.locationInWindow
                                          fromView:nil];

            if (NSPointInRect(point, host_.bounds)) {
                // Foreign native views bypass Qt's popup mouse handling.
                // Consume the outside press just as a Qt widget would.
                if (auto *popup = QApplication::activePopupWidget()) {
                    popup->close();

                    return true;
                }
            }
        }

        if (replayingClick_ || !ready_ || !geometry_ || !isVisible() ||
            event.window != view_.window)
            return false;
        const auto type = event.type;

        if (type == NSEventTypeKeyDown) {
            NSResponder *responder = view_.window.firstResponder;

            if (![responder isKindOfClass:NSView.class] ||
                ![(NSView *)responder isDescendantOf:host_] ||
                (event.modifierFlags &
                 (NSEventModifierFlagCommand | NSEventModifierFlagControl)))
                return false;
            auto p = session_.offset();
            const double page = viewport().height * .9;

            switch (event.keyCode) {
            case 126:
                p.y -= 40;
                break;
            case 125:
                p.y += 40;
                break;
            case 123:
                p.x -= 40;
                break;
            case 124:
                p.x += 40;
                break;
            case 116:
                p.y -= page;
                break;
            case 121:
                p.y += page;
                break;
            case 115:
                p.y = 0;
                break;
            case 119:
                p.y = NSHeight(overlay_.documentView.bounds);
                break;
            case 49:
                p.y += event.modifierFlags & NSEventModifierFlagShift ? -page
                                                                      : page;
                break;
            default:
                return false;
            }
            beginInput();
            setLogicalOffset(geometry_->clamp(p, viewport()));
            overlayMoved();

            return true;
        }
        NSPoint at = [overlay_ convertPoint:event.locationInWindow
                                   fromView:nil];

        if (!NSPointInRect(at, overlay_.bounds)) return false;
        if (type == NSEventTypeScrollWheel &&
            !(event.modifierFlags & NSEventModifierFlagCommand)) {
            [overlay_ scrollWheel:event];

            return true;
        }
        const bool browseButton =
            type == NSEventTypeLeftMouseDown || type == NSEventTypeLeftMouseUp;

        if (browseButton && [view_ usesBrowseTool]) {
            // Browse drags operate on the overlay directly, so they must reach
            // PDFView even while previews cover it. Consuming the press for a
            // demand sync made every gesture after scrolling need two clicks,
            // and swallowing presses while a sync was still in flight dropped
            // the start of a drag until PDFKit had caught up.
            if (queuedClick_) {
                if (type == NSEventTypeLeftMouseUp) queuedRelease_ = event;
                return true;
            }

            if (type == NSEventTypeLeftMouseDown) [overlay_ stopMomentum];
            return false;
        }

        if (type == NSEventTypeLeftMouseUp || type == NSEventTypeRightMouseUp) {
            if (queuedClick_) {
                queuedRelease_ = event;

                return true;
            }

            if (session_.previewsVisible()) {
                [view_ cancelPan];

                return true;
            }

            return false;
        }

        if (type != NSEventTypeLeftMouseDown &&
            type != NSEventTypeRightMouseDown)
            return false;
        NSView *hit = [overlay_ hitTest:at];

        if (hit) {
            beginInput();

            return false;
        }

        if (session_.state() == preview::State::Settled) return false;
        if (session_.state() == preview::State::Syncing) return true;
        [overlay_ stopMomentum];

        if (session_.state() == preview::State::Scrolling ||
            session_.state() == preview::State::Settling) {
            session_.stop();
            session_.tick(now() + preview::ScrollSession::settleDelay);
            scrollIdle_.stop();
            emit stateChanged();

            return true;
        }
        queuedPointer_ = NSEvent.mouseLocation;
        queuedClick_ = event;
        queuedRelease_ = nil;
        demandSync();

        return true;
    }
    void updateNativeAppearance() {
        view_.invertPageColors = inverted_;

        if (nativeInverted_ != inverted_ && geometry_ && revision_) {
            if (session_.state() == preview::State::Settled) {
                session_.invalidate(revision_->revision(), layoutGeneration_,
                                    session_.offset());
                refreshPreview();
                demandSync();
            }
        }
    }
    void scheduleUpdate(bool geometry) {
        if (!geometry && session_.previewsVisible() && !pending_) return;
        if (applying_ || resizeState_) return;
        // A scale gesture can resize the clip before PDFKit announces its new
        // scale. Let that layout settle before applying the saved zoom intent.
        NSClipView *clip = clipView(view_);

        if (clip && !sameViewport(clip.bounds.size, viewportSize_))
            geometry = true;

        if (geometry) demandSync();
        geometryDirty_ |= geometry;

        if (scheduled_) return;
        scheduled_ = true;
        QTimer::singleShot(0, this, [this] {
            scheduled_ = false;

            if (!revision_ || gestureZoom_) return;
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
            if (!navigateApplied_ && (first || geometry)) rebuildSurface();
            navigateApplied_ = false;

            if (first) emit readyForRestore();
            emit stateChanged();
        });
    }
    void apply(ViewState state, bool navigate) {
        updatingOverlay_ = true;
        overlay_.frame = host_.bounds;
        updatingOverlay_ = false;

        if (preview_) preview_.hidden = NO;
        queuedClick_ = queuedRelease_ = nil;
        applying_ = true;
        state.anchor.page = std::clamp(state.anchor.page, 0, pageCount() - 1);

        if (!std::isfinite(state.anchor.position.x()) ||
            !std::isfinite(state.anchor.position.y()))
            state.anchor.position = {};
        appearance_ = state.appearance;
        zoom_ = state.zoom;
        PDFPage *page = [view_.document pageAtIndex:state.anchor.page];
        (void)navigate;
        observeClip();
        NSClipView *clip = clipView(view_);
        double factor = zoom_.factor;

        if (zoom_.mode == ZoomMode::FitWidth)
            factor = view_.scaleFactorForSizeToFit;

        if (zoom_.mode == ZoomMode::FitPage) {
            NSRect rect = pageRect(view_, page);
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
                const double available = viewport().width;
                const double documentWidth =
                    NSWidth(view_.documentView.bounds) * nativeFactor();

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
        NSRect rect = pageRect(view_, page);
        NSView *doc = view_.documentView;
        NSPoint point = NSMakePoint(
            NSMinX(rect) + state.anchor.position.x() * rect.size.width,
            doc.isFlipped
                ? NSMinY(rect) + state.anchor.position.y() * rect.size.height
                : NSMaxY(rect) - state.anchor.position.y() * rect.size.height -
                      clip.bounds.size.height);
        // Explicit layout/navigation changes are covered and invalidate the old
        // attempt.
        session_.invalidate(revision_->revision(), ++layoutGeneration_,
                            session_.offset());
        syncTimer_.stop();
        auto offset =
            preview::fromNative({point.x, point.y}, NSHeight(doc.bounds),
                                NSHeight(clip.bounds), doc.isFlipped);
        auto layouts = CapturePreviewLayouts(view_);
        geometry_ = std::make_unique<preview::Geometry>(
            layouts, preview::Size{contentSize().width, contentSize().height});
        offset =
            geometry_->clamp({offset.x * nativeFactor() + documentPadding().x,
                              offset.y * nativeFactor() + documentPadding().y},
                             viewport());
        session_.invalidate(revision_->revision(), ++layoutGeneration_, offset);
        updatingOverlay_ = true;
        overlay_.documentView.frame =
            NSMakeRect(0, 0, contentSize().width, contentSize().height);
        updatingOverlay_ = false;
        setLogicalOffset(offset);
        [preview_ setPageLayouts:std::move(layouts)];
        updateNativeAppearance();
        refreshPreview();
        sync_->demand(now());
        syncTimer_.start();
        navigateApplied_ = true;
        applying_ = false;
        requestedAnchor_ = state.anchor;
        appliedAnchor_ = captureState().anchor;
    }
    QWidget *container_;
    PdfPaneHost *__strong host_;
    ReadOnlyPDFView *__strong view_;
    NSMutableArray *__strong observers_;
    id __strong zoomEventMonitor_;
    std::optional<double> middleDragY_;
    NSPoint middleDragStart_ = NSZeroPoint;
    std::optional<GestureZoom> gestureZoom_;
    ResizePreview *__strong zoomPreview_;
    QTimer zoomFrame_, zoomIdle_;
    OverlayScrollView *__strong overlay_;
    PreviewHost *__strong preview_;
    PdfReadinessProbe *__strong probe_;
    PDFDocument *__weak expectedDocument_;
    NSPoint expectedOrigin_ = NSZeroPoint, queuedPointer_ = NSZeroPoint;
    double expectedScale_ = 1;
    std::unique_ptr<preview::Geometry> geometry_;
    preview::ScrollSession session_;
    std::unique_ptr<preview::SyncController> sync_;
    std::uint64_t layoutGeneration_ = 0;
    QElapsedTimer clock_;
    QTimer syncTimer_, scrollIdle_;
    int alignmentAttempts_ = 0;
    NSEvent *__strong queuedClick_, *__strong queuedRelease_;
    bool rasterFailure_ = false, replayingClick_ = false,
         updatingOverlay_ = false, towardFirst_ = false,
         navigateApplied_ = false;
    NSView *__weak chromeDocument_;
    NSSize viewportSize_ = NSZeroSize;
    PdfRevision revision_;
    std::optional<ViewState> pending_;
    std::optional<ViewState> resizeState_;
    std::optional<Anchor> appliedAnchor_;
    Anchor requestedAnchor_;
    ZoomState zoom_;
    AppearanceMode appearance_ = AppearanceMode::FollowSystem;
    bool ready_ = false, scheduled_ = false, geometryDirty_ = false,
         applying_ = false;
    bool inverted_ = false, nativeInverted_ = false, chromeDark_ = false;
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
