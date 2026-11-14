#include "pdf_readiness.h"

#include <algorithm>
#include <mutex>
#include <optional>
#include <utility>
#include <vector>

#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

namespace {

NSRect pageRectInDocument(PDFView *view, PDFPage *page) {
    if (!page) return NSZeroRect;
    const NSRect rect =
        [view convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                 fromPage:page];
    return [view.documentView convertRect:rect fromView:view];
}

// Mirrors the binary search the scroll path uses to find the first page whose
// top edge is at or after `top` in document coordinates.
std::optional<NSUInteger> firstPageAtTop(PDFView *view, double top) {
    PDFDocument *document = view.document;
    const bool flipped = view.documentView.isFlipped;
    NSUInteger lower = 0;
    NSUInteger upper = document.pageCount;

    while (lower < upper) {
        const auto middle = lower + (upper - lower) / 2;
        const NSRect rect =
            pageRectInDocument(view, [document pageAtIndex:middle]);
        if (NSIsEmptyRect(rect)) return std::nullopt;

        const bool before = flipped ? NSMaxY(rect) <= top : NSMinY(rect) >= top;
        if (before)
            lower = middle + 1;
        else
            upper = middle;
    }

    return lower;
}

std::vector<NSUInteger> pagesInViewport(PDFView *view) {
    std::vector<NSUInteger> pages;
    PDFDocument *document = view.document;
    NSView *documentView = view.documentView;
    NSClipView *clip = documentView.enclosingScrollView.contentView;
    if (!document || !documentView || !clip) return pages;

    const NSRect visible = clip.documentVisibleRect;
    if (NSIsEmptyRect(visible)) return pages;

    const bool flipped = documentView.isFlipped;
    const auto start =
        firstPageAtTop(view, flipped ? NSMinY(visible) : NSMaxY(visible));
    if (!start) return pages;

    for (auto index = *start; index < document.pageCount; ++index) {
        const NSRect rect =
            pageRectInDocument(view, [document pageAtIndex:index]);
        if (NSIsEmptyRect(rect)) break;

        if (flipped ? NSMinY(rect) >= NSMaxY(visible)
                    : NSMaxY(rect) <= NSMinY(visible))
            break;
        if (NSIntersectsRect(rect, visible)) pages.push_back(index);
    }

    return pages;
}

// True when the layer or any nearby descendant holds drawable image contents.
// PDFKit puts tiles either in the page layer or in child layers.
bool layerOrDescendantsHaveContents(CALayer *layer, int depth) {
    if (!layer || layer.hidden) return false;
    if (layer.contents) return true;
    if (depth <= 0) return false;

    for (CALayer *child in layer.sublayers)
        if (layerOrDescendantsHaveContents(child, depth - 1)) return true;

    return false;
}

CALayer *pageLayerAt(PDFView *view, NSRect pageRect) {
    NSView *document = view.documentView;
    CALayer *root = document.layer;

    // PDFKit snaps page layers to screen pixels. A fixed tolerance in
    // document coordinates becomes smaller than that rounding at low zoom.
    const CGFloat backing =
        std::max(CGFloat(1), view.window.backingScaleFactor);
    const CGFloat tolerance = 1 / backing;
    pageRect = [view convertRect:pageRect fromView:document];

    for (CALayer *layer in root.sublayers) {
        const NSRect rect = [view convertRect:[root convertRect:layer.bounds
                                                      fromLayer:layer]
                                     fromView:document];
        if (std::abs(rect.origin.x - pageRect.origin.x) > tolerance ||
            std::abs(rect.origin.y - pageRect.origin.y) > tolerance ||
            std::abs(rect.size.width - pageRect.size.width) > tolerance ||
            std::abs(rect.size.height - pageRect.size.height) > tolerance)
            continue;

        return layer;
    }

    return nil;
}

} // namespace

NSString *PdfReadinessSignalName(PdfReadinessSignal signal) {
    switch (signal) {
    case PdfReadinessSignalPageContents:
        return @"pageContents";
    case PdfReadinessSignalTileDrawn:
        return @"tileDrawn";
    case PdfReadinessSignalVisiblePages:
        return @"visiblePages";
    case PdfReadinessSignalDrawablePages:
        return @"drawablePages";
    case PdfReadinessSignalCount:
        break;
    }

    return @"unknown";
}

@implementation PdfReadinessProbe {
    __weak PDFView *_view;
    std::mutex _drawLock;
    // Page pointer and CACurrentMediaTime() of each completed tile draw.
    std::vector<std::pair<const void *, double>> _draws;
    double _resetTime;
}

+ (instancetype)probeWithView:(PDFView *)view {
    NSAssert(NSThread.isMainThread, @"Main thread required");
    if (![view respondsToSelector:@selector(setPageTileDrawn:)]) return nil;
    static char probeKey;
    PdfReadinessProbe *probe = objc_getAssociatedObject(view, &probeKey);
    if (!probe) {
        probe = [[PdfReadinessProbe alloc] initWithView:view];
        objc_setAssociatedObject(view, &probeKey, probe,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return probe;
}

- (instancetype)initWithView:(PDFView *)view {
    if ((self = [super init])) {
        _view = view;
        _resetTime = -1;
        __weak PdfReadinessProbe *weakSelf = self;
        [(id<PdfTileDrawReporting>)view
            setPageTileDrawn:^(PDFPage *page) { [weakSelf recordDraw:page]; }];
    }
    return self;
}

- (void)dealloc {
    [(id<PdfTileDrawReporting>)_view setPageTileDrawn:nil];
}

- (BOOL)reportsTileDraws {
    return [self->_view respondsToSelector:@selector(pageTileDrawn)];
}

- (void)recordDraw:(PDFPage *)page {
    if (!page) return;
    const void *key = (__bridge const void *)page;
    const double now = CACurrentMediaTime();
    std::lock_guard lock(_drawLock);
    _draws.emplace_back(key, now);
    // The probe only serves bounded experiments.
    if (_draws.size() > 8192)
        _draws.erase(_draws.begin(), _draws.begin() + 4096);
}

- (void)resetAtCurrentViewport {
    {
        std::lock_guard lock(_drawLock);
        _draws.clear();
    }
    _resetTime = CACurrentMediaTime();
}

- (double)secondsSinceReset {
    if (_resetTime < 0) return -1;
    return CACurrentMediaTime() - _resetTime;
}

- (NSArray<NSNumber *> *)visiblePageIndexes {
    PDFView *view = _view;
    if (!view) return @[];
    NSMutableArray<NSNumber *> *indexes = [NSMutableArray array];
    for (NSUInteger index : pagesInViewport(view))
        [indexes addObject:@(index)];
    return indexes;
}

- (BOOL)wasDrawnSinceReset:(PDFPage *)page {
    if (_resetTime < 0) return NO;
    const void *key = (__bridge const void *)page;
    std::lock_guard lock(_drawLock);
    return std::any_of(_draws.begin(), _draws.end(), [&](const auto &draw) {
        return draw.first == key && draw.second >= _resetTime;
    });
}

- (NSRect)displayRectForPage:(PDFPage *)page {
    PDFView *view = _view;
    const NSRect rect = pageRectInDocument(view, page);
    CALayer *layer = pageLayerAt(view, rect);
    if (!layer) return NSZeroRect;
    return [view.layer convertRect:layer.bounds fromLayer:layer];
}

- (void)translateDisplayedPage:(PDFPage *)page by:(CGPoint)delta {
    PDFView *view = _view;
    if (!view || !page) return;
    const NSRect rect = pageRectInDocument(view, page);
    CALayer *layer = pageLayerAt(view, rect);
    CALayer *parent = layer.superlayer;
    if (!layer || !parent) return;
    if (!std::isfinite(delta.x) || !std::isfinite(delta.y) ||
        (std::abs(delta.x) < 1e-6 && std::abs(delta.y) < 1e-6))
        return;

    // Convert the displacement from PDFView layer space into the page
    // layer's parent space, then move only the native page. Changing the
    // PDFView frame here would also move input and the clip viewport.
    const CGPoint base = [parent convertPoint:CGPointZero fromLayer:view.layer];
    const CGPoint moved = [parent convertPoint:delta fromLayer:view.layer];
    const CGPoint local = CGPointMake(moved.x - base.x, moved.y - base.y);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CGRect frame = layer.frame;
    frame.origin.x += local.x;
    frame.origin.y += local.y;
    layer.frame = frame;
    [CATransaction commit];
}

- (BOOL)isReadyForSignal:(PdfReadinessSignal)signal {
    PDFView *view = _view;
    if (!view || !view.document) return NO;
    const auto indexes = pagesInViewport(view);
    if (indexes.empty()) return NO;
    switch (signal) {
    case PdfReadinessSignalVisiblePages: {
        NSArray<PDFPage *> *visible = view.visiblePages;
        for (NSUInteger index : indexes)
            if (![visible containsObject:[view.document pageAtIndex:index]])
                return NO;
        return YES;
    }
    case PdfReadinessSignalTileDrawn: {
        for (NSUInteger index : indexes)
            if (![self wasDrawnSinceReset:[view.document pageAtIndex:index]])
                return NO;
        return YES;
    }
    case PdfReadinessSignalPageContents:
    case PdfReadinessSignalDrawablePages: {
        CALayer *root = view.documentView.layer;
        if (!root) return NO;
        for (NSUInteger index : indexes) {
            PDFPage *page = [view.document pageAtIndex:index];
            if (signal == PdfReadinessSignalDrawablePages &&
                [self wasDrawnSinceReset:page])
                continue;
            const NSRect rect = pageRectInDocument(view, page);
            if (NSIsEmptyRect(rect)) return NO;
            CALayer *layer = pageLayerAt(view, rect);
            if (!layer || !layerOrDescendantsHaveContents(layer, 4)) return NO;
        }
        return YES;
    }
    case PdfReadinessSignalCount:
        break;
    }
    return NO;
}

@end
