#pragma once

#include "pdf_readiness.h"
#include "pdf_view.h"
#include "platform/macos/rendering/preview_host.h"
#include "platform/macos/rendering/resize_preview.h"

#import <AppKit/AppKit.h>
#import <PDFKit/PDFKit.h>

#include <optional>

// Block signatures stay nullable wherever PDFKit may call them without a value.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"

@interface ReadOnlyPDFView : PDFView <PdfTileDrawReporting>
@property(nonatomic, copy, nullable) PdfTileDrawBlock pageTileDrawn;
@property(nonatomic, copy) void (^linkIntent)
    (PDFDestination *, NSEventModifierFlags);
@property(nonatomic, copy) void (^geometryChanged)(void);
@property(nonatomic, copy) void (^geometryWillChange)(void);
@property(nonatomic, copy) void (^frameSizeChanged)(void);
@property(nonatomic, copy) std::optional<ViewState> (^resizePreviewState)(void);
@property(nonatomic, copy) std::optional<Anchor> (^currentAnchor)(void);
// Actual displayed page bounds in this view's coordinates, not PDFKit's
// logical page rect (which can carry a different fractional pixel phase).
@property(nonatomic, copy) NSRect (^displayedPageFrame)(NSUInteger);
@property(nonatomic, copy) void (^focusIntent)(void);
@property(nonatomic) BOOL consumedLink;
@property(nonatomic, weak) NSScrollView *scrollSurface;
@property(nonatomic, copy) void (^scrollIntent)(void);
@property(nonatomic, copy) BOOL (^interactionReady)(void);
@property(nonatomic, copy) BOOL (^interactionSettled)(void);
// No queued navigation, sync, or handoff still owns the native surface. A
// caller that moves the clip itself must not race their deferred layout.
@property(nonatomic, copy) BOOL (^nativeSettled)(void);
// The reader stopped scrolling and the preview holds the final offset. No
// handoff runs until a new request, so input may safely target this surface.
@property(nonatomic, copy) BOOL (^previewsIdle)(void);
@property(nonatomic, copy) void (^deferredClickIntent)(NSEvent *, NSEvent *);
// Main-thread duration of one composed interactive zoom frame. A pinch must
// stay inside a display interval; tests measure the 120 Hz budget through it.
@property(nonatomic, copy) void (^zoomFrameComposed)(double seconds);
// PDFKit layout scans performed by the last scale set. A scale change that
// rescans annotations reads the cached visible pages once, not once per
// annotation; tests assert this directly instead of timing the layout.
@property(nonatomic, readonly) NSUInteger lastScaleVisiblePagesScans;
// Main-thread time spent in the last scale set, including PDFKit's scroll
// layout and the annotation pass. Diagnostic only.
@property(nonatomic, readonly) double lastScaleFactorSeconds;
// A Select Text press has finished: PDFKit's tracking loop has consumed the
// release, or the view dispatched a release that never started one.
@property(nonatomic, copy) void (^selectionEnded)(void);
@property(atomic) BOOL invertPageColors;
// Re-resolves the selection highlight after the page polarity changed.
- (void)invertPageColorsDidChange;
// Full-text search matches, owned by the adapter. All matches are tinted; the
// current one is stronger. Removed by passing an empty array.
- (void)setSearchHighlights:(NSArray<PDFSelection *> *)selections
                    current:(PDFSelection *)current;
- (void)setCurrentSearchHighlight:(PDFSelection *)current;
- (void)drawPage:(PDFPage *)page toBitmapContext:(CGContextRef)context;
- (BOOL)usesBrowseTool;
- (void)setPointerTool:(PointerTool)tool;
- (void)cancelPan;
- (void)refreshHoverArea;
- (void)setPreviewOffset:(preview::Point)preview;
// Live position of the frozen native viewport in document coordinates.
@property(nonatomic, copy) preview::Point (^nativeOffsetProvider)(void);
// Maps a point in view coordinates to the place in the frozen layout holding
// the same document content, so page lookups describe what is on screen.
- (NSPoint)displayedViewPoint:(NSPoint)point;
- (void)setPaneResizeActive:(BOOL)active;
- (void)finishResizePreview;
- (NSRect)resizeHandoffFrameForPageAtIndex:(NSUInteger)index;
- (void)completeResizeHandoff;
- (void)holdPreviewForHandoff:(NSView *)preview;
@end

// Renders one page through the view's tile-drawing path at the current window
// color profile. Retained.
CGImageRef drawPageImage(ReadOnlyPDFView *view, PDFPage *page, NSSize size,
                         double &scale) CF_RETURNS_RETAINED;

#pragma clang diagnostic pop
