#include "mac_pdf_view.h"

#include "documents/file_snapshot.h"
#include "pdf_support.h"
#include "platform/macos/document/device_color_spaces.h"
#include "platform/macos/document/outline_index.h"
#include "platform/macos/document/page_labels.h"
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

namespace {
// Qt installs a window's menu bar, and with it the reader's menu shortcuts,
// only while its own view holds the first responder: QCocoaWindow::
// windowDidBecomeKey gives up when another view is first. A page that owns the
// keyboard would therefore leave the application menu bar, which has no reader
// commands, in place. Lend the responder to Qt for one turn so it marks the
// window focused, then hand the keyboard back to the page.
void handFocusToQt(ReadOnlyPDFView *view) {
    NSWindow *window = view.window;
    NSView *host = window.contentView;

    if (!host || !window.isKeyWindow || window.firstResponder != view) return;

    [window makeFirstResponder:host];
    [window makeFirstResponder:view];
}

// Transform PDF coordinates to a rotated, top-left crop-box fraction.
QPointF normalizedPoint(NSRect box, NSInteger rotation, NSPoint point) {
    double x = (point.x - NSMinX(box)) / box.size.width;
    double y = (point.y - NSMinY(box)) / box.size.height;

    switch ((rotation % 360 + 360) % 360) {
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
                                              PDFDestination *native,
                                              int knownPage = -1) {
    if (!native) return std::nullopt;
    NSUInteger index;
    NSRect box;
    NSInteger rotation;
    if (knownPage >= 0) {
        // Core Graphics already resolved this outline's page number. Avoid
        // PDFDestination.page, which scans PDFKit's growing page cache.
        index = knownPage;
        CGPDFPageRef page =
            CGPDFDocumentGetPage(document.documentRef, index + 1);
        if (!page) return std::nullopt;
        box = NSRectFromCGRect(CGPDFPageGetBoxRect(page, kCGPDFCropBox));
        rotation = CGPDFPageGetRotationAngle(page);
    } else {
        // Resolving a destination's page can scan PDFKit's page cache. Resolve
        // it once, especially when extracting thousands of outline entries.
        PDFPage *page = native.page;
        if (!page) return std::nullopt;
        index = [document indexForPage:page];
        box = [page boundsForBox:kPDFDisplayBoxCropBox];
        rotation = page.rotation;
    }

    if (index == NSNotFound || index >= document.pageCount) return std::nullopt;
    NSPoint point = native.point;
    // PDFKit uses kPDFDestinationUnspecifiedValue for omitted coordinates.
    if (!std::isfinite(point.x) || point.x == kPDFDestinationUnspecifiedValue)
        point.x = NSMinX(box);

    if (!std::isfinite(point.y) || point.y == kPDFDestinationUnspecifiedValue)
        point.y = NSMaxY(box);
    Destination result{
        {static_cast<int>(index), normalizedPoint(box, rotation, point)},
        std::nullopt};

    if (std::isfinite(native.zoom) && native.zoom > 0 &&
        native.zoom != kPDFDestinationUnspecifiedValue)
        result.zoom = ZoomState{ZoomMode::Manual, native.zoom};

    return result;
}
} // namespace

MacPdfView::MacPdfView() {
    assertGuiThread();
    setFocusPolicy(Qt::StrongFocus);
    setAttribute(Qt::WA_OpaquePaintEvent);
    setAttribute(Qt::WA_NoSystemBackground);
    // A native QWidget makes Qt copy the backing store to the PDF host
    // and its native ancestors on every resize. PDFKit paints its own view.
    host_ = [[PdfPaneHost alloc] initWithFrame:NSZeroRect];
    [host_ registerForDraggedTypes:@[ NSPasteboardTypeFileURL ]];
    host_.fileDrop = ^(const QStringList &paths) { emit filesDropped(paths); };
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
            // A demand that arrived mid-gesture waits for this tick, so the
            // sharp surface never disappears under a moving finger.
            if (pendingDemand_) {
                pendingDemand_ = false;
                demandSync();
            }

            return;
        }

        if (session_.state() == preview::State::Scrolling ||
            session_.state() == preview::State::Settling)
            scrollIdle_.start(settleRetryDelay);
    });
    // A queued press can lose its release inside an AppKit tracking loop.
    // The preview is purely visual, so nothing else would ever demand the
    // handoff and the reader would be left with a frozen sharp surface.
    clickWatch_.setSingleShot(true);
    clickWatch_.setTimerType(Qt::PreciseTimer);
    clickWatch_.setInterval(deferredClickDelay);
    connect(&clickWatch_, &QTimer::timeout, this, [this] {
        NSEvent *press = watchedClick_;

        if (!press || queuedClick_) {
            watchedClick_ = nil;

            return;
        }
        if (session_.state() == preview::State::Settled ||
            clickWatchAttempts_++ >= deferredClickAttempts) {
            // The native surface is up (or the pair is gone for good).
            watchedClick_ = nil;

            return;
        }
        // A gesture that started after the press owns the surface. Ask again
        // once the session has settled its own transition.
        if (session_.state() != preview::State::PreviewIdle) {
            clickWatch_.start();

            return;
        }
        // A press that is still down but has already travelled is a drag.
        const NSPoint from =
            press.window
                ? [press.window convertPointToScreen:press.locationInWindow]
                : press.locationInWindow;
        const NSPoint now = NSEvent.mouseLocation;

        watchedClick_ = nil;
        if (std::hypot(now.x - from.x, now.y - from.y) >
            QApplication::startDragDistance())
            return;
        queuedPointer_ = NSEvent.mouseLocation;
        queuedClick_ = press;
        queuedRelease_ = nil;
        demandSync();
    });
    zoomIdle_.setSingleShot(true);
    zoomIdle_.setInterval(140);
    connect(&zoomIdle_, &QTimer::timeout, this,
            [this] { finishGestureZoom(); });
    // Results can arrive one page at a time. Resolving every match to page
    // rectangles for each batch would be quadratic on a large manual, so
    // coalesce highlight updates; a current-match change still paints at once.
    // The timer repeats while a search runs and stops on finish or clear.
    searchHighlightTimer_.setSingleShot(false);
    searchHighlightTimer_.setInterval(50);
    connect(&searchHighlightTimer_, &QTimer::timeout, this, [this] {
        if (!searchHighlightsDirty_) return;
        searchHighlightsDirty_ = false;
        syncSearchHighlights();
    });
    clock_.start();
    sync_ = std::make_unique<preview::SyncController>(
        session_,
        [this](preview::Point point, bool retry) { moveNative(point, retry); },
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

MacPdfView::~MacPdfView() {
    assertGuiThread();

    clearSearch();
    clearGestureZoom();
    // Context-bound queued Qt callbacks are cancelled by QObject teardown.
    if (zoomEventMonitor_) [NSEvent removeMonitor:zoomEventMonitor_];
    host_.fileDrop = nil;
    removeNativeView();

    delete container_;
}

void MacPdfView::installNativeView() {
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
      demandSync(DemandCause::Layout);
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
              const NSRect composed =
                  [view_ resizeHandoffFrameForPageAtIndex:state.anchor.page];
              apply(state, false,
                    [preview_ convertRect:composed fromView:host_]);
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
        if (!geometry_ || !ready_ || applying_ || pending_) return std::nullopt;

        return captureState().anchor;
    };
    view_.geometryChanged = ^{ scheduleUpdate(true); };
    view_.displayedPageFrame = ^NSRect(NSUInteger index) {
      const NSRect rect =
          [probe_ displayRectForPage:[view_.document pageAtIndex:index]];
      if (NSIsEmptyRect(rect)) return NSZeroRect;
      return [view_ convertRect:[host_.layer convertRect:rect
                                               fromLayer:view_.layer]
                       fromView:host_];
    };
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
    overlay_.documentView = [[ScrollDocument alloc] initWithFrame:host_.bounds];
    overlay_.inputBegan = ^{ beginInput(); };
    overlay_.acceptWheel = ^BOOL {
      // A zoom gesture owns the wheel stream until it ends. Mouse smoothers
      // and trackpad drift keep sending ordinary wheel events after zoom takes
      // over, and they must neither scroll nor commit the gesture.
      return gestureZoom_ ? NO : YES;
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
    view_.previewsIdle =
        ^BOOL { return session_.state() == preview::State::PreviewIdle; };
    // A queued navigation, a sync waiting for drawable pages, or a handoff
    // waiting for its deferred pixel alignment each still own the native
    // surface and can move it after a caller has positioned the clip.
    view_.nativeSettled = ^BOOL {
      return !pending_ && !handoffPending_ && !syncTimer_.isActive() &&
             !previewZoomPending_ &&
             session_.state() == preview::State::Settled;
    };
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
      clickWatch_.stop();
      watchedClick_ = nil;
      queuedPointer_ = NSEvent.mouseLocation;
      queuedClick_ = press;
      queuedRelease_ = release;
      demandSync();
    };
    view_.selectionEnded = ^{ finishSelectionFromPreview(); };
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
    id activateObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:NSWindowDidBecomeKeyNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                  if (note.object == view_.window) handFocusToQt(view_);
                }];
    [observers_ addObject:activateObserver];
    view_.focusIntent = ^{
      finishGestureZoom();
      focusDocument();
    };
    id selectionObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:PDFViewSelectionChangedNotification
                    object:view_
                     queue:nil
                usingBlock:^(NSNotification *) {
                  [preview_ updateSelectionFromView:view_];
                }];
    [observers_ addObject:selectionObserver];
    observe(PDFViewPageChangedNotification, view_, false);
    observe(PDFViewScaleChangedNotification, view_, false);
    observe(PDFViewDocumentChangedNotification, view_, true);
    observe(PDFViewVisiblePagesChangedNotification, view_, false);
}

void MacPdfView::removeNativeView() {
    clearGestureZoom();
    syncTimer_.stop();
    queuedClick_ = queuedRelease_ = nil;
    session_.invalidate(0, ++layoutGeneration_, session_.offset());
    view_.scrollIntent = nil;
    view_.interactionReady = nil;
    view_.interactionSettled = nil;
    view_.previewsIdle = nil;
    view_.nativeSettled = nil;
    view_.deferredClickIntent = nil;
    view_.selectionEnded = nil;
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
    view_.displayedPageFrame = nil;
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

bool MacPdfView::attachRevision(PdfRevision revision, QString &error) {
    assertGuiThread();

    if (!revision || revision->pageCount() <= 0) {
        error = "No valid document revision supplied.";

        return false;
    }
    // Independent PDFKit objects avoid selection/form/cache interaction
    // between views. Immutable backing bytes and metadata remain shared.
    ReadOnlyPDFDocument *candidate = makeDocument(revision->bytes());

    if (!candidate || candidate.isLocked ||
        candidate.pageCount != static_cast<NSUInteger>(revision->pageCount())) {
        error = "PDFKit could not attach this revision.";

        return false;
    }
    // A successful attach replaces the page objects the search selections
    // belong to. A failed attach above leaves the current search untouched.
    clearSearch();
    clearGestureZoom();
    [view_ finishResizePreview];
    demandSync();
    [view_ completeResizeHandoff];
    ready_ = false;
    middleDragY_.reset();
    appliedAnchor_.reset();
    revision_ = std::move(revision);
    queuedClick_ = queuedRelease_ = nil;
    selectionFromPreview_ = false;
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
    [host_ addSubview:preview_ positioned:NSWindowBelow relativeTo:overlay_];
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

PdfRevision MacPdfView::revision() const { return revision_; }

bool MacPdfView::isReady() const { return ready_; }

ViewState MacPdfView::captureState() const {
    // A queued navigation/restore is already the tab's intended state.
    // Preserve it if a checkpoint or quit occurs before the native update.
    if (pending_) return *pending_;
    ViewState result;
    result.zoom = zoom_;
    result.zoom.factor = view_.scaleFactor;
    // A composed jump is already on screen. Report its scale so repeated
    // zoom commands build on it instead of the scale PDFKit still holds.
    if (previewZoomPending_ && gestureZoom_)
        result.zoom = {ZoomMode::Manual, gestureZoom_->target};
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

void MacPdfView::restoreState(const ViewState &state) {
    clearGestureZoom();
    [view_ finishResizePreview];
    demandSync();
    pending_ = state;
    scheduleUpdate(true);
}

bool MacPdfView::navigate(const Destination &destination) {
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

void MacPdfView::setZoom(ZoomState zoom) {
    // A manual jump shows its result before PDFKit lays the document out for
    // the new scale. See previewZoom().
    if (previewZoom(zoom)) return;
    finishGestureZoom();
    ViewState state = pending_.value_or(captureState());
    state.zoom = zoom;
    restoreState(state);
}

void MacPdfView::setAppearanceMode(AppearanceMode mode) {
    appearance_ = mode;

    if (pending_) pending_->appearance = mode;
}

void MacPdfView::setInverted(bool inverted) {
    finishGestureZoom();
    inverted_ = inverted;
    updateDocumentAppearance();
}

void MacPdfView::setPointerTool(PointerTool tool) {
    [view_ setPointerTool:tool];
}

void MacPdfView::setDocumentKeyBindings(
    const QVector<DocumentKeyBinding> &keys) {
    documentKeys_ = keys;
}

void MacPdfView::setPaneResizeActive(bool active) {
    if (active) finishGestureZoom();
    [view_ setPaneResizeActive:active];
}

void MacPdfView::copySelection() { [view_ copy:nil]; }

void MacPdfView::focusDocument() {
    setFocus(Qt::OtherFocusReason);
    if (!view_.window) return;

    [view_.window makeFirstResponder:view_];
    handFocusToQt(view_);
}

void MacPdfView::focusControl(QWidget *control) {
    control->setFocus(Qt::OtherFocusReason);
    NSView *host = (__bridge NSView *)(reinterpret_cast<void *>(
        control->window()->winId()));
    [host.window makeFirstResponder:host];
}

void MacPdfView::showEvent(QShowEvent *event) {
    PdfView::showEvent(event);
    scheduleUpdate(true);
}

void MacPdfView::hideEvent(QHideEvent *event) {
    finishGestureZoom();
    middleDragY_.reset();
    [view_ cancelPan];
    demandSync();
    PdfView::hideEvent(event);
}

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
    QByteArray declared;
    if (qEnvironmentVariableIsEmpty(
            "MYPDFVIEWER_DISABLE_IMAGE_COLOR_PROMOTION"))
        declared = promoteImageColorSpaces(bytes);
    // An unchanged result shares this buffer with `bytes`, so this is the cheap
    // way to tell a rewritten document from a returned one.
    if (declared.constData() == bytes.constData()) declared.clear();
    PDFDocument *document = makeDocument(declared.isEmpty() ? bytes : declared);
    // The rewrite fails open on anything it cannot read, but a document it
    // produced and this renderer still rejects must not cost the open: retry
    // with the bytes as they are, which is how the app renders them today.
    if (!document && !declared.isEmpty()) {
        document = makeDocument(bytes);
    } else if (document && !declared.isEmpty()) {
        bytes = declared; // the revision owns the bytes that were loaded
    }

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
    auto labels = readPageLabels(document.documentRef);
    if (!labels) {
        labels.emplace();
        for (NSUInteger index = 0; index < document.pageCount; ++index) {
            NSString *label = [document pageAtIndex:index].label;
            labels->append(QString::fromNSString(label ? label : @""));
        }
    }
    CGPDFDictionaryRef cgOutline = nullptr;
    CGPDFDictionaryGetDictionary(CGPDFDocumentGetCatalog(document.documentRef),
                                 "Outlines", &cgOutline);
    std::optional<OutlinePageIndex> pageIndex;
    if (cgOutline) pageIndex.emplace(document.documentRef);
    quint64 id = 0;
    auto extract = [&](auto &&self, PDFOutline *parent,
                       CGPDFDictionaryRef cgParent,
                       int depth) -> QVector<OutlineNode> {
        QVector<OutlineNode> nodes;

        if (depth > 128) return nodes;
        CGPDFDictionaryRef cgChild = nullptr;
        if (cgParent) CGPDFDictionaryGetDictionary(cgParent, "First", &cgChild);
        for (NSUInteger i = 0; i < parent.numberOfChildren; ++i) {
            PDFOutline *child = [parent childAtIndex:i];
            CGPDFStringRef title = nullptr;
            if (cgChild && CGPDFDictionaryGetString(cgChild, "Title", &title)) {
                CFStringRef text = CGPDFStringCopyTextString(title);
                const bool matches = text && [(__bridge NSString *)text
                                                 isEqualToString:child.label];
                if (text) CFRelease(text);
                if (!matches) cgChild = nullptr;
            } else
                cgChild = nullptr;
            const int knownPage = pageIndex ? pageIndex->page(cgChild) : -1;
            PDFDestination *destination = child.destination;

            if ([child.action isKindOfClass:[PDFActionGoTo class]])
                destination = ((PDFActionGoTo *)child.action).destination;
            nodes.append(
                {++id, QString::fromNSString((child.label ? child.label : @"")),
                 convertDestination(document, destination, knownPage),
                 self(self, child, cgChild, depth + 1)});
            CGPDFDictionaryRef next = nullptr;
            if (cgChild) CGPDFDictionaryGetDictionary(cgChild, "Next", &next);
            cgChild = next;
        }

        return nodes;
    };
    auto outline = extract(extract, document.outlineRoot, cgOutline, 0);

    return std::make_shared<const PdfDocument>(
        revision, std::move(bytes), std::move(*labels), std::move(outline));
}

std::unique_ptr<PdfView> createPdfView() {
    return std::make_unique<MacPdfView>();
}
