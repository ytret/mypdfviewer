#include "page_raster.h"
#include "page_raster_source.h"
#include "platform/macos/view/pdf_support.h"
#include "preview_host.h"
#include "selection_highlight.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <utility>

#import <QuartzCore/QuartzCore.h>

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

// One mirrored search rectangle in page-relative coordinates. Keeping the
// current flag here lets one layer pass pick normal and current colors.
@interface PdfSearchRect : NSObject
@property(nonatomic) NSRect rect;
@property(nonatomic) BOOL current;
@property(nonatomic, strong) PDFSelection *selection;
@end

@implementation PdfSearchRect
@end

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
    NSMutableDictionary<NSNumber *, NSMutableArray<NSValue *> *>
        *_selectionRects;
    NSMutableDictionary<NSNumber *, NSArray<CALayer *> *> *_selectionLayers;
    NSMutableDictionary<NSNumber *, NSMutableArray<PdfSearchRect *> *>
        *_searchRects;
    NSMutableDictionary<NSNumber *, NSArray<CALayer *> *> *_searchLayers;
    BOOL _inverted;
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
        _selectionRects = [NSMutableDictionary new];
        _selectionLayers = [NSMutableDictionary new];
        _searchRects = [NSMutableDictionary new];
        _searchLayers = [NSMutableDictionary new];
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
    [self updateSearchLayers];
}
// Store each line separately so multiline selections do not fill the space
// between lines or columns. PDFView's conversion handles crop boxes and page
// rotation before normalizing into the preview's top-left page coordinates.
- (void)updateSelectionFromView:(PDFView *)view {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (NSArray<CALayer *> *layers in _selectionLayers.allValues)
        for (CALayer *layer in layers)
            [layer removeFromSuperlayer];
    [_selectionLayers removeAllObjects];
    [_selectionRects removeAllObjects];
    for (PDFSelection *line in view.currentSelection.selectionsByLine) {
        for (PDFPage *page in line.pages) {
            const NSRect paper =
                [view convertRect:[page boundsForBox:view.displayBox]
                         fromPage:page];
            const NSRect selected = NSIntersectionRect(
                paper, [view convertRect:[line boundsForPage:page]
                                fromPage:page]);
            if (NSIsEmptyRect(paper) || NSIsEmptyRect(selected)) continue;
            const NSRect normalized =
                NSMakeRect((NSMinX(selected) - NSMinX(paper)) / NSWidth(paper),
                           (view.isFlipped ? NSMinY(selected) - NSMinY(paper)
                                           : NSMaxY(paper) - NSMaxY(selected)) /
                               NSHeight(paper),
                           NSWidth(selected) / NSWidth(paper),
                           NSHeight(selected) / NSHeight(paper));
            NSNumber *index = @([view.document indexForPage:page]);
            if (!_selectionRects[index])
                _selectionRects[index] = [NSMutableArray new];
            [_selectionRects[index]
                addObject:[NSValue valueWithRect:normalized]];
        }
    }
    [self updateSelectionLayers];
    [self updateSearchLayers];
    [CATransaction commit];
}
- (void)updateSearchHighlightsFromView:(PDFView *)view
                            selections:(NSArray<PDFSelection *> *)selections
                               current:(PDFSelection *)current {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (NSArray<CALayer *> *layers in _searchLayers.allValues)
        for (CALayer *layer in layers)
            [layer removeFromSuperlayer];
    [_searchLayers removeAllObjects];
    [_searchRects removeAllObjects];
    for (PDFSelection *highlight in selections) {
        const BOOL isCurrent = highlight == current;

        for (PDFSelection *line in highlight.selectionsByLine) {
            for (PDFPage *page in line.pages) {
                const NSRect paper =
                    [view convertRect:[page boundsForBox:view.displayBox]
                             fromPage:page];
                const NSRect selected = NSIntersectionRect(
                    paper, [view convertRect:[line boundsForPage:page]
                                    fromPage:page]);

                if (NSIsEmptyRect(paper) || NSIsEmptyRect(selected)) continue;
                const NSRect normalized = NSMakeRect(
                    (NSMinX(selected) - NSMinX(paper)) / NSWidth(paper),
                    (view.isFlipped ? NSMinY(selected) - NSMinY(paper)
                                    : NSMaxY(paper) - NSMaxY(selected)) /
                        NSHeight(paper),
                    NSWidth(selected) / NSWidth(paper),
                    NSHeight(selected) / NSHeight(paper));
                NSNumber *index = @([view.document indexForPage:page]);

                if (!_searchRects[index])
                    _searchRects[index] = [NSMutableArray new];
                PdfSearchRect *item = [PdfSearchRect new];

                item.rect = normalized;
                item.current = isCurrent;
                item.selection = highlight;
                [_searchRects[index] addObject:item];
            }
        }
    }
    [self updateSearchLayers];
    [CATransaction commit];
}
- (void)setCurrentSearchHighlight:(PDFSelection *)current {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (NSMutableArray<PdfSearchRect *> *rects in _searchRects.allValues)
        for (PdfSearchRect *item in rects)
            item.current = item.selection == current;
    [self updateSearchLayers];
    [CATransaction commit];
}
- (void)updateSelectionLayers {
    for (NSNumber *index in _selectionLayers.allKeys) {
        if (_pages[index]) continue;
        for (CALayer *layer in _selectionLayers[index])
            [layer removeFromSuperlayer];
        [_selectionLayers removeObjectForKey:index];
    }
    NSAppearance *appearance = self.effectiveAppearance;

    [appearance performAsCurrentDrawingAppearance:^{
      // The page raster already contains the glyphs, so an opaque fill would
      // hide them. A blend mode reproduces PDFKit's highlight, which paints
      // below the text: multiply keeps glyphs dark on normal paper, screen
      // keeps them light on inverted paper. The native view resolves the same
      // color and blend, so both rendering modes look the same. Highlights stay
      // above sharp tiles as those arrive.
      NSColor *color = selectionHighlightColor(appearance, self->_inverted);
      NSString *blend = selectionHighlightBlend(self->_inverted);
      for (NSNumber *index in self->_pages) {
          NSArray<NSValue *> *rects = self->_selectionRects[index];
          if (!rects.count) continue;
          NSArray<CALayer *> *layers = self->_selectionLayers[index];
          if (!layers) {
              NSMutableArray<CALayer *> *created = [NSMutableArray new];
              for (NSUInteger i = 0; i < rects.count; ++i) {
                  CALayer *layer = [CALayer layer];
                  layer.zPosition = 2;
                  [self.layer addSublayer:layer];
                  [created addObject:layer];
              }
              self->_selectionLayers[index] = layers = created;
          }
          const CGRect page = self->_pages[index].frame;
          for (NSUInteger i = 0; i < rects.count; ++i) {
              const NSRect rect = rects[i].rectValue;
              layers[i].frame =
                  CGRectMake(page.origin.x + rect.origin.x * page.size.width,
                             page.origin.y + rect.origin.y * page.size.height,
                             rect.size.width * page.size.width,
                             rect.size.height * page.size.height);
              layers[i].backgroundColor = color.CGColor;
              layers[i].compositingFilter = blend;
          }
      }
    }];
}
- (void)updateSearchLayers {
    if (!_searchRects.count && !_searchLayers.count) return;
    for (NSNumber *index in _searchLayers.allKeys) {
        if (_pages[index]) continue;
        for (CALayer *layer in _searchLayers[index])
            [layer removeFromSuperlayer];
        [_searchLayers removeObjectForKey:index];
    }
    NSAppearance *appearance = self.effectiveAppearance;
    NSColor *normalColor = searchHighlightColor(NO, appearance);
    NSColor *currentColor = searchHighlightColor(YES, appearance);

    [appearance performAsCurrentDrawingAppearance:^{
      for (NSNumber *index in self->_pages) {
          NSArray<PdfSearchRect *> *rects = self->_searchRects[index];
          if (!rects.count) continue;
          NSArray<CALayer *> *layers = self->_searchLayers[index];
          if (layers.count != rects.count) {
              for (CALayer *layer in layers)
                  [layer removeFromSuperlayer];
              NSMutableArray<CALayer *> *created = [NSMutableArray new];
              for (NSUInteger i = 0; i < rects.count; ++i) {
                  CALayer *layer = [CALayer layer];
                  // Above page rasters, tiles, and selection highlights.
                  layer.name = @"SearchHighlight";
                  layer.zPosition = 3;
                  [self.layer addSublayer:layer];
                  [created addObject:layer];
              }
              self->_searchLayers[index] = created;
              layers = created;
          }
          const CGRect page = self->_pages[index].frame;
          for (NSUInteger i = 0; i < rects.count; ++i) {
              const NSRect rect = rects[i].rect;
              layers[i].frame =
                  CGRectMake(page.origin.x + rect.origin.x * page.size.width,
                             page.origin.y + rect.origin.y * page.size.height,
                             rect.size.width * page.size.width,
                             rect.size.height * page.size.height);
              layers[i].backgroundColor =
                  (rects[i].current ? currentColor : normalColor).CGColor;
          }
      }
    }];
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
    _inverted = inverted;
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
    [self updateSelectionLayers];
    [self updateSearchLayers];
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
