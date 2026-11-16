#include "pdf_support.h"
#include "platform/macos/rendering/page_raster.h"
#include "platform/macos/rendering/selection_highlight.h"
#include "read_only_pdf_view.h"

#include <algorithm>
#include <cmath>
#include <optional>
#include <utility>

#import <QuartzCore/QuartzCore.h>

@interface ReadOnlyPDFView ()
- (void)syncSearchHighlight;
@end

CGImageRef drawPageImage(ReadOnlyPDFView *view, PDFPage *page, NSSize size,
                         double &scale) CF_RETURNS_RETAINED {
    return drawPageImage(size, scale, view.window.colorSpace.CGColorSpace,
                         ^(CGContextRef context) {
                           [view drawPage:page toBitmapContext:context];
                         });
}

@implementation ReadOnlyPDFView {
    ResizePreview *_resizePreview;
    // PDFKit's scale-change notification rescans the annotations of every
    // created page view and asks visiblePages for each one. The getter walks
    // the document layout, so a 16,825-page manual spends hundreds of
    // milliseconds answering the same geometric question. A delayed pass
    // (_syncPageIndexToScrollView) repeats it after the setter returns. Keep
    // the answer for the current layout instead of the current stack: clip,
    // scale, document, and display settings identify it exactly.
    NSArray<PDFPage *> *_cachedVisiblePages;
    PDFDocument *__weak _cachedVisibleDocument;
    NSRect _cachedVisibleClipBounds;
    NSSize _cachedVisibleDocumentSize;
    double _cachedVisibleScale;
    PDFDisplayMode _cachedVisibleMode;
    PDFDisplayBox _cachedVisibleBox;
    PDFDisplayDirection _cachedVisibleDirection;
    BOOL _haveCachedVisiblePages;
    BOOL _countingScaleScans;
    NSUInteger _lastScaleVisiblePagesScans;
    double _lastScaleFactorSeconds;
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
    // PDFKit's own highlight cannot tint inverted paper, so the overlay draws
    // the visible one while the selection color is held blend-neutral.
    SelectionHighlightOverlay *_selectionHighlight;
    NSArray<PDFSelection *> *_searchSelections;
    PDFSelection *_searchCurrent;
    SearchHighlightOverlay *_searchHighlight;
    NSView *__weak _searchDocumentView;
    NSAppearance *_searchAppearance;
    BOOL _searchInverted;
}
- (void)invalidateVisiblePagesCache {
    _haveCachedVisiblePages = NO;
    _cachedVisiblePages = nil;
    _cachedVisibleDocument = nil;
}
- (void)setDocument:(PDFDocument *)document {
    [self invalidateVisiblePagesCache];
    [super setDocument:document];
}
- (NSArray<PDFPage *> *)visiblePages {
    PDFDocument *document = self.document;
    NSView *documentView = self.documentView;
    NSClipView *clip = documentView.enclosingScrollView.contentView;

    if (!document || !documentView || !clip) return [super visiblePages];
    const NSRect clipBounds = clip.bounds;
    const NSSize documentSize = documentView.bounds.size;
    const double scale = self.scaleFactor;
    const PDFDisplayMode mode = self.displayMode;
    const PDFDisplayBox box = self.displayBox;
    const PDFDisplayDirection direction = self.displayDirection;

    if (_haveCachedVisiblePages && _cachedVisibleDocument == document &&
        _cachedVisibleScale == scale && _cachedVisibleMode == mode &&
        _cachedVisibleBox == box && _cachedVisibleDirection == direction &&
        NSEqualRects(_cachedVisibleClipBounds, clipBounds) &&
        NSEqualSizes(_cachedVisibleDocumentSize, documentSize))
        return _cachedVisiblePages;
    if (_countingScaleScans) _lastScaleVisiblePagesScans += 1;
    NSArray<PDFPage *> *pages = [super visiblePages];

    _cachedVisiblePages = pages;
    _cachedVisibleDocument = document;
    _cachedVisibleClipBounds = clipBounds;
    _cachedVisibleDocumentSize = documentSize;
    _cachedVisibleScale = scale;
    _cachedVisibleMode = mode;
    _cachedVisibleBox = box;
    _cachedVisibleDirection = direction;
    _haveCachedVisiblePages = YES;

    return pages;
}
- (NSUInteger)lastScaleVisiblePagesScans {
    return _lastScaleVisiblePagesScans;
}
- (double)lastScaleFactorSeconds {
    return _lastScaleFactorSeconds;
}
- (void)setScaleFactor:(CGFloat)scaleFactor {
    const double start = NSProcessInfo.processInfo.systemUptime;
    _countingScaleScans = YES;
    _lastScaleVisiblePagesScans = 0;
    [super setScaleFactor:scaleFactor];
    _countingScaleScans = NO;
    _lastScaleFactorSeconds = NSProcessInfo.processInfo.systemUptime - start;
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
// PDFKit paints its own selection highlight with a multiply blend, which leaves
// inverted paper black and only tints the light glyphs. In that mode the
// selection color is held at white, the identity of that blend, so PDFKit
// paints nothing and the overlay paints the highlight instead. Normal paper
// keeps PDFKit's highlight untouched.
- (void)syncSelectionHighlight {
    const BOOL inverted = self.invertPageColors;
    PDFSelection *selection = self.currentSelection;
    NSColor *color = selection.color;
    const BOOL neutral = color && [color isEqualTo:NSColor.whiteColor];

    if (selection && neutral != inverted)
        selection.color = inverted ? NSColor.whiteColor : nil;

    if (!_selectionHighlight)
        _selectionHighlight = [SelectionHighlightOverlay new];
    [_selectionHighlight updateInView:self
                             inverted:inverted
                           appearance:self.effectiveAppearance];
}
- (void)invertPageColorsDidChange {
    [self syncSelectionHighlight];
    // The sync path calls this on every apply. Search rectangles live in
    // document coordinates, so they only need re-resolving when the page
    // polarity, appearance, or document view changed.
    if (_searchDocumentView == self.documentView &&
        _searchInverted == self.invertPageColors &&
        _searchAppearance == self.effectiveAppearance)
        return;
    [self syncSearchHighlight];
}
- (void)setSearchHighlights:(NSArray<PDFSelection *> *)selections
                    current:(PDFSelection *)current {
    _searchSelections = [selections copy];
    _searchCurrent = current;
    [self syncSearchHighlight];
}
- (void)setCurrentSearchHighlight:(PDFSelection *)current {
    _searchCurrent = current;
    [_searchHighlight setCurrent:current appearance:self.effectiveAppearance];
}
- (void)syncSearchHighlight {
    if (!_searchHighlight) _searchHighlight = [SearchHighlightOverlay new];
    _searchDocumentView = self.documentView;
    _searchAppearance = self.effectiveAppearance;
    _searchInverted = self.invertPageColors;
    [_searchHighlight updateInView:self
                        selections:_searchSelections ? _searchSelections : @[]
                           current:_searchCurrent
                          inverted:self.invertPageColors
                        appearance:self.effectiveAppearance];
}
- (void)setCurrentSelection:(PDFSelection *)selection {
    [super setCurrentSelection:selection];
    [self syncSelectionHighlight];
}
- (void)setCurrentSelection:(PDFSelection *)selection animate:(BOOL)animate {
    [super setCurrentSelection:selection animate:animate];
    [self syncSelectionHighlight];
}
- (void)clearSelection {
    [super clearSelection];
    [self syncSelectionHighlight];
}
- (void)selectionDidChange:(NSNotification *)notification {
    (void)notification;
    // Drags and PDFKit-internal selection changes bypass the setters above.
    [self syncSelectionHighlight];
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
- (NSRect)resizeHandoffFrameForPageAtIndex:(NSUInteger)index {
    if (![_resizeHandoffPreview isKindOfClass:ResizePreview.class])
        return NSZeroRect;
    ResizePreview *preview = (ResizePreview *)_resizeHandoffPreview;
    const NSRect frame = [preview frameForPageAtIndex:index];
    return NSIsEmptyRect(frame)
               ? NSZeroRect
               : [self.superview convertRect:frame fromView:preview];
}
- (void)completeResizeHandoff {
    [_resizeHandoffPreview removeFromSuperview];
    _resizeHandoffPreview = nil;
}
- (void)layoutDocumentView {
    [super layoutDocumentView];
    // An appearance change swaps the document to refresh PDFKit's tiles, which
    // replaces the view holding the page layers and the highlight with it.
    [self syncSelectionHighlight];
    [self syncSearchHighlight];
}
- (void)layout {
    [super layout];
    // PDFKit can materialize neighboring paper layers after the handoff.
    // Apply the appearance to those layers before they are composited too.
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    alignNativePageEdges(self.documentView.layer,
                         self.scaleFactor * self.window.backingScaleFactor,
                         self.invertPageColors);
    [CATransaction commit];
    // Zoom and layout changes move the page under the highlight, and PDFKit can
    // replace the view holding the page layers.
    [self syncSelectionHighlight];
    [self syncSearchHighlight];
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
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center removeObserver:self
                      name:NSWindowDidBecomeKeyNotification
                    object:nil];
    [center removeObserver:self
                      name:PDFViewSelectionChangedNotification
                    object:self];
    if (!self.window) return;
    self.window.acceptsMouseMovedEvents = YES;
    [center addObserver:self
               selector:@selector(pdfWindowDidBecomeKey:)
                   name:NSWindowDidBecomeKeyNotification
                 object:self.window];
    [center addObserver:self
               selector:@selector(selectionDidChange:)
                   name:PDFViewSelectionChangedNotification
                 object:self];
    [self scheduleCursorTracking];
}
- (void)pdfWindowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    [self scheduleCursorTracking];
}
- (void)scheduleCursorTracking {
    // CLI startup can embed the PDF view before AppKit finishes activating
    // and laying out the window. Rebuild tracking after that handoff, just as
    // returning to the app would, including for an already-key window.
    __weak ReadOnlyPDFView *weakSelf = self;
    NSWindow *window = self.window;
    dispatch_async(dispatch_get_main_queue(), ^{
      ReadOnlyPDFView *view = weakSelf;
      if (!view || view.window != window || !window.isKeyWindow) return;
      window.acceptsMouseMovedEvents = YES;
      [window enableCursorRects];
      [view updateTrackingAreas];
      [window invalidateCursorRectsForView:view];
      view->_haveHoverPoint = NO;
      const NSPoint point =
          [view convertPoint:window.mouseLocationOutsideOfEventStream
                    fromView:nil];
      if (NSPointInRect(point, view.visibleRect))
          [view setCursorForAreaOfInterest:
                    [view displayedAreaOfInterestAtPoint:point]];
    });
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
    (void)area;
    // PDFKit supplies an area from its frozen viewport. Both tools need the
    // area at the displayed offset, including updates after a selection click.
    [self refreshHoverArea];
}
- (void)setPreviewOffset:(preview::Point)preview {
    _previewOffset = preview;
    _havePreviewOffset = YES;
    [self refreshHoverArea];
}

// PDFKit re-tests its area of interest only when that area changes, which is
// no help when the page moves under a stationary pointer. Keep our own
// record of the pointer and re-test whenever the viewport changes.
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
        // PDFKit applies its default cursor from the cursor rectangles here,
        // which resets the text I-beam that it only sets from mouse moves.
        // Tool changes, activation, and zoom rebuild those rectangles, so ask
        // for the cursor of the area under the pointer instead.
        const NSPoint point = [self convertPoint:event.locationInWindow
                                        fromView:nil];
        [super setCursorForAreaOfInterest:
                   [self displayedAreaOfInterestAtPoint:point]];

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

    [self refreshHoverArea];
}
- (NSPoint)displayedViewPoint:(NSPoint)point {
    auto provider = self.nativeOffsetProvider;

    if (!_havePreviewOffset || !provider) return point;
    const preview::Point native = provider();
    // Document offsets grow downward; PDFView normally grows upward. Applying
    // the same sign would move the point against the page.
    return NSMakePoint(point.x + _previewOffset.x - native.x,
                       point.y + (self.isFlipped ? 1 : -1) *
                                     (_previewOffset.y - native.y));
}
// PDFKit hit-tests the frozen viewport, which may be showing a different part
// of the document than the preview surface on top of it. Shift the point by the
// difference between the two offsets so the answer describes what is visible.
- (PDFAreaOfInterest)displayedAreaOfInterestAtPoint:(NSPoint)point {
    return [self areaOfInterestForPoint:[self displayedViewPoint:point]];
}
// Preview handoffs move the page under a stationary pointer, and PDFKit only
// re-tests the area of interest when the mouse moves. Ask again once the native
// viewport has caught up so the cursor never describes where the page was.
- (void)refreshHoverArea {
    NSWindow *window = self.window;
    if (!window.isKeyWindow) return;
    const NSPoint livePoint =
        [self convertPoint:window.mouseLocationOutsideOfEventStream
                  fromView:nil];
    // A deferred viewport update must not reclaim another pane's cursor.
    if (!NSPointInRect(livePoint, self.visibleRect)) return;
    const NSPoint point = _haveHoverPoint ? _hoverPoint : livePoint;
    if (!NSPointInRect(point, self.visibleRect)) return;
    _hoverArea = [self displayedAreaOfInterestAtPoint:point];
    if (_pointerTool == PointerTool::Browse)
        [self updateBrowseCursor];
    else
        [super setCursorForAreaOfInterest:_hoverArea];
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
    [self rememberHoverPoint:event];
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

    if (self.consumedLink) return;
    // PDFKit ignores a press inside the current selection's bounds. Those
    // bounds cover the unselected remainder of a multiline selection's first
    // and last lines, so the reader cannot start a new selection there unless
    // the old one is gone. Shift-click still extends the existing selection.
    if (!(event.modifierFlags & NSEventModifierFlagShift)) {
        const NSPoint point = [self convertPoint:event.locationInWindow
                                        fromView:nil];
        PDFPage *page = [self pageForPoint:point nearest:NO];

        if (page && self.currentSelection &&
            NSPointInRect(point, [self convertRect:[self.currentSelection
                                                       boundsForPage:page]
                                          fromPage:page]))
            [self clearSelection];
    }
    [super mouseDown:event];
    // PDFKit tracks a text selection inside mouseDown until the button is
    // released, so a press on text returns here once the gesture is over. A
    // press on paper or a link returns at once; the release then arrives
    // through mouseUp instead.
    if (self.selectionEnded && !(NSEvent.pressedMouseButtons & 1))
        self.selectionEnded();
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
    [self rememberHoverPoint:event];
    if (_pointerTool == PointerTool::Browse) {
        [self panToEvent:event];
    } else if (!self.consumedLink)
        [super mouseDragged:event];
}
- (void)mouseUp:(NSEvent *)event {
    [self rememberHoverPoint:event];
    if (_pointerTool == PointerTool::Browse) {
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
        // The press followed a link instead of starting a selection.
        if (self.selectionEnded) self.selectionEnded();

        return;
    }
    [super mouseUp:event];
    // A press that PDFKit did not track (paper, margins) releases here.
    if (self.selectionEnded) self.selectionEnded();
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
