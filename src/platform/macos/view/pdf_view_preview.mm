#include "mac_pdf_view.h"

#include "documents/file_snapshot.h"
#include "pdf_support.h"
#include "platform/macos/document/read_only_pdf_document.h"
#include "platform/macos/rendering/page_raster.h"

#include <QApplication>
#include <QFileInfo>
#include <QShowEvent>
#include <QStyleHints>
#include <QThread>
#include <QVBoxLayout>
#include <QWindow>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <limits>
#include <memory>
#include <utility>

#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>

double MacPdfView::now() const { return clock_.elapsed(); }

preview::Size MacPdfView::viewport() const {
    const auto size = overlay_.contentView.bounds.size;

    return {size.width, size.height};
}

double MacPdfView::nativeFactor() const {
    return NSWidth([view_ convertRect:view_.documentView.bounds
                             fromView:view_.documentView]) /
           NSWidth(view_.documentView.bounds);
}

preview::Point MacPdfView::documentPadding() const {
    const auto v = viewport();

    return {std::max(0.0, (v.width - NSWidth(view_.documentView.bounds) *
                                         nativeFactor()) /
                              2),
            std::max(0.0, (v.height - NSHeight(view_.documentView.bounds) *
                                          nativeFactor()) /
                              2)};
}

NSSize MacPdfView::contentSize() const {
    const auto v = viewport();

    return NSMakeSize(
        std::max(v.width, NSWidth(view_.documentView.bounds) * nativeFactor()),
        std::max(v.height,
                 NSHeight(view_.documentView.bounds) * nativeFactor()));
}

preview::Point MacPdfView::nativeOffset() const {
    NSClipView *clip = clipView(view_);
    auto p = preview::fromNative({clip.bounds.origin.x, clip.bounds.origin.y},
                                 NSHeight(view_.documentView.bounds),
                                 NSHeight(clip.bounds),
                                 view_.documentView.isFlipped);

    return {p.x * nativeFactor() + documentPadding().x,
            p.y * nativeFactor() + documentPadding().y};
}

void MacPdfView::observeClip() {
    NSScrollView *native = view_.documentView.enclosingScrollView;

    // PDFKit resets hasVerticalScroller during its own layout. Disable the
    // controls themselves and use overlay style so they reserve no inset.
    native.scrollerStyle = NSScrollerStyleOverlay;
    native.verticalScroller.alphaValue = 0;
    native.horizontalScroller.alphaValue = 0;
    native.verticalScroller.enabled = NO;
    native.horizontalScroller.enabled = NO;
    // Native page alignment translates PDFView by backing pixels. Its inner
    // clip must not translate the visible pane edge with it; the fixed host
    // clips both PDFKit and previews at the same boundary.
    native.contentView.clipsToBounds = NO;
    native.contentView.layer.masksToBounds = NO;
}

void MacPdfView::refreshPreview() {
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
    [preview_ updateOffset:session_.offset()
                  viewport:viewport()
                     scale:view_.scaleFactor * view_.window.backingScaleFactor
                colorSpace:(view_.window.colorSpace
                                ? view_.window.colorSpace
                                : NSColorSpace.sRGBColorSpace)inverted:inverted_
                generation:session_.generation()
               towardFirst:towardFirst_];
}

void MacPdfView::beginInput() {
    if (!geometry_ || applying_ || !ready_) return;
    // A composed jump owns the scale PDFKit has not laid out yet; scrolling
    // continues from that layout, so apply it before the session moves.
    if (previewZoomPending_) finishGestureZoom();

    // The press turned into a pan or a scroll; the gesture owns the handoff.
    clickWatch_.stop();
    watchedClick_ = nil;
    queuedClick_ = queuedRelease_ = nil;
    syncTimer_.stop();
    // A new gesture owns the position. A handoff captured at the old offset
    // would reveal the native page where the previous gesture stopped.
    cancelHandoff();
    session_.input(session_.offset(), now());

    // Every caller applies the new offset right after this; refreshing the
    // old one here only doubled the layer work (and every other frame
    // requested a second crop at the stale offset).
    if (preview_) preview_.hidden = !session_.previewsVisible();
    scrollIdle_.start();
}

void MacPdfView::overlayMoved() {
    if (updatingOverlay_ || applying_ || !geometry_ || !ready_) return;
    if (middleDragY_ || gestureZoom_) {
        // AppKit can finish an animated wheel step after zoom takes over.
        // Keep both the clip and the zoom anchor at the takeover position.
        setLogicalOffset(session_.offset());

        return;
    }
    auto origin = overlay_.contentView.bounds.origin;
    const auto next = geometry_->clamp({origin.x, origin.y}, viewport());
    const int previousPage = captureState().anchor.page;
    towardFirst_ = next.y < session_.offset().y;
    beginInput();
    session_.input(next, now());
    refreshPreview();
    scrollIdle_.start();
    // Reading controls follow the logical viewport during input and momentum.
    // Keep per-pixel movement quiet; the idle tick still checkpoints the final
    // position even when scrolling stays on the same page.
    if (captureState().anchor.page != previousPage) emit stateChanged();
}

void MacPdfView::setLogicalOffset(preview::Point p) {
    updatingOverlay_ = true;
    [overlay_.contentView scrollToPoint:NSMakePoint(p.x, p.y)];
    [overlay_ reflectScrolledClipView:overlay_.contentView];
    updatingOverlay_ = false;
}

void MacPdfView::rebuildSurface() {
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
    [preview_ updateSelectionFromView:view_];
    syncSearchHighlights();
    updateNativeAppearance();
    refreshPreview();
    demandSync();
}

void MacPdfView::moveNative(preview::Point p, bool retry) {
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
    native = preview::aligned(native,
                              view_.window.backingScaleFactor * nativeFactor());
    expectedOrigin_ =
        [clip constrainBoundsRect:NSMakeRect(native.x, native.y,
                                             NSWidth(clip.bounds),
                                             NSHeight(clip.bounds))]
            .origin;
    expectedDocument_ = view_.document;
    expectedScale_ = view_.scaleFactor;

    applying_ = true;
    // Keep late draws from the first attempt when retrying the same target.
    // Reset before scrolling so synchronous draws also belong to the attempt.
    if (!retry) [probe_ resetAtCurrentViewport];
    [clip scrollToPoint:expectedOrigin_];
    [clip.enclosingScrollView reflectScrolledClipView:clip];
    applying_ = false;

    alignmentAttempts_ = 0;
}

bool MacPdfView::beginSelectionFromPreview() {
    if (!geometry_ || applying_ || pending_ || gestureZoom_ || resizeState_)
        return false;
    [overlay_ stopMomentum];
    // A sync in flight has already moved the native viewport to the session
    // offset and is only waiting for drawable pages, which the preview covers.
    // Moving it again would reset that evidence and delay the handoff.
    if (session_.state() == preview::State::PreviewIdle)
        moveNative(session_.offset(), false);
    // Hit tests read the displayed offset, which is the native one again.
    [view_ setPreviewOffset:session_.offset()];
    [view_ refreshHoverArea];
    selectionFromPreview_ = true;

    return true;
}

void MacPdfView::finishSelectionFromPreview() {
    if (!std::exchange(selectionFromPreview_, false)) return;
    // The gesture may already have handed the surface back (a click that
    // finished before its sync), and a demand in flight keeps its own target.
    demandSync();
}

bool MacPdfView::nativeTargetHeld() const {
    NSClipView *clip = clipView(view_);

    return clip && view_.document == expectedDocument_ &&
           view_.scaleFactor == expectedScale_ &&
           std::abs(clip.bounds.origin.x - expectedOrigin_.x) < .001 &&
           std::abs(clip.bounds.origin.y - expectedOrigin_.y) < .001;
}

bool MacPdfView::nativeReady() {
    const bool ready =
        nativeTargetHeld() &&
        [probe_ isReadyForSignal:PdfReadinessSignalDrawablePages];
    if (!ready) return false;

    NSRect expected = NSZeroRect, displayed = NSZeroRect;
    double largestArea = 0;
    for (unsigned index : geometry_->visible(session_.offset(), viewport())) {
        const NSRect composed = [view_ resizeHandoffFrameForPageAtIndex:index];
        const NSRect frame = NSIsEmptyRect(composed)
                                 ? [preview_ frameForPageAtIndex:index]
                                 : [preview_ convertRect:composed
                                                fromView:host_];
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

    const NSRect actual = [preview_.layer convertRect:displayed
                                            fromLayer:view_.layer];
    const double backing = view_.window.backingScaleFactor;
    const auto delta = preview::aligned({expected.origin.x - actual.origin.x,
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

void MacPdfView::completeSync(bool ok) {
    syncTimer_.stop();

    if (!ok) {
        [preview_ setHandoffFailed:YES];
        queuedClick_ = queuedRelease_ = nil;
        qWarning("PDFKit could not draw the requested viewport after retry");

        return;
    }
    // An interactive zoom owns the surface until it commits. Its own sync
    // starts the handoff, so a stale completion must not finalize over it.
    if (gestureZoom_ || handoffPending_) return;
    handoffPending_ = true;
    finishHandoff();
}

void MacPdfView::finishHandoff() {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    // Capture the composed page phase before the cover is removed. PDFKit's
    // final page layout is triggered by removing that cover, so the page is
    // placed back on this phase after the layout has run.
    NSRect expected = NSZeroRect;
    unsigned targetIndex = 0;
    double largestArea = 0;
    for (unsigned index : geometry_->visible(session_.offset(), viewport())) {
        PDFPage *page = [view_.document pageAtIndex:index];
        const NSRect composed = [view_ resizeHandoffFrameForPageAtIndex:index];
        const NSRect frame = NSIsEmptyRect(composed)
                                 ? [preview_ frameForPageAtIndex:index]
                                 : [preview_ convertRect:composed
                                                fromView:host_];
        const NSRect visible = NSIntersectionRect(frame, preview_.bounds);
        const double area = NSWidth(visible) * NSHeight(visible);
        if (area <= largestArea) continue;
        if (NSIsEmptyRect([probe_ displayRectForPage:page])) continue;
        targetIndex = index;
        expected = frame;
        largestArea = area;
    }
    handoffPageIndex_ = targetIndex;
    handoffExpected_ = expected;
    handoffHasTarget_ = !NSIsEmptyRect(expected);
    // Remove the composed cover but leave the demand preview above PDFKit.
    // AppKit runs the deferred native layout now, while the screen still shows
    // the preview, instead of after the native pages become visible.
    [view_ completeResizeHandoff];
    [CATransaction commit];

    QTimer::singleShot(250, this, [this] {
        if (handoffPending_) finishNativeHandoff();
    });
}

void MacPdfView::cancelHandoff() {
    if (!std::exchange(handoffPending_, false)) return;
    handoffHasTarget_ = false;
    // Keep the demand preview in place. The settle tick starts a new sync and
    // captures a fresh handoff for the current offset.
    [view_ completeResizeHandoff];
}

void MacPdfView::finishNativeHandoff() {
    if (!std::exchange(handoffPending_, false)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    // The target frames were measured for the sync that started this handoff.
    // If PDFKit no longer shows that target, they place the target page at
    // another offset, and the delta below would translate the whole native
    // surface by up to a page. Leave the alignment to the next sync, whose own
    // handoff captures fresh frames.
    if (handoffHasTarget_ && nativeTargetHeld() &&
        handoffPageIndex_ < view_.document.pageCount) {
        PDFPage *page = [view_.document pageAtIndex:handoffPageIndex_];
        const NSRect displayed = [probe_ displayRectForPage:page];
        const NSRect actual = [preview_.layer convertRect:displayed
                                                fromLayer:view_.layer];
        const double backing = view_.window.backingScaleFactor;
        const auto delta =
            preview::aligned({handoffExpected_.origin.x - actual.origin.x,
                              handoffExpected_.origin.y - actual.origin.y},
                             backing);
        // Move PDFKit's own view, not the page layer. PDFKit owns the layer
        // frames; shifting one directly leaves it misplaced in the next
        // wheel-driven layout.
        NSPoint origin = view_.frame.origin;
        origin.x += delta.x;
        origin.y += host_.isFlipped ? delta.y : -delta.y;
        [view_ setFrameOrigin:origin];
    }
    alignNativePageEdges(view_.documentView.layer,
                         view_.scaleFactor * view_.window.backingScaleFactor,
                         inverted_);
    preview_.hidden = YES;
    // With the previews gone the native viewport is what the reader sees,
    // so the hit-test offset must collapse to zero.
    [view_ setPreviewOffset:session_.offset()];
    observeClip();
    [CATransaction commit];
    handoffHasTarget_ = false;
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

void MacPdfView::demandSync(DemandCause cause) {
    if (!geometry_ || !revision_ || !view_ || !sync_) return;
    if (handoffPending_ && cause == DemandCause::Reader) finishNativeHandoff();
    // An interactive zoom holds the surface, and the takeover position, until
    // it commits. A handoff underneath it would move PDFKit's layout while the
    // gesture still resolves page coordinates against it, and would replace
    // the surface the reader is zooming. The commit demands its own sync.
    if (gestureZoom_) {
        pendingDemand_ = pendingDemand_ || cause == DemandCause::Reader;

        return;
    }
    // A handoff started while the reader is still scrolling replaces the sharp
    // surface under the pointer. Reader requests wait for the settle tick that
    // already owns this transition; layout noise during a gesture is dropped.
    if (session_.state() == preview::State::Scrolling ||
        session_.state() == preview::State::Settling) {
        [overlay_ stopMomentum];
        pendingDemand_ = cause == DemandCause::Reader;
        if (pendingDemand_ && !scrollIdle_.isActive()) scrollIdle_.start();

        return;
    }
    [overlay_ stopMomentum];
    // PDFKit announcing a layout change is not a reader action. While the
    // preview is up it already covers this offset, and the next real demand
    // recaptures the geometry anyway.
    if (cause == DemandCause::Layout &&
        session_.state() != preview::State::Syncing)
        return;
    scrollIdle_.stop();
    pendingDemand_ = false;

    if (session_.state() == preview::State::Settled) return;
    [preview_ setHandoffFailed:NO];
    refreshPreview();

    if (sync_->demand(now())) syncTimer_.start();
}

void MacPdfView::updateNativeAppearance() {
    view_.invertPageColors = inverted_;
    [view_ invertPageColorsDidChange];

    if (nativeInverted_ != inverted_ && geometry_ && revision_) {
        if (session_.state() == preview::State::Settled) {
            session_.invalidate(revision_->revision(), layoutGeneration_,
                                session_.offset());
            refreshPreview();
            demandSync();
        }
    }
}

void MacPdfView::scheduleUpdate(bool geometry) {
    if (!geometry && session_.previewsVisible() && !pending_) return;
    if (applying_ || resizeState_) return;
    // A scale gesture can resize the clip before PDFKit announces its new
    // scale. Let that layout settle before applying the saved zoom intent.
    NSClipView *clip = clipView(view_);

    if (clip && !sameViewport(clip.bounds.size, viewportSize_)) geometry = true;

    if (geometry) demandSync(DemandCause::Layout);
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

void MacPdfView::apply(ViewState state, bool navigate, NSRect composed) {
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
    auto offset = preview::fromNative({point.x, point.y}, NSHeight(doc.bounds),
                                      NSHeight(clip.bounds), doc.isFlipped);
    auto layouts = CapturePreviewLayouts(view_);
    geometry_ = std::make_unique<preview::Geometry>(
        layouts, preview::Size{contentSize().width, contentSize().height});
    offset = geometry_->clamp({offset.x * nativeFactor() + documentPadding().x,
                               offset.y * nativeFactor() + documentPadding().y},
                              viewport());
    if (!NSIsEmptyRect(composed)) {
        // Carry the composed position through the native layout, including
        // the displayed pixel phase captured before resizing began.
        const auto &crop = geometry_->pages()[state.anchor.page].crop;
        offset = geometry_->clamp({crop.origin.x - NSMinX(composed),
                                   crop.origin.y - NSMinY(composed)},
                                  viewport());
    }
    session_.invalidate(revision_->revision(), ++layoutGeneration_, offset);
    updatingOverlay_ = true;
    overlay_.documentView.frame =
        NSMakeRect(0, 0, contentSize().width, contentSize().height);
    updatingOverlay_ = false;
    setLogicalOffset(offset);
    [preview_ setPageLayouts:std::move(layouts)];
    [preview_ updateSelectionFromView:view_];
    syncSearchHighlights();
    updateNativeAppearance();
    refreshPreview();
    sync_->demand(now());
    syncTimer_.start();
    navigateApplied_ = true;
    applying_ = false;
    requestedAnchor_ = state.anchor;
    appliedAnchor_ = captureState().anchor;
}
