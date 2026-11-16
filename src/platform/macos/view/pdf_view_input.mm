#include "mac_pdf_view.h"

#include "documents/file_snapshot.h"
#include "pdf_support.h"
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

// Bind the gesture clock to the view's display, including ProMotion screens.
// The link is invalidated when the gesture ends so it cannot retain its target.
@interface ZoomFrameClock : NSObject
@property(nonatomic, strong) CADisplayLink *link;
@property(nonatomic, copy) void (^frame)(void);
- (void)tick:(CADisplayLink *)link;
@end
@implementation ZoomFrameClock
- (void)tick:(CADisplayLink *)link {
    (void)link;
    if (self.frame) self.frame();
}
@end

void MacPdfView::queueGestureZoom(double multiplier, NSPoint windowPoint,
                                  ZoomInput input) {
    if (pending_ || (multiplier == 1 && input != ZoomInput::Pinch)) return;
    if (gestureZoom_ && gestureZoom_->input != input) finishGestureZoom();
    const double current =
        gestureZoom_ ? gestureZoom_->target : view_.scaleFactor;
    const double target = std::clamp(current * multiplier, view_.minScaleFactor,
                                     view_.maxScaleFactor);

    if (target == current && !gestureZoom_ && input != ZoomInput::Pinch) return;

    if (!gestureZoom_) {
        // A rolling session owns the visible position. End its momentum here
        // rather than only inside demandSync, so the takeover is the same
        // whether or not a handoff is demanded for the current state.
        [overlay_ stopMomentum];
        [view_ finishResizePreview];
        demandSync();
        // While previews cover the frozen PDFView the two offsets differ, and
        // PDFKit still holds the position the scroll started from. Resolve the
        // anchor against the page content under the cursor, so the zoom starts
        // where the reader is looking instead of jumping back to it later.
        const auto point = [view_
            displayedViewPoint:[view_ convertPoint:windowPoint fromView:nil]];
        PDFPage *page = [view_ pageForPoint:point nearest:YES];

        if (!page) return;
        gestureZoom_ =
            GestureZoom{page,        [view_ convertPoint:point toPage:page],
                        windowPoint, target,
                        current,     input};
    }
    gestureZoom_->target = target;

    if (input == ZoomInput::Wheel) zoomIdle_.start();
    if (target != gestureZoom_->displayed) {
        ensureZoomFrameClock();
        zoomFrame_.frame = ^{ drawZoomFrame(); };
        zoomFrame_.link.paused = NO;
    }
}

void MacPdfView::ensureZoomFrameClock() {
    if (zoomFrame_) return;
    zoomFrame_ = [ZoomFrameClock new];
    zoomFrame_.link = [view_ displayLinkWithTarget:zoomFrame_
                                          selector:@selector(tick:)];
    zoomFrame_.link.preferredFrameRateRange =
        CAFrameRateRangeMake(60, 120, 120);
    [zoomFrame_.link addToRunLoop:NSRunLoop.mainRunLoop
                          forMode:NSRunLoopCommonModes];
}

void MacPdfView::drawZoomFrame() {
    if (!gestureZoom_) return;
    auto &zoom = *gestureZoom_;
    const double next = zoom.input == ZoomInput::Wheel
                            ? easeWheelZoom(zoom.displayed, zoom.target)
                            : zoom.target;

    if (next == zoom.target) zoomFrame_.link.paused = YES;
    if (next == zoom.displayed) return;
    const double composedAt = NSProcessInfo.processInfo.systemUptime;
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

        if (zoomPreview_) {
            [zoomPreview_ prepareInteractiveZoom:revision_];
            [host_ addSubview:zoomPreview_
                   positioned:NSWindowAbove
                   relativeTo:nil];
        }
    }
    preview_.hidden = YES;
    [zoomPreview_ zoomTo:next
                  around:[view_ convertPoint:zoom.windowPoint fromView:nil]];
    [CATransaction commit];
    if (view_.zoomFrameComposed)
        view_.zoomFrameComposed(NSProcessInfo.processInfo.systemUptime -
                                composedAt);
}

void MacPdfView::clearGestureZoom() {
    previewZoomPending_ = false;
    [zoomFrame_.link invalidate];
    zoomFrame_.frame = nil;
    zoomFrame_ = nil;
    zoomIdle_.stop();
    gestureZoom_.reset();
    [zoomPreview_ removeFromSuperview];
    zoomPreview_ = nil;
}

void MacPdfView::finishGestureZoom() {
    previewZoomPending_ = false;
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
    if (zoom.displayed != zoom.target)
        [zoomPreview_ zoomTo:zoom.target
                      around:[view_ convertPoint:zoom.windowPoint
                                        fromView:nil]];
    [zoomPreview_ finishInteractiveZoom];
    const NSUInteger pageIndex = [view_.document indexForPage:zoom.page];
    const NSRect composed = [zoomPreview_ frameForPageAtIndex:pageIndex];
    const NSRect target = [preview_ convertRect:composed fromView:zoomPreview_];
    applying_ = true;
    view_.scaleFactor = zoom.target;
    [view_ layoutDocumentView];
    NSClipView *clip = clipView(view_);
    const auto inView = [view_ convertPoint:zoom.pagePoint fromPage:zoom.page];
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
    offset = geometry_->clamp({offset.x * nativeFactor() + documentPadding().x,
                               offset.y * nativeFactor() + documentPadding().y},
                              viewport());
    if (!NSIsEmptyRect(composed)) {
        // Preserve the composed page's screen position. The old native view
        // may carry a pixel-alignment translation from an earlier handoff;
        // resolving its page point again would add that translation twice.
        const auto &crop = geometry_->pages()[pageIndex].crop;
        offset = geometry_->clamp(
            {crop.origin.x - NSMinX(target), crop.origin.y - NSMinY(target)},
            viewport());
    }
    session_.invalidate(revision_->revision(), ++layoutGeneration_, offset);
    setLogicalOffset(offset);
    [preview_ setPageLayouts:std::move(layouts)];
    [preview_ updateSelectionFromView:view_];
    syncSearchHighlights();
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

// A zoom jump from the toolbar, a menu command, or a shortcut is not a
// gesture, but it shares the gesture's problem: PDFKit lays out the whole
// document for the new scale, and its scale-change notification walks the
// annotations of every created page view. On a large manual that rescan costs
// hundreds of milliseconds of main-thread time, so applying the scale before
// the new picture exists leaves the reader looking at the old scale while the
// window freezes. Compose the target frame from the prepared page images
// first, publish it, and let PDFKit change its own layout behind that cover;
// finishGestureZoom() then commits the jump exactly like a released pinch.
bool MacPdfView::previewZoom(ZoomState zoom) {
    if (zoom.mode != ZoomMode::Manual || pending_ || applying_ ||
        resizeState_ || !ready_ || !geometry_ || !revision_ || !isVisible() ||
        !view_.window || !view_.document)
        return false;
    // A real gesture owns the surface until it is released.
    if (gestureZoom_ && !previewZoomPending_) return false;
    const double target =
        std::clamp(zoom.factor, view_.minScaleFactor, view_.maxScaleFactor);
    if (!std::isfinite(target) ||
        std::abs(target - view_.scaleFactor) < 0.00001)
        return false;
    NSClipView *clip = clipView(view_);
    const ViewState state = captureState();
    PDFPage *page = [view_.document pageAtIndex:state.anchor.page];
    if (!clip || !page) return false;
    // Every restore leaves the reading anchor at the viewport's top-left, so
    // the jump holds that point and settles on the same reading position.
    const NSRect visible = [view_ convertRect:clip.bounds fromView:clip];
    const NSPoint topLeft = NSMakePoint(
        NSMinX(visible), view_.isFlipped ? NSMinY(visible) : NSMaxY(visible));
    if (previewZoomPending_ && gestureZoom_) {
        // Another jump arrived before the burst settled; retarget the composed
        // cover. Every command stays a composed frame and PDFKit lays out once
        // when the commands stop: a layout per step would block the main
        // thread for the whole burst and stutter.
        gestureZoom_->target = target;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [zoomPreview_ zoomTo:target around:topLeft];
        [CATransaction commit];
        zoomIdle_.start();

        return true;
    }
    [view_ finishResizePreview];
    // A handoff still waiting to uncover the native view would do it after
    // this cover was published. Finish it first: both changes reach the
    // display in the same turn, so the cover hides the whole transition.
    if (handoffPending_) finishNativeHandoff();
    ViewState composed = state;
    composed.zoom.mode = ZoomMode::Manual;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    zoomPreview_ = [[ResizePreview alloc] initWithPDFView:view_ state:composed];
    if (!zoomPreview_) {
        [CATransaction commit];

        return false;
    }
    gestureZoom_ = GestureZoom{page,
                               [view_ convertPoint:topLeft toPage:page],
                               [view_ convertPoint:topLeft toView:nil],
                               target,
                               view_.scaleFactor,
                               ZoomInput::Pinch};
    [zoomPreview_ prepareInteractiveZoom:revision_];
    [host_ addSubview:zoomPreview_ positioned:NSWindowAbove relativeTo:nil];
    preview_.hidden = YES;
    [zoomPreview_ zoomTo:target around:topLeft];
    [CATransaction commit];
    // Hold the composed cover until the commands stop. PDFKit's layout blocks
    // the main thread for hundreds of milliseconds on a large manual, so one
    // layout per step would freeze the window across a burst of Zoom In/Out
    // presses. The deadline is the wheel gesture's, and a command inside it
    // retargets the composed frame instead of committing.
    previewZoomPending_ = true;
    zoomIdle_.start();

    return true;
}

bool MacPdfView::cursorOverPdf(NSPoint point) const {
    NSClipView *clip = clipView(view_);

    return clip && !clip.isHiddenOrHasHiddenAncestor &&
           NSPointInRect([clip convertPoint:point fromView:nil],
                         clip.visibleRect);
}

bool MacPdfView::handlePinch(NSEvent *event) {
    const auto phase = event.phase;
    const auto point = event.locationInWindow;
    const bool active = gestureZoom_ && gestureZoom_->input == ZoomInput::Pinch;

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

bool MacPdfView::handleZoomEvent(NSEvent *event) {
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
            const double steps = event.hasPreciseScrollingDeltas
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

void MacPdfView::updateChrome() {
    // Native chrome follows the UI, independently of the PDF override.
    const bool dark =
        qApp->styleHints()->colorScheme() == Qt::ColorScheme::Dark;

    if (chromeDocument_ == view_.documentView && chromeDark_ == dark) return;
    chromeDocument_ = view_.documentView;
    chromeDark_ = dark;
    view_.appearance = [NSAppearance
        appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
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

void MacPdfView::updateDocumentAppearance() {
    updateNativeAppearance();
    refreshPreview();
}

void MacPdfView::observe(NSString *name, id object, bool geometry) {
    id token = [[NSNotificationCenter defaultCenter]
        addObserverForName:name
                    object:object
                     queue:nil
                usingBlock:^(NSNotification *) {
                  // A native zoom also changes the clip size as scrollers
                  // appear. Record the gesture before that later geometry
                  // update can reapply the previous fit mode.
                  if ([name isEqualToString:PDFViewScaleChangedNotification] &&
                      !applying_ && !pending_ && !resizeState_ && revision_ &&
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

bool MacPdfView::routeInput(NSEvent *event) {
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
    // A composed jump is what the reader sees, but PDFKit still holds the old
    // scale, so a press, release, or key it has to interpret would resolve
    // against the wrong layout. Apply the jump first; the preview branches
    // below then defer the click until the handoff, as they do after a scroll.
    if (previewZoomPending_ &&
        (type == NSEventTypeLeftMouseDown || type == NSEventTypeLeftMouseUp ||
         type == NSEventTypeRightMouseDown || type == NSEventTypeRightMouseUp ||
         type == NSEventTypeOtherMouseDown || type == NSEventTypeOtherMouseUp ||
         type == NSEventTypeKeyDown))
        finishGestureZoom();

    if (type == NSEventTypeKeyDown) {
        NSResponder *responder = view_.window.firstResponder;
        if (![responder isKindOfClass:NSView.class] ||
            ![(NSView *)responder isDescendantOf:host_])
            return false;

        const Qt::Key key = documentKeyForEvent(event);
        const auto eventModifiers = modifiers(event.modifierFlags);
        const DocumentKeyBinding *binding = nullptr;
        for (const auto &candidate : documentKeys_)
            if (candidate.key == key && candidate.modifiers == eventModifiers) {
                binding = &candidate;
                break;
            }

        if (!binding) {
            // Whitelisted page keys must not fall back to PDFKit's defaults,
            // even when unbound. Command/Control chords stay available to the
            // menu and the system.
            const bool commandOrControl =
                event.modifierFlags &
                (NSEventModifierFlagCommand | NSEventModifierFlagControl);
            if (isDocumentKey(key) && !commandOrControl) return true;
            return false;
        }

        auto p = session_.offset();
        const double page = viewport().height * .9;
        switch (binding->command) {
        case DocumentCommand::ScrollUp:
            p.y -= 40;
            break;
        case DocumentCommand::ScrollDown:
            p.y += 40;
            break;
        case DocumentCommand::ScrollLeft:
            p.x -= 40;
            break;
        case DocumentCommand::ScrollRight:
            p.x += 40;
            break;
        case DocumentCommand::ScrollPageUp:
            p.y -= page;
            break;
        case DocumentCommand::ScrollPageDown:
            p.y += page;
            break;
        case DocumentCommand::ScrollTop:
            p.y = 0;
            break;
        case DocumentCommand::ScrollBottom:
            p.y = NSHeight(overlay_.documentView.bounds);
            break;
        }
        beginInput();
        setLogicalOffset(geometry_->clamp(p, viewport()));
        overlayMoved();

        return true;
    }
    NSPoint at = [overlay_ convertPoint:event.locationInWindow fromView:nil];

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

        if (type == NSEventTypeLeftMouseUp) {
            // The release reached the router, so the view will run its own
            // deferred click; do not fire the watchdog for this press.
            clickWatch_.stop();
            watchedClick_ = nil;
        } else if (session_.previewsVisible()) {
            // A browse press may be a pan, so the handoff still waits for the
            // release. If AppKit swallows that release (a nested tracking
            // loop consumes the pair), this press is the last event the app
            // is guaranteed to see.
            watchedClick_ = event;
            clickWatchAttempts_ = 0;
            clickWatch_.start();
        }

        if (type == NSEventTypeLeftMouseDown) [overlay_ stopMomentum];
        return false;
    }

    NSView *hit = [overlay_ hitTest:at];

    // Select Text presses reach PDFView while previews cover it, so a
    // selection starts with the first press after a scroll instead of the
    // second. PDFKit hit-tests its own layout, so the native viewport is put
    // on the visible content first; the preview stays above it and mirrors
    // the selection until the handoff that follows the gesture. A sync in
    // flight has already moved the native viewport, so its presses are safe
    // too: a double-click must never lose its second press.
    if (type == NSEventTypeLeftMouseDown && ![view_ usesBrowseTool] && !hit &&
        !queuedClick_ &&
        (session_.state() == preview::State::PreviewIdle ||
         session_.state() == preview::State::Syncing) &&
        beginSelectionFromPreview())
        return false;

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

    if (type != NSEventTypeLeftMouseDown && type != NSEventTypeRightMouseDown)
        return false;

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
