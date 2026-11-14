#pragma once

#import <Foundation/Foundation.h>
#import <PDFKit/PDFKit.h>

NS_ASSUME_NONNULL_BEGIN

// Validation instrumentation for choosing PDFKit's handoff readiness signal.
// See docs/architecture/macos/scrolling.md. Production handoffs use the
// drawable-pages signal; adapter tests compare the candidate signals.
//
// PDFKit draws tiles for any thread. A view that reports tile draws calls the
// block from its -drawPage:toContext: override, after the page was drawn.

typedef void (^PdfTileDrawBlock)(PDFPage *page);

@protocol PdfTileDrawReporting <NSObject>
@property(nonatomic, copy, nullable) PdfTileDrawBlock pageTileDrawn;
@end

// Candidate evidence that PDFView is drawable at its current clip origin.
typedef NS_ENUM(NSInteger, PdfReadinessSignal) {
    // PDFKit's own page layers for the viewport hold image contents, either
    // tiles or a temporary page image. Inspects PDFKit's private layer tree
    // once per evaluation; installs no observers.
    PdfReadinessSignalPageContents = 0,
    // Every geometrically visible page was drawn through
    // -[PDFView drawPage:toContext:] since the last reset.
    PdfReadinessSignalTileDrawn,
    // PDFKit's visiblePages reports every geometrically visible page.
    PdfReadinessSignalVisiblePages,
    // Each viewport page has retained image contents or completed a tile draw
    // since reset. PDFKit can render tiles without exposing layer.contents.
    PdfReadinessSignalDrawablePages,
    PdfReadinessSignalCount,
};

/// Candidate name: "pageContents", "tileDrawn", "visiblePages",
/// "drawablePages".
NSString *PdfReadinessSignalName(PdfReadinessSignal signal);
@interface PdfReadinessProbe : NSObject

/// Returns nil when the view does not report tile draws, which is the case
/// for a plain PDFView. Reuses one probe per view so diagnostic callers share
/// the active viewport attempt without replacing its draw callback.
+ (nullable instancetype)probeWithView:(PDFView *)view;

@property(nonatomic, readonly) BOOL reportsTileDraws;

/// Starts a new target. Call on the main thread before writing its clip origin
/// so synchronous draws count too. Keep evidence on a retry of that target.
- (void)resetAtCurrentViewport;

/// Page indexes whose crop-box rect intersects the current viewport, in
/// document order.
- (NSArray<NSNumber *> *)visiblePageIndexes;

/// Actual page-layer bounds in PDFView's layer coordinates, including
/// PDFKit's pixel alignment. Returns NSZeroRect when unavailable.
- (NSRect)displayRectForPage:(PDFPage *)page;

/// Move PDFKit's page layer by a vector in PDFView's layer coordinates.
/// Used once at a handoff, after PDFKit's deferred layout has run, so the
/// revealed page matches the composed preview without a one-pixel jump.
- (void)translateDisplayedPage:(PDFPage *)page by:(CGPoint)delta;

/// Evaluates one candidate signal against the current view state. Main thread
/// only. Returns NO when the viewport cannot be measured.
- (BOOL)isReadyForSignal:(PdfReadinessSignal)signal;

/// Seconds since reset, or -1 before the first reset.
- (double)secondsSinceReset;

@end

NS_ASSUME_NONNULL_END
