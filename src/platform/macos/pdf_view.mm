#include "documents/file_snapshot.h"
#include "pdf_readiness.h"
#include "preview_host.h"
#include "pdf_view.h"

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
#import <QuartzCore/QuartzCore.h>

static char pageLayerObservation;

@class NativePageLayers;

@interface ReadOnlyPDFView : PDFView <PdfTileDrawReporting>
@property(nonatomic, copy, nullable) PdfTileDrawBlock pageTileDrawn;
@property(nonatomic, copy) void (^linkIntent)
    (PDFDestination *, NSEventModifierFlags);
@property(nonatomic, copy) void (^geometryChanged)(void);
@property(nonatomic, copy) void (^geometryWillChange)(void);
@property(nonatomic, copy) void (^frameSizeChanged)(void);
@property(nonatomic, copy) std::optional<ViewState> (^resizePreviewState)(void);
@property(nonatomic, copy) void (^focusIntent)(void);
@property(nonatomic) BOOL consumedLink;
@property(nonatomic, strong) NativePageLayers *pageLayers;
@property(atomic) BOOL invertPageColors;
- (void)drawPage:(PDFPage *)page toBitmapContext:(CGContextRef)context;
- (void)setPointerTool:(PointerTool)tool;
- (void)cancelPan;
- (void)setPaneResizeActive:(BOOL)active;
- (void)finishResizePreview;
@end

namespace {
constexpr int largeDocumentPages = 4000;
constexpr NSUInteger liveScrollLookahead = 1;
constexpr NSUInteger defaultScrollLookahead = 2;
constexpr NSUInteger wideScrollLookahead = 11;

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

bool supportsScrollRaster(PDFPage *page) {
    return page && page.rotation % 360 == 0 &&
           NSEqualPoints([page boundsForBox:kPDFDisplayBoxCropBox].origin,
                         NSZeroPoint);
}

NSArray<PDFPage *> *pagesInViewport(PDFView *view, NSRect viewport) {
    // PDFKit's visiblePages enumerates the document. For a continuous
    // vertical layout, the current page and its neighbors usually suffice.
    PDFDocument *document = view.document;
    PDFPage *current = view.currentPage;
    if (!current || current.document != document) return view.visiblePages;
    const auto index = [document indexForPage:current];
    const auto count = document.pageCount;
    if (index >= count || !NSIntersectsRect(pageRect(view, current), viewport))
        return view.visiblePages;
    NSMutableArray<PDFPage *> *pages = [NSMutableArray arrayWithObject:current];
    const bool flipped = view.documentView.isFlipped;
    constexpr NSUInteger neighborLimit = 8;
    for (bool before : {true, false}) {
        const auto available = before ? index : count - 1 - index;
        for (NSUInteger offset = 1; offset <= available; ++offset) {
            if (offset > neighborLimit) return view.visiblePages;
            PDFPage *page =
                [document pageAtIndex:before ? index - offset : index + offset];
            const auto rect = pageRect(view, page);
            if (NSIsEmptyRect(rect)) return view.visiblePages;
            const bool above = before == flipped;
            if (above ? NSMaxY(rect) <= NSMinY(viewport)
                      : NSMinY(rect) >= NSMaxY(viewport))
                break;
            if (NSIntersectsRect(rect, viewport)) {
                if (before)
                    [pages insertObject:page atIndex:0];
                else
                    [pages addObject:page];
            }
        }
    }
    return pages;
}

PDFPage *pageForLayer(PDFView *view, CGRect documentRect) {
    PDFDocument *document = view.document;
    if (document.pageCount < largeDocumentPages) return nil;
    PDFPage *page = view.currentPage;
    if (!page) return nil;
    const auto matches = [documentRect](NSRect rect) {
        return std::abs(NSMinX(rect) - NSMinX(documentRect)) < .5 &&
               std::abs(NSMinY(rect) - NSMinY(documentRect)) < .5 &&
               std::abs(rect.size.width - documentRect.size.width) < .5 &&
               std::abs(rect.size.height - documentRect.size.height) < .5;
    };
    const auto currentRect = pageRect(view, page);
    if (matches(currentRect)) return page;
    const auto index = [document indexForPage:page];
    if (index >= document.pageCount) return nil;
    const bool towardFirst = (NSMidY(documentRect) < NSMidY(currentRect)) ==
                             view.documentView.isFlipped;
    if (towardFirst ? index == 0 : index + 1 >= document.pageCount) return nil;
    PDFPage *neighbor =
        [document pageAtIndex:towardFirst ? index - 1 : index + 1];
    return matches(pageRect(view, neighbor)) ? neighbor : nil;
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

constexpr auto pageBitmapFormat =
    static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst) |
    kCGBitmapByteOrder32Little;

std::pair<size_t, size_t> pageBitmapSize(NSSize size, double &scale) {
    const double w = size.width, h = size.height;
    if (!std::isfinite(w) || !std::isfinite(h) || w <= 0 || h <= 0 ||
        !std::isfinite(scale) || scale <= 0)
        return {};
    constexpr double maxPixels = 8 * 1024 * 1024;
    scale = std::min({scale, 4094.0 / w, 4094.0 / h,
                      std::sqrt((maxPixels - 16384) / (w * h))});
    // Avoid adding a pixel when multiplication only exceeds an integer by
    // floating-point roundoff (for example 600 * 2.7).
    return {static_cast<size_t>(std::ceil(w * scale - 1e-7)),
            static_cast<size_t>(std::ceil(h * scale - 1e-7))};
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
@property(nonatomic, strong) NativePageImage *raster;
@end
@implementation PreparedScrollPage
- (void)setRaster:(NativePageImage *)raster {
    _raster = raster;
    self.contentsScale = raster.rasterScale;
    self.contentsGravity = raster.rasterScale < raster.requestedScale
                               ? kCAGravityResize
                               : kCAGravityBottomLeft;
    self.contents = raster.pixels;
}
@end

// Only the worker queue opens and renders this copy of the document. It
// shares immutable PDF bytes with the reader and owns its own page objects.
@interface PageRasterSource : NSObject
- (instancetype)initWithRevision:(PdfRevision)revision;
- (BOOL)hasRevision:(const PdfRevision &)revision;
- (NativePageImage *)previewRasterAtIndex:(NSUInteger)index scale:(double)scale colorSpace:(NSColorSpace *)colorSpace inverted:(BOOL)inverted;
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
    if (!supportsScrollRaster(page)) return nil;
    const NSRect bounds = [page boundsForBox:kPDFDisplayBoxCropBox];
    auto draw = ^(CGContextRef context) {
      [page drawWithBox:kPDFDisplayBoxCropBox toContext:context];
      if (inverted) invertBitmap(context);
    };
    // Share the worker's pixel buffer with Core Animation so a newly visible
    // page does not need a full bitmap upload in the scroll frame.
    double density = scale;
    id pixels = drawScrollPageSurface(bounds.size, density, colorSpace, draw);
    if (!pixels) {
        CGImageRef image =
            drawPageImage(bounds.size, density, colorSpace.CGColorSpace, draw);
        pixels = CFBridgingRelease(image);
        if (!pixels) return nil;
    }
    NativePageImage *raster = [NativePageImage new];
    raster.pixels = pixels;
    raster.colorSpace = colorSpace;
    raster.requestedScale = scale;
    raster.rasterScale = density;
    raster.inverted = inverted;
    raster.bounds = bounds;
    return raster;
}
- (NativePageImage *)previewRasterAtIndex:(NSUInteger)index scale:(double)scale colorSpace:(NSColorSpace *)space inverted:(BOOL)inverted {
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
        CGContextConcatCTM(context, CGPDFPageGetDrawingTransform(page.pageRef, kCGPDFCropBox,
            CGRectMake(0, 0, size.width, size.height), 0, true));
        CGContextDrawPDFPage(context, page.pageRef);
        if (inverted) invertBitmap(context);
    };
    id pixels = drawScrollPageSurface(size, density, space, draw);
    if (!pixels) pixels = CFBridgingRelease(drawPageImage(size, density, space.CGColorSpace, draw));
    if (!pixels) return nil;
    NativePageImage *raster = [NativePageImage new];
    raster.pixels = pixels; raster.bounds = CGRectMake(0, 0, size.width, size.height);
    raster.rasterScale = density; raster.requestedScale = scale;
    raster.colorSpace = space; raster.inverted = inverted;
    return raster;
}

@end

std::vector<preview::PageLayout> CapturePreviewLayouts(PDFView *view) {
    NSCAssert(NSThread.isMainThread, @"Main thread required");
    std::vector<preview::PageLayout> layouts;
    const double height = NSHeight(view.documentView.bounds);
    for (NSUInteger i = 0; i < view.document.pageCount; ++i) {
        PDFPage *page = [view.document pageAtIndex:i];
        NSRect rect = pageRect(view, page);
        auto origin = preview::fromNative({rect.origin.x, rect.origin.y}, height,
                                          rect.size.height, view.documentView.isFlipped);
        layouts.push_back({static_cast<unsigned>(i), {origin, {rect.size.width, rect.size.height}},
                           static_cast<int>(page.rotation), view.window ? view.window.backingScaleFactor : 1});
    }
    return layouts;
}

// Independent of PDFKit's private page-layer tree. All layer/cache work is main-thread only.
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
    std::shared_ptr<std::atomic_bool> _cancel;
    std::uint64_t _generation, _request;
    BOOL _failed;
}
- (instancetype)initWithFrame:(NSRect)frame revision:(PdfRevision)revision {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        _source = [[PageRasterSource alloc] initWithRevision:std::move(revision)];
        _queue = dispatch_queue_create("pdf.sibling.preview", DISPATCH_QUEUE_SERIAL);
        _cache = [NSMutableDictionary new];
        _costs = [NSMutableDictionary new]; _lru = [NSMutableArray new];
        _pages = [NSMutableDictionary new];
    }
    return self;
}
- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return YES; }
- (void)dealloc { if (_cancel) _cancel->store(true); }
- (NSUInteger)displayedPageCount { return _pages.count; }
- (void)setPageLayouts:(std::vector<preview::PageLayout>)pages {
    NSAssert(NSThread.isMainThread, @"Main thread required");
    if (_cancel) _cancel->store(true);
    ++_request; _signature = nil;
    _layouts = std::move(pages);
    for (CALayer *page in _pages.allValues) [page removeFromSuperlayer];
    [_pages removeAllObjects];
}
- (void)purgeRasterCache { [_cache removeAllObjects]; [_costs removeAllObjects]; [_lru removeAllObjects]; _bytes = 0; _signature = nil; }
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
- (void)updateOffset:(preview::Point)offset viewport:(preview::Size)viewport
              scale:(double)scale colorSpace:(NSColorSpace *)space
           inverted:(BOOL)inverted generation:(std::uint64_t)generation
        towardFirst:(BOOL)towardFirst {
    NSAssert(NSThread.isMainThread, @"Main thread required");
    if (!std::isfinite(scale) || scale <= 0 || !space) return;
    auto first = std::lower_bound(_layouts.begin(), _layouts.end(), offset.y,
        [](const preview::PageLayout &p, double y) {
            return p.crop.origin.y + p.crop.size.height <= y;
        });
    auto end = first;
    while (end != _layouts.end() && end->crop.origin.y < offset.y + viewport.height) ++end;
    NSMutableSet<NSNumber *> *visible = [NSMutableSet new];
    NSMutableArray<NSNumber *> *requests = [NSMutableArray new];
    NSMutableDictionary<NSNumber *, NSString *> *keys = [NSMutableDictionary new];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    self.layer.backgroundColor = NSColor.windowBackgroundColor.CGColor;
    for (auto it = first; it != end; ++it) {
        NSNumber *index = @(it->index);
        [visible addObject:index];
        CALayer *page = _pages[index];
        if (!page) { page = [CALayer layer]; _pages[index] = page; [self.layer addSublayer:page]; }
        const auto a = preview::aligned({it->crop.origin.x - offset.x, it->crop.origin.y - offset.y}, it->backingScale);
        const auto b = preview::aligned({it->crop.origin.x + it->crop.size.width - offset.x,
                                        it->crop.origin.y + it->crop.size.height - offset.y}, it->backingScale);
        page.frame = CGRectMake(a.x, a.y, b.x-a.x, b.y-a.y);
        page.backgroundColor = (inverted ? NSColor.blackColor : NSColor.whiteColor).CGColor;
        [requests addObject:index];
    }
    for (NSNumber *index in _pages.allKeys) if (![visible containsObject:index]) {
        [_pages[index] removeFromSuperlayer]; [_pages removeObjectForKey:index];
    }
    // Visible pages first, followed by two neighbors in the travel direction.
    for (int distance = 1; distance <= 2; ++distance) {
        for (bool before : {bool(towardFirst), !bool(towardFirst)}) {
            auto available = before ? first - _layouts.begin() : _layouts.end() - end;
            if (distance <= available) {
                auto it = before ? first - distance : end + distance - 1;
                [requests addObject:@(it->index)];
            }
        }
    }
    NSMutableArray<NSNumber *> *missing = [NSMutableArray new];
    for (NSNumber *index in requests) {
        NSString *key = [NSString stringWithFormat:@"%@:%a:%@:%d", index, scale, space.ICCProfileData, inverted];
        keys[index] = key;
        NativePageImage *raster = [_cache objectForKey:key];
        CALayer *page = _pages[index];
        page.contents = raster.pixels;
        page.contentsGravity = kCAGravityResize;
        if (!raster) [missing addObject:index];
    }
    [self setHandoffFailed:_failed];
    [CATransaction commit];
    NSString *signature = [NSString stringWithFormat:@"%@:%a:%@:%d:%llu", requests, scale, space.ICCProfileData, inverted, (unsigned long long)generation];
    if ([_signature isEqual:signature]) return;
    _signature = signature;
    if (_cancel) _cancel->store(true);
    auto cancel = std::make_shared<std::atomic_bool>(false);
    _cancel = cancel; _generation = generation;
    const auto request = ++_request;
    PageRasterSource *source = _source;
    __weak PreviewHost *weakSelf = self;
    dispatch_async(_queue, ^{
        for (NSNumber *index in missing) {
            if (cancel->load()) break;
            @autoreleasepool {
                NativePageImage *raster = [source previewRasterAtIndex:index.unsignedIntegerValue scale:scale colorSpace:space inverted:inverted];
                if (!raster || cancel->load()) continue;
                dispatch_async(dispatch_get_main_queue(), ^{
                    PreviewHost *host = weakSelf;
                    if (!host || cancel->load() || host->_generation != generation || host->_request != request) return;
                    double density = raster.rasterScale;
                    const auto [w,h] = pageBitmapSize(raster.bounds.size, density);
                    const size_t cost = w*h*4;
                    constexpr size_t budget = 128 * 1024 * 1024;
                    while (host->_bytes + cost > budget && host->_lru.count) {
                        NSString *oldest = host->_lru.firstObject;
                        host->_bytes -= host->_costs[oldest].unsignedLongLongValue;
                        [host->_cache removeObjectForKey:oldest];
                        [host->_costs removeObjectForKey:oldest];
                        [host->_lru removeObjectAtIndex:0];
                    }
                    if (cost <= budget) {
                        host->_cache[keys[index]] = raster;
                        host->_costs[keys[index]] = @(cost);
                        [host->_lru addObject:keys[index]];
                        host->_bytes += cost;
                    }
                    [CATransaction begin]; [CATransaction setDisableActions:YES];
                    host->_pages[index].contents = raster.pixels;
                    host->_pages[index].sublayers = nil;
                    [CATransaction commit];
                });
            }
        }
    });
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
    NSMutableDictionary<NSNumber *, PreparedScrollPage *> *_scrollPreviews;
    NSArray<NSNumber *> *_nearbyPages;
    NSColorSpace *_rasterColorSpace;
    double _rasterScale;
    std::shared_ptr<std::atomic_bool> _rasterCancellation;
    BOOL _inverted;
    BOOL _updating;
}
@property(nonatomic, weak) ReadOnlyPDFView *pdfView;
- (void)watchLayer:(CALayer *)layer;
- (void)setInverted:(BOOL)inverted;
- (void)prefetchNearVisiblePages:(PdfRevision)revision
                     towardFirst:(BOOL)towardFirst;
- (void)prefetch:(PdfRevision)revision
        fromPage:(NSUInteger)first
          toPage:(NSUInteger)last
     towardFirst:(BOOL)towardFirst
      liveScroll:(BOOL)liveScroll;
- (void)resetRasterSource;
- (BOOL)showScrollPreview:(NSUInteger)index inRect:(NSRect)rect;
- (void)removeScrollPreviewAtIndex:(NSUInteger)index;
- (void)removeScrollPreviews;
@end
@implementation NativePageLayers
- (instancetype)init {
    if ((self = [super init])) {
        _layers = [NSHashTable weakObjectsHashTable];
        _images = [NSMapTable weakToStrongObjectsMapTable];
        _paperColors = [NSMapTable weakToStrongObjectsMapTable];
        _previews = [NSMapTable weakToStrongObjectsMapTable];
        _scrollPreviews = [NSMutableDictionary new];
    }
    return self;
}
- (void)dealloc {
    if (_rasterCancellation) _rasterCancellation->store(true);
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
- (void)prefetchNearVisiblePages:(PdfRevision)revision
                     towardFirst:(BOOL)towardFirst {
    ReadOnlyPDFView *view = self.pdfView;
    if (_scrollPreviews.count || view.currentSelection ||
        view.highlightedSelections.count)
        return;
    PDFDocument *document = view.document;
    NSArray<PDFPage *> *visible =
        pagesInViewport(view, clipView(view).documentVisibleRect);
    if (!visible.count) return;
    NSUInteger first = [document indexForPage:visible.firstObject];
    NSUInteger last = [document indexForPage:visible.lastObject];
    if (first >= document.pageCount || last >= document.pageCount) return;
    if (first > last) std::swap(first, last);
    [self prefetch:revision
           fromPage:first
             toPage:last
        towardFirst:towardFirst
         liveScroll:NO];
}
- (void)prefetch:(PdfRevision)revision
        fromPage:(NSUInteger)first
          toPage:(NSUInteger)last
     towardFirst:(BOOL)towardFirst
      liveScroll:(BOOL)liveScroll {
    ReadOnlyPDFView *view = self.pdfView;
    PDFDocument *document = view.document;
    const auto count = document.pageCount;
    const double scale = view.scaleFactor * view.window.backingScaleFactor;
    NSColorSpace *colorSpace = view.window.colorSpace;
    if (!std::isfinite(scale) || scale <= 0 || !colorSpace) return;
    NSMutableArray<NSNumber *> *nearby = [NSMutableArray new];
    // Prioritize visible previews. At rest, also prepare the current pages
    // if a sideways move can expose areas PDFKit hasn't drawn yet.
    const bool prepareForPan =
        !liveScroll && NSWidth(view.documentView.bounds) >
                           NSWidth(clipView(view).documentVisibleRect) + .00001;
    for (auto index = first; index <= last; ++index) {
        NSNumber *key = @(index);
        if (prepareForPan || _scrollPreviews[key]) [nearby addObject:key];
    }
    // During a swipe, rasterize only the immediate neighbors. Prepare
    // farther pages for jumps from a settled viewport within a byte budget.
    const auto lookahead =
        liveScroll ? liveScrollLookahead : wideScrollLookahead;
    size_t extraBytes = 96 * 1024 * 1024;
    for (NSUInteger offset = 1; offset <= lookahead; ++offset) {
        for (bool before : {bool(towardFirst), !towardFirst}) {
            if (before ? offset > first : offset >= count - last) continue;
            const auto index = before ? first - offset : last + offset;
            if (offset > defaultScrollLookahead) {
                PDFPage *page = [document pageAtIndex:index];
                const auto bounds = [page boundsForBox:kPDFDisplayBoxCropBox];
                double density = scale;
                const auto [width, height] =
                    pageBitmapSize(bounds.size, density);
                if (!width || !height || density != scale) continue;
                const auto rowBytes =
                    IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4);
                const auto bytes = rowBytes * height;
                if (bytes > extraBytes) continue;
                extraBytes -= bytes;
            }
            [nearby addObject:@(index)];
        }
    }
    if (!_rasterQueue) {
        _rasterQueue = dispatch_queue_create(
            "pdf.page.preview",
            dispatch_queue_attr_make_with_qos_class(
                DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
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
    // Finish the in-flight page, then prioritize the new viewport.
    if (_rasterCancellation) _rasterCancellation->store(true);
    // Drop rasters outside the current prefetch range.
    for (NSNumber *index in _preparedRasters.allKeys)
        if (![nearby containsObject:index])
            [_preparedRasters removeObjectForKey:index];
    [self startRasterPrefetch];
}
- (void)resetRasterSource {
    if (_rasterCancellation) _rasterCancellation->store(true);
    _rasterSource = nil;
    _nearbyPages = nil;
    [_preparedRasters removeAllObjects];
}
- (void)startRasterPrefetch {
    if (_rasterCancellation || !_nearbyPages.count) return;
    NSArray<NSNumber *> *pages = _nearbyPages;
    PageRasterSource *source = _rasterSource;
    NSColorSpace *colorSpace = _rasterColorSpace;
    const double scale = _rasterScale;
    const BOOL inverted = _inverted;
    NSMutableArray<NSNumber *> *missing = [NSMutableArray new];
    for (NSNumber *index in pages)
        if (!_preparedRasters[index]) [missing addObject:index];
    if (!missing.count) return;
    auto cancellation = std::make_shared<std::atomic_bool>(false);
    _rasterCancellation = cancellation;
    __weak NativePageLayers *weakSelf = self;
    dispatch_async(_rasterQueue, ^{
      for (NSNumber *index in missing) {
          if (cancellation->load()) break;
          @autoreleasepool {
              auto *raster = [source rasterAtIndex:index.unsignedIntegerValue
                                             scale:scale
                                        colorSpace:colorSpace
                                          inverted:inverted];
              if (!raster) continue;
              // Make the leading page available as soon as it is rendered.
              dispatch_async(dispatch_get_main_queue(), ^{
                NativePageLayers *layers = weakSelf;
                if (layers && source == layers->_rasterSource &&
                    scale == layers->_rasterScale &&
                    inverted == layers->_inverted &&
                    [colorSpace isEqual:layers->_rasterColorSpace] &&
                    [layers->_nearbyPages containsObject:index]) {
                    layers->_preparedRasters[index] = raster;
                    PreparedScrollPage *preview =
                        layers->_scrollPreviews[index];
                    if (preview && !preview.raster &&
                        std::abs(NSWidth(preview.frame) -
                                 NSWidth(raster.bounds)) <= .001 &&
                        std::abs(NSHeight(preview.frame) -
                                 NSHeight(raster.bounds)) <= .001) {
                        [CATransaction begin];
                        [CATransaction setDisableActions:YES];
                        preview.raster = raster;
                        [CATransaction commit];
                    }
                }
              });
          }
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        NativePageLayers *layers = weakSelf;
        if (!layers) return;
        layers->_rasterCancellation.reset();
        if (cancellation->load()) [layers startRasterPrefetch];
      });
    });
}
- (BOOL)showScrollPreview:(NSUInteger)index inRect:(NSRect)rect {
    if (_scrollPreviews[@(index)]) return YES;
    ReadOnlyPDFView *view = self.pdfView;
    NativePageImage *raster = _preparedRasters[@(index)];
    NSView *documentView = view.documentView;
    CALayer *root = documentView.layer;
    const double scale = view.scaleFactor;
    if (!root || view.currentSelection || view.highlightedSelections.count)
        return NO;
    if (raster &&
        (raster.inverted != _inverted ||
         raster.requestedScale != scale * view.window.backingScaleFactor ||
         ![raster.colorSpace isEqual:view.window.colorSpace] ||
         std::abs(rect.size.width - raster.bounds.size.width) > .001 ||
         std::abs(rect.size.height - raster.bounds.size.height) > .001))
        raster = nil;
    PreparedScrollPage *preview = [PreparedScrollPage layer];
    // Use the same backing pixel grid as the native page views.
    NSRect backing = [documentView convertRectToBacking:rect];
    backing.origin =
        NSMakePoint(std::round(backing.origin.x), std::round(backing.origin.y));
    rect.origin = [documentView convertRectFromBacking:backing].origin;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    preview.frame = rect;
    preview.backgroundColor =
        CGColorGetConstantColor(_inverted ? kCGColorBlack : kCGColorWhite);
    if (raster) preview.raster = raster;
    preview.masksToBounds = YES;
    _updating = YES;
    [root addSublayer:preview];
    _updating = NO;
    [CATransaction commit];
    _scrollPreviews[@(index)] = preview;
    return YES;
}
- (void)removeScrollPreviewAtIndex:(NSUInteger)index {
    NSNumber *key = @(index);
    PreparedScrollPage *preview = _scrollPreviews[key];
    if (!preview) return;
    _updating = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [preview removeFromSuperlayer];
    [CATransaction commit];
    _updating = NO;
    // A reversal can expose this page again before PDFKit catches up.
    if (preview.raster) _preparedRasters[key] = preview.raster;
    [_scrollPreviews removeObjectForKey:key];
}
- (void)removeScrollPreviews {
    if (!_scrollPreviews.count) return;
    _updating = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (PreparedScrollPage *preview in _scrollPreviews.objectEnumerator)
        [preview removeFromSuperlayer];
    [CATransaction commit];
    _updating = NO;
    [_scrollPreviews removeAllObjects];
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
    if (hasImage || preview || whitePaper ||
        [_paperColors objectForKey:layer]) {
        CALayer *first = layer.superlayer.sublayers.firstObject;
        if (first && first != layer && !CGRectIsEmpty(layer.frame) &&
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
        page = pageForLayer(view, documentRect);
        if (!page)
            page = [view pageForPoint:NSMakePoint(CGRectGetMidX(rect),
                                                  CGRectGetMidY(rect))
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
        if (!rotation && (_preparedRasters.count || _scrollPreviews.count) &&
            !view.currentSelection && !view.highlightedSelections.count) {
            NSNumber *index = @([view.document indexForPage:page]);
            NativePageImage *prepared = _preparedRasters[index];
            if (!prepared) prepared = _scrollPreviews[index].raster;
            if (prepared && prepared.requestedScale == requestedScale &&
                prepared.inverted == _inverted &&
                [prepared.colorSpace isEqual:colorSpace] &&
                NSEqualSizes(prepared.bounds.size, target.bounds.size)) {
                cached = [NativePageImage new];
                cached.pixels = prepared.pixels;
                cached.colorSpace = prepared.colorSpace;
                cached.requestedScale = prepared.requestedScale;
                cached.rasterScale = prepared.rasterScale;
                cached.inverted = prepared.inverted;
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
    // Fill the paper with capped rasters. At native density, keep exact
    // pixel pitch and clip fractional edge padding.
    target.contentsGravity = cached.rasterScale < cached.requestedScale
                                 ? kCAGravityResize
                             : rotation == 90  ? kCAGravityBottomRight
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
        if (_rasterCancellation) _rasterCancellation->store(true);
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
    if ((self = [super initWithFrame:view.frame])) {
        _pdf = view;
        _mode = state.zoom.mode;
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
        _rasterScale = view.window.backingScaleFactor * _initialScale;
        if (_mode == ZoomMode::FitPage) {
            PDFPage *page = [view.document pageAtIndex:state.anchor.page];
            if (!page) return nil;
            const auto box = [page boundsForBox:kPDFDisplayBoxCropBox];
            _fitPageSize = [view convertRect:box fromPage:page].size;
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
    const bool flipped = view.isFlipped;
    const double documentTop = flipped ? NSMinY(_document) : NSMaxY(_document);
    const double viewportTop = flipped ? NSMinY(_viewport) : NSMaxY(_viewport);
    const double direction = flipped ? 1.0 : -1.0;
    // Keep the original top PDF coordinate under the viewport edge. The
    // document ends constrain that anchor in the same way as the clip view.
    const double offset =
        std::clamp(direction * (viewportTop - documentTop) * ratio, 0.0,
                   std::max(0.0, _document.size.height * ratio - height));
    double xOrigin = _insets.left + width / 2 - NSMidX(_viewport) * ratio;
    if (_mode == ZoomMode::Manual) {
        // At fixed zoom keep the left reading coordinate while there is room
        // to pan. Center the document once it fits in the viewport.
        const double extraWidth = width - NSWidth(_document);
        const double scrollX = std::clamp(NSMinX(_viewport) - NSMinX(_document),
                                          0.0, std::max(0.0, -extraWidth));
        xOrigin = _insets.left + std::max(0.0, extraWidth / 2) - scrollX -
                  NSMinX(_document);
    }
    [self showPagesAtRatio:ratio offset:offset xOrigin:xOrigin height:height];
}
- (void)zoomTo:(double)scale around:(NSPoint)point {
    PDFView *view = _pdf;
    const double ratio = scale / _initialScale;
    const double direction = view.isFlipped ? 1 : -1;
    const double documentTop =
        view.isFlipped ? NSMinY(_document) : NSMaxY(_document);
    const double viewportTop =
        view.isFlipped ? NSMinY(_viewport) : NSMaxY(_viewport);
    const double height = NSHeight(_viewport);
    const double width = NSWidth(_viewport);
    const double offset = std::clamp(
        direction * ((point.y - documentTop) * ratio - (point.y - viewportTop)),
        0.0, std::max(0.0, NSHeight(_document) * ratio - height));
    const double extraWidth = width - NSWidth(_document) * ratio;
    const double scrollX = std::clamp((point.x - NSMinX(_document)) * ratio -
                                          (point.x - NSMinX(_viewport)),
                                      0.0, std::max(0.0, -extraWidth));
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
    BOOL _liveResize;
    BOOL _paneResize;
    PointerTool _pointerTool;
    NSEvent *_panPress;
    NSPoint _panOrigin;
    BOOL _panned;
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
    [self reportTileDraw:page];
}
- (void)drawPage:(PDFPage *)page toBitmapContext:(CGContextRef)context {
    [super drawPage:page toContext:context];
    if (self.invertPageColors) invertBitmap(context);
}
- (void)reportTileDraw:(PDFPage *)page {
    // PDFKit renders tiles on its own threads. The hook is nil unless a
    // readiness experiment attached one.
    auto report = self.pageTileDrawn;
    if (report) report(page);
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
        if (_resizePreview)
            [self.superview addSubview:_resizePreview
                            positioned:NSWindowAbove
                            relativeTo:self];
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
}
- (void)setPaneResizeActive:(BOOL)active {
    _paneResize = active;
    if (!active && !_liveResize) [self finishResizePreview];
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
- (void)setPointerTool:(PointerTool)tool {
    if (_pointerTool == tool) return;
    _pointerTool = tool;
    [self cancelPan];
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
}
- (void)setCursorForAreaOfInterest:(PDFAreaOfInterest)area {
    if (_pointerTool == PointerTool::Browse)
        [NSCursor.closedHandCursor set];
    else
        [super setCursorForAreaOfInterest:area];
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
        _panOrigin = clipView(self).bounds.origin;
        _panned = NO;
        [self clearSelection];
        [NSCursor.closedHandCursor set];
        return;
    }
    // Consume links before PDFKit can navigate the source view on Cmd-click.
    self.consumedLink = [self followLink:event];
    if (!self.consumedLink) [super mouseDown:event];
}
- (void)panToEvent:(NSEvent *)event {
    NSClipView *clip = clipView(self);
    if (!_panPress || !clip) return;
    const NSPoint start = _panPress.locationInWindow;
    const NSPoint end = event.locationInWindow;
    if (!_panned && std::abs(end.x - start.x) + std::abs(end.y - start.y) <
                        QApplication::startDragDistance())
        return;
    _panned = YES;
    const NSPoint clipStart = [clip convertPoint:start fromView:nil];
    const NSPoint clipEnd = [clip convertPoint:end fromView:nil];
    NSRect bounds = clip.bounds;
    bounds.origin = NSMakePoint(_panOrigin.x + clipStart.x - clipEnd.x,
                                _panOrigin.y + clipStart.y - clipEnd.y);
    [clip scrollToPoint:[clip constrainBoundsRect:bounds].origin];
    [self.documentView.enclosingScrollView reflectScrolledClipView:clip];
}
- (void)mouseDragged:(NSEvent *)event {
    if (_pointerTool == PointerTool::Browse)
        [self panToEvent:event];
    else if (!self.consumedLink)
        [super mouseDragged:event];
}
- (void)mouseUp:(NSEvent *)event {
    if (_pointerTool == PointerTool::Browse) {
        [self panToEvent:event];
        NSEvent *press = _panPress;
        [self cancelPan];
        if (press && !_panned) [self followLink:press];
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
        scrollIdle_.setInterval(160);
        connect(&scrollIdle_, &QTimer::timeout, this,
                [this] { finishScroll(); });
        zoomFrame_.setTimerType(Qt::PreciseTimer);
        zoomFrame_.setInterval(16);
        connect(&zoomFrame_, &QTimer::timeout, this,
                [this] { drawZoomFrame(); });
        zoomIdle_.setSingleShot(true);
        zoomIdle_.setInterval(140);
        connect(&zoomIdle_, &QTimer::timeout, this,
                [this] { finishGestureZoom(); });
        installNativeView();
        // PDFKit's inner scroll view can consume wheel events before they
        // reach PDFView. Intercept zoom gestures before AppKit dispatches them.
        zoomEventMonitor_ = [NSEvent
            addLocalMonitorForEventsMatchingMask:NSEventMaskScrollWheel |
                                                 NSEventMaskMagnify |
                                                 NSEventMaskOtherMouseDown |
                                                 NSEventMaskOtherMouseDragged |
                                                 NSEventMaskOtherMouseUp
                                         handler:^NSEvent *(NSEvent *event) {
                                           return handleZoomEvent(event)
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
        // PDFKit registers as a file drop target by default. Let the host
        // receive those drops so they open tabs in the reader window.
        [view_ unregisterDraggedTypes];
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
          finishGestureZoom();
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
        view_.resizePreviewState = ^std::optional<ViewState> {
            if (!ready_ || applying_ || pending_ || !isVisible())
                return std::nullopt;
            return captureState();
        };
        view_.geometryChanged = ^{ scheduleUpdate(true); };
        view_.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [host_ addSubview:view_];
        view_.focusIntent = ^{
          finishGestureZoom();
          finishScroll();
          focusDocument();
        };
        observe(PDFViewPageChangedNotification, view_, false);
        observe(PDFViewScaleChangedNotification, view_, false);
        observe(PDFViewDocumentChangedNotification, view_, true);
        observe(PDFViewVisiblePagesChangedNotification, view_, false);
    }
    void removeNativeView() {
        clearGestureZoom();
        view_.linkIntent = nil;
        view_.geometryChanged = nil;
        view_.geometryWillChange = nil;
        view_.frameSizeChanged = nil;
        view_.resizePreviewState = nil;
        view_.focusIntent = nil;
        for (id token in observers_)
            [[NSNotificationCenter defaultCenter] removeObserver:token];
        finishScroll();
        observedClip_ = nil;
        clipObserver_ = nil;
        liveScrollStartObserver_ = nil;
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
        clearGestureZoom();
        [view_ finishResizePreview];
        finishScroll();
        ready_ = false;
        middleDragY_.reset();
        appliedAnchor_.reset();
        revision_ = std::move(revision);
        pending_ = ViewState{};
        [view_.pageLayers resetRasterSource];
        view_.invertPageColors = inverted_;
        [view_.pageLayers setInverted:inverted_];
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
        if (page && page.document == view_.document)
            rect = pageRect(view_, page);
        if (!NSPointInRect(inDocument, rect)) {
            page = nil;
            if (scrollClip_) {
                // PDFKit's nearest-page lookup can scan the whole document
                // when the reading position falls between two pages.
                PDFDocument *document = view_.document;
                const auto first = scrollFirst_ > 0 ? scrollFirst_ - 1 : 0;
                const auto last =
                    std::min(scrollLast_ + 1, document.pageCount - 1);
                double nearest = std::numeric_limits<double>::infinity();
                for (auto index = first; index <= last; ++index) {
                    PDFPage *candidate = [document pageAtIndex:index];
                    const auto bounds = pageRect(view_, candidate);
                    if (NSIsEmptyRect(bounds)) continue;
                    const auto dx =
                        inDocument.x - std::clamp(inDocument.x, NSMinX(bounds),
                                                  NSMaxX(bounds));
                    const auto dy =
                        inDocument.y - std::clamp(inDocument.y, NSMinY(bounds),
                                                  NSMaxY(bounds));
                    const auto distance = dx * dx + dy * dy;
                    if (distance >= nearest) continue;
                    page = candidate;
                    rect = bounds;
                    nearest = distance;
                    if (distance == 0) break;
                }
            }
            if (!page) {
                page = [view_ pageForPoint:inView nearest:YES];
                rect = pageRect(view_, page);
            }
            if (!page) return result;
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
        clearGestureZoom();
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
        finishScroll();
        PdfView::hideEvent(event);
    }

  private:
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
            finishScroll();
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
            ViewState state;
            state.zoom.mode = ZoomMode::Manual;
            zoomPreview_ = [[ResizePreview alloc] initWithPDFView:view_
                                                            state:state];
            if (zoomPreview_)
                [host_ addSubview:zoomPreview_
                       positioned:NSWindowAbove
                       relativeTo:view_];
        }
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
        [clip scrollToPoint:[clip constrainBoundsRect:bounds].origin];
        [view_.documentView.enclosingScrollView reflectScrolledClipView:clip];
        zoom_ = {ZoomMode::Manual, view_.scaleFactor};
        viewportSize_ = clip.bounds.size;
        geometryDirty_ = false;
        appliedAnchor_.reset();
        applying_ = false;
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
        if (wheel && !(event.modifierFlags & NSEventModifierFlagCommand)) {
            if (gestureZoom_ && gestureZoom_->input == ZoomInput::Wheel)
                finishGestureZoom();
            // External wheels do not reliably send
            // NSScrollViewWillStartLiveScroll before AppKit moves the clip.
            // Suppress PDFKit's visibility updates before dispatch. Otherwise
            // it schedules a full visibility pass that lands about a second
            // into the scroll and blocks the main thread for ~200 ms.
            if (canPrepareScroll() && !scrollClip_) {
                NSClipView *clip = clipView(view_);
                if (clip) beginScroll(clip.documentVisibleRect);
            }
            return false;
        }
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
                if (!middleDragY_)
                    queueGestureZoom(std::pow(1.2, steps), point,
                                     ZoomInput::Wheel);
            }
        } else {
            middleDragY_ = point.y;
            middleDragStart_ = point;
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
        for (id token :
             {clipObserver_, liveScrollStartObserver_, liveScrollObserver_}) {
            if (!token) continue;
            [NSNotificationCenter.defaultCenter removeObserver:token];
            [observers_ removeObject:token];
        }
        clipObserver_ = nil;
        liveScrollStartObserver_ = nil;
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
        liveScrollStartObserver_ = [center
            addObserverForName:NSScrollViewWillStartLiveScrollNotification
                        object:scroll
                         queue:nil
                    usingBlock:^(NSNotification *) {
                      // Pause visibility updates before AppKit moves
                      // the clip for the first event of the gesture.
                      if (canPrepareScroll() && !scrollClip_)
                          beginScroll(observedClip_.documentVisibleRect);
                    }];
        [observers_ addObject:liveScrollStartObserver_];
        liveScrollObserver_ =
            [center addObserverForName:NSScrollViewDidLiveScrollNotification
                                object:scroll
                                 queue:nil
                            usingBlock:^(NSNotification *) { liveScrolled(); }];
        [observers_ addObject:liveScrollObserver_];
    }
    void finishScroll() {
        scrollViewport_.reset();
        NSClipView *clip = scrollClip_;
        if (!clip) return;
        scrollClip_ = nil;
        scrollIdle_.stop();
        // AppKit sends a bounds change for movement since notifications were
        // paused, letting PDFKit catch up to the latest scroll position.
        clip.postsBoundsChangedNotifications = YES;
        [view_.pageLayers removeScrollPreviews];
    }
    NSRect scrollCoverage(NSRect papers, NSUInteger first,
                          NSUInteger last) const {
        PDFDocument *document = view_.document;
        NSView *documentView = view_.documentView;
        const bool flipped = documentView.isFlipped;
        double start = NSMinY(documentView.bounds);
        double end = NSMaxY(documentView.bounds);
        if (first > 0) {
            const auto previous =
                pageRect(view_, [document pageAtIndex:first - 1]);
            if (flipped)
                start = NSMaxY(previous);
            else
                end = NSMinY(previous);
        }
        if (last + 1 < document.pageCount) {
            const auto next = pageRect(view_, [document pageAtIndex:last + 1]);
            if (flipped)
                end = NSMinY(next);
            else
                start = NSMaxY(next);
        }
        // The gaps before and after the covered pages need no raster.
        if (start <= NSMinY(papers) && end >= NSMaxY(papers)) {
            papers.origin.y = start;
            papers.size.height = end - start;
        }
        return papers;
    }
    void updateScrollPosition(NSRect visible) {
        scrollViewport_ = visible;
        // Let the page indicator and outline catch up at handoff. Repainting
        // the Qt controls during a swipe delays the native viewport's frames.
        scrollIdle_.start();
    }
    bool canPrepareScroll() const {
        // Visibility checks scale with the number of pages in PDFKit's
        // continuous layout. Coalesce them only for very large documents.
        return ready_ && pageCount() >= largeDocumentPages && !applying_ &&
               !pending_ && !resizeState_ && isVisible() && observedClip_;
    }
    void liveScrolled() {
        if (!canPrepareScroll()) return;
        NSClipView *clip = observedClip_;
        const NSRect visible = clip.documentVisibleRect;
        const bool sameSize = scrollViewport_ &&
                              sameViewport(visible.size, scrollViewport_->size);
        // Ignore coordinate conversion noise in otherwise vertical swipes.
        const bool lateral =
            sameSize &&
            std::abs(visible.origin.x - scrollViewport_->origin.x) >= .00001;
        const double step =
            sameSize ? NSMinY(visible) - NSMinY(*scrollViewport_) : 0;
        if (step != 0)
            scrollTowardFirst_ = (step < 0) == view_.documentView.isFlipped;
        if (scrollClip_ == clip && sameSize) {
            if (!lateral && NSMinY(visible) >= NSMinY(scrollPages_) &&
                NSMaxY(visible) <= NSMaxY(scrollPages_)) {
                updateScrollPosition(visible);
                return;
            }
            if (extendScrollCoverage(visible, lateral)) return;
        }
        // Reconcile PDFKit once the viewport leaves prepared coverage.
        finishScroll();
        scrollViewport_ = visible;
        if (lateral || step != 0) beginScroll(visible);
    }
    bool extendScrollCoverage(NSRect visible, bool lateral) {
        PDFDocument *document = view_.document;
        const auto count = document.pageCount;
        const bool flipped = view_.documentView.isFlipped;
        // Find the first visible page even when a swipe skips past the
        // prefetched range. Let the worker render any missing pages.
        const auto start =
            firstPageAtTop(view_, flipped ? NSMinY(visible) : NSMaxY(visible));
        if (!start) return false;
        NSUInteger first = count;
        NSUInteger last = 0;
        NSRect papers = NSZeroRect;
        for (auto index = *start; index < count; ++index) {
            const NSRect rect = pageRect(view_, [document pageAtIndex:index]);
            if (NSIsEmptyRect(rect)) return false;
            if (flipped ? NSMinY(rect) >= NSMaxY(visible)
                        : NSMaxY(rect) <= NSMinY(visible))
                break;
            if (first == count) first = index;
            last = index;
            papers = NSUnionRect(papers, rect);
        }
        if (first == count) return false;
        const NSRect coverage = scrollCoverage(papers, first, last);
        if (NSMinY(visible) < NSMinY(coverage) ||
            NSMaxY(visible) > NSMaxY(coverage))
            return false;
        NativePageLayers *layers = view_.pageLayers;
        for (auto index = first; index <= last; ++index) {
            if (!lateral && index >= scrollFirst_ && index <= scrollLast_)
                continue;
            PDFPage *page = [document pageAtIndex:index];
            // Hand back to PDFKit for pages the preview worker cannot draw.
            if (!supportsScrollRaster(page)) return false;
            const NSRect rect = pageRect(view_, page);
            if (![layers showScrollPreview:index inRect:rect]) return false;
        }
        for (auto index = scrollFirst_; index <= scrollLast_; ++index) {
            if (index < first || index > last)
                [layers removeScrollPreviewAtIndex:index];
        }
        scrollFirst_ = first;
        scrollLast_ = last;
        scrollPages_ = coverage;
        [layers prefetch:revision_
                fromPage:first
                  toPage:last
             towardFirst:scrollTowardFirst_
              liveScroll:YES];
        updateScrollPosition(visible);
        return true;
    }
    void beginScroll(NSRect visible) {
        NSRect pages = NSZeroRect;
        PDFDocument *document = view_.document;
        NSUInteger first = document.pageCount;
        NSUInteger last = 0;
        for (PDFPage *page in pagesInViewport(view_, visible)) {
            const auto rect = pageRect(view_, page);
            if (NSIntersectsRect(rect, visible)) {
                pages = NSUnionRect(pages, rect);
                const auto index = [document indexForPage:page];
                first = std::min(first, index);
                last = std::max(last, index);
            }
        }
        if (NSIsEmptyRect(pages)) return;
        pages = scrollCoverage(pages, first, last);
        if (NSMinY(visible) < NSMinY(pages) || NSMaxY(visible) > NSMaxY(pages))
            return;
        scrollFirst_ = first;
        scrollLast_ = last;
        scrollPages_ = pages;
        scrollViewport_ = visible;
        NSClipView *clip = observedClip_;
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
            [view_.pageLayers watchLayer:view_.documentView.layer];
            if (pageCount() >= largeDocumentPages && !scrollClip_) {
                // The first live-scroll update may arrive without a start
                // notification. Compare it with the last settled viewport.
                scrollViewport_ = clip.documentVisibleRect;
                [view_.pageLayers prefetchNearVisiblePages:revision_
                                               towardFirst:scrollTowardFirst_];
            }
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
        NSRect rect = pageRect(view_, page);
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
    NSClipView *__weak observedClip_;
    mutable PDFPage *__weak anchorPage_;
    NSView *__weak chromeDocument_;
    NSSize viewportSize_ = NSZeroSize;
    id __strong clipObserver_;
    id __strong liveScrollStartObserver_;
    id __strong liveScrollObserver_;
    NSClipView *__weak scrollClip_;
    std::optional<NSRect> scrollViewport_;
    NSRect scrollPages_ = NSZeroRect;
    NSUInteger scrollFirst_ = 0;
    NSUInteger scrollLast_ = 0;
    bool scrollTowardFirst_ = false;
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
