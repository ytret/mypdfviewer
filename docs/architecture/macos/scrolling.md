# macOS scrolling and previews

Layer: platform (macOS/PDFKit). Describes the scroll surface, the preview layer,
PDFKit synchronization, readiness, rasters, and measured limits. Rendering
quality and inversion are in [rendering.md](rendering.md); the adapter contract
is in [adapter.md](adapter.md).

## Problem

Moving `PDFView`'s clip during scrolling makes PDFKit run page visibility and
layout work on the main thread. Trace evidence from the 5,332-page A64 manual:

- PDFKit scheduled `PDFDocumentView _updateVisibility` roughly 0.8 s after a
  wheel scroll began and blocked the main thread for 210–220 ms.
- At stop/start boundaries, re-enabling bounds notifications took 10–19 ms;
  restarting shortly afterwards produced 30–35 ms frame gaps, and a deferred
  visibility pass could land on the restart with a ~220 ms gap.
- PDFKit page notifications during active scrolling produced 19–22 ms frame
  gaps; the Qt toolbar/outline update itself took 0.2–1.4 ms.

The blocking work is AppKit/PDFKit main-thread work and cannot be moved to a
background thread. The structural fault is that one view both renders the
document and owns the scroll position, so those responsibilities are separated:
a frozen native view, an overlay scroll surface that owns the offset, and a
preview host that shows prepared page rasters until a hidden handoff.

There are no runtime feature flags, environment switches, or parallel scroll
engines. The page-count threshold, bounds-notification suppression, and
wheel-prestart hook of the previous design are removed, not retained as
fallbacks.

## Architecture

```mermaid
flowchart TB
    Pane[PdfPaneHost] --> PDF[Frozen PDFView]
    Pane --> Preview[PreviewHost and page layers]
    Pane --> Scroll[Transparent overlay NSScrollView]
    Scroll --> Session[ScrollSession / SyncController]
    Preview --> Session
    Session --> PDF
    Session --> Raster[Background raster pipeline]
    Raster --> Preview
```

| Component | Source | Responsibility |
| --- | --- | --- |
| `PdfPaneHost` | `view/pdf_pane_host.mm` | Window container carrying the native view, overlay scrollers, and file drops. |
| `OverlayScrollView` / `ScrollDocument` | `view/pdf_pane_host.mm` | The only user-facing scroll surface; owns the logical offset. |
| `PreviewHost` | `rendering/preview_host.mm` | Opaque sibling above the native view; positions and paints page rasters and selection. |
| `ScrollSession`, `SyncController`, `Geometry` | `view/scroll_session.{h,cpp}` | Platform-independent coordinates, state machine, and sync lifecycle. |
| `PageRasterSource` | `rendering/page_raster_source.mm` | Worker-owned PDF rendering into bitmaps or IOSurfaces. |
| `ResizePreview` | `rendering/resize_preview.mm` | Window/sidebar resize and interactive zoom previews. |
| `ReadOnlyPDFView` | `view/read_only_pdf_view.mm` | Native view: draw hook, interaction, hover hit tests. |

## Frozen native view

`PDFView` stays in the native hierarchy and is authoritative when settled. It
owns the PDFDocument, selection, links, accessibility, and native page
interaction. Its clip is moved only by `SyncController` on a demand sync,
explicit navigation, zoom, resize, or revision replacement.

- Its own scrollers are disabled permanently; the overlay owns the visible
  scrollers.
- While scrolling, settling, preview-idle, or syncing it is covered by the
  opaque preview host and must not receive scrolling input.
- While settled, the preview host and overlay are transparent to page clicks, so
  PDFKit receives selection, link, and context-menu events normally.

## Preview surface

`PreviewHost` is an `NSView`/`CALayer` sibling above the native view, not a
sublayer of PDFKit's document view. It owns page layers positioned from the
logical offset; paper background follows Normal/Inverted mode; pages are drawn
from `PageRasterSource` output and never block on PDFKit. Page geometry uses the
same crop box, rotation, centering padding, and backing scale as the native view.
The host is opaque while active and is hidden without animation once the native
view is ready.

The host reads PDFKit's page layers only through the readiness probe. It does not
observe or mutate PDFKit's private page layer tree; the former KVO on `contents`
and `sublayers` is gone.

## Scroll surface and input routing

The overlay is a transparent `NSScrollView` whose flipped document view has the
logical document size at the current scale. A small input router consumes wheel,
trackpad, momentum, rubber-banding, and scrollbar input before the native view
sees it and forwards it to the overlay:

- The overlay offset is authoritative for wheel, trackpad, scrollbar, keyboard
  scrolling, and Browse-mode drag panning.
- Overlay scrollers stay visible in every state, so scrollbar geometry does not
  change when previews appear or disappear.
- In `Settled`, page clicks, selection drags, links, and context menus reach
  PDFKit. During `Scrolling`, a click stops momentum and is consumed.
- Middle-drag and Cmd+wheel zoom take over the session, hold one interactive
  zoom preview, and commit when the gesture ends (middle-button release, or the
  wheel gesture's 140 ms idle deadline). Residual wheel input during the gesture
  cannot commit it early. Delayed AppKit clip movement restores the takeover
  position instead of moving the anchor.

## State machine

```mermaid
stateDiagram-v2
    [*] --> Settled
    Settled --> Scrolling: scroll input
    Scrolling --> Scrolling: offset changes
    Scrolling --> Settling: no input for settle delay
    Settling --> Scrolling: input resumes
    Settling --> PreviewIdle: debounce expires
    PreviewIdle --> Scrolling: scroll input
    PreviewIdle --> Syncing: demand sync
    Settled --> Syncing: navigation, zoom, resize, or tab switch
    Syncing --> Settled: PDFView ready and generation current
    Syncing --> PreviewIdle: handoff failed after retry
    Syncing --> Scrolling: input resumes / generation changes
```

- `Settled`: native view visible and authoritative; overlay offset and native
  clip agree; previews hidden.
- `Scrolling`: native view frozen; offset changes; previews visible; rasters
  requested with direction-aware lookahead.
- `Settling`: input stopped; previews remain while a short debounce allows an
  immediate restart.
- `PreviewIdle`: previews remain and the native view stays frozen. No PDFKit
  sync starts until a demand. Toolbar, page label, Contents selection, and the
  persisted anchor follow the logical offset.
- `Syncing`: a demand sync captured a target; the native clip is moved under
  opaque previews. Confirmed readiness allows the swap. A failed attempt and its
  single retry return to `PreviewIdle` at the current offset.
- Input during `Settling` or `Syncing` increments the generation and returns to
  `Scrolling` without waiting for PDFKit.

The settle delay is a single production constant, currently 120 ms. It only
decides when to enter `PreviewIdle`; it never starts a handoff, and it is not
configurable through the environment.

`scroll_session` takes a monotonic millisecond clock: the adapter calls `tick`
after input stops and `poll` once per run-loop turn during a handoff. Each retry
has a distinct attempt identity. Input, revision, and layout changes invalidate
pending targets; failure preserves the offset. The completion callback reports
success or failure so the adapter can reveal the native view or discard pending
interaction and report a nonfatal error.

Runtime counters such as cache bytes, rendered crops, and displayed pages are
exposed for tests and diagnostics only.

## Coordinates and anchors

- `preview::Point`: canonical top-left document point, y increasing downward.
  AppKit flipped/unflipped conversion happens only in the adapter.
- `preview::PageLayout`: page index, crop rect, rotation, backing scale; captured
  once after layout with `CapturePreviewLayouts`, never queried during scrolling.
- `preview::Geometry`: sorted, nonoverlapping page rows; logarithmic visible
  lookup plus the number of intersecting pages; clamping at document edges;
  anchor round trips that preserve inter-page gaps.
- `preview::Anchor`: page plus normalized within-page position, captured from the
  logical offset rather than polled from PDFKit during scrolling.

All arithmetic is in points; backing-pixel rounding happens only when placing
layers or sizing rasters. A handoff preserves the unrounded logical offset and
rounds only when writing the final clip origin. The adapter also captures
PDFKit's ancestor coordinate transform because PDFKit zoom changes clip bounds,
not always the document view's frame-to-bounds ratio.

## Synchronization and readiness

`SyncController` is the only code that moves the native clip while a document is
open. A demand sync:

1. Captures the target and verifies it is inside document bounds.
2. Writes the clip origin.
3. Polls readiness each run-loop turn, requiring two successive polls that
   belong to the active attempt, generation, revision, layout, and target origin.
4. Adds one run-loop turn, then hides the preview. Tile refinement may continue
   after the swap.
5. On timeout (250 ms per attempt), keeps previews visible and allows one retry
   on a later turn. A changed scale or layout rebuilds geometry and uses the same
   single retry.

A deferred pass then fixes the native page's pixel phase under the preview. It
only translates PDFKit's view while PDFKit still shows the sync's document,
scale, and target origin: those measurements place the target page somewhere
else once the clip has moved, and applying them would shift the whole native
surface by up to a page. A target that moved keeps its own alignment, and the
next sync captures fresh frames.

Demand sources are non-scroll actions: a page click, selection, link, context
menu, accessibility request, Back/Forward, Contents, page entry, zoom, Fit
Width/Fit Page, viewport resize, tab switch, window deactivation, reload, or
close. Stopping a scroll never starts a sync.

A demanded click synchronizes at the clicked offset and then replays the click to
the native view after a successful handoff, provided the pointer has not moved.
Select Text presses are never swallowed: the native viewport is scrolled onto
the visible content first and the press reaches PDFView in the same event, so
PDFKit can track the selection inside `mouseDown`. A press that arrives while a
sync is in flight is forwarded as well, because that sync has already moved the
native viewport. Only `Scrolling` and `Settling` spend a press on stopping the
scroll. Browse presses always start on the first movement.

### Readiness evidence

`pdfkitReadiness` measured four candidate signals with a ScreenCaptureKit oracle
(200-page synthetic document, 900×760 window, macOS 15.7.9/arm64, ~60 Hz). Times
are milliseconds after the clip origin was written:

| Scenario | First complete frame | `pageContents` | `tileDrawn` | `visiblePages` |
| --- | --- | --- | --- | --- |
| cold jump | 9.2 – 20.0 | 4.2 – 4.7 | 7.5 – 7.7 | 4.3 – 4.8 |
| cached return | 4.8 – 21.2 | 11.6 – 13.7 | 10.7 – 13.8 | 3.7 – 4.2 |
| two-page viewport | 19.7 – 24.8 | 7.7 – 14.0 | 9.4 – 18.5 | 7.7 – 14.1 |

`visiblePages` is geometric and does not prove drawability. `tileDrawn` misses
pages PDFKit keeps drawn. `pageContents` alone produced false negatives at low
zoom, where tiles completed while layer `contents` stayed nil. The resolved
signal is **drawablePages**: for every page intersecting the viewport, a PDFKit
page layer whose subtree holds image contents, or a completed tile draw since the
attempt began. Draw evidence is preserved across the single retry, then verified
against the active attempt and target. The probe waits for the adapter to settle
(no queued navigation, sync, or handoff) before writing the clip origin; a
deferred pass that ran afterwards would measure the target page at the probe's
origin and stall PDFKit while correcting the surface. The probe installs no
observers and is
shared per view so diagnostic callers cannot replace the production draw
callback. The 250 ms budget is 10–60× the observed requirement on the measured
hardware.

`pdfkitReadiness` verifies the signal against presented frames: no captured frame
displayed more than one presented frame after a fire may still show the previous
surface. That one frame is physical, not slack. The probe observes a page as
drawable when PDFKit sets the tile's contents, before the enclosing
`CATransaction` commits; a composite already in flight when the commit lands
still contains the previous surface, and it is the same single run-loop turn the
handoff spends before hiding the preview. The oracle measures that frame against
the cadence the display actually produced (the median captured frame spacing,
never below the nominal maximum refresh) so a slower presentation rate cannot
turn one in-flight composite into a false positive. A failing run prints the
whole captured timeline — display time, page-color share, sample status, and
whether the frame was drawn — because the verdict usually turns on one frame's
phase.

## Rasters and cache

`PageRasterSource` opens its own copy of the document on a worker queue and
shares the immutable bytes with the reader. Visible pages are requested before
direction-aware lookahead; requests are canceled when their page set, generation,
scale, color space, or inversion changes, but moving within already-requested
pages does not restart rasterization. Main-thread completions check the request
and generation.

- The preview cache holds at most 128 MiB of estimated pixel payload, with
  accounting for IOSurface row padding. Displayed layers retain their pixels
  independently, and AppKit memory-pressure events purge offscreen entries.
- A whole page raster is limited to 8 Mpx and 4094 px per side. A page that
  would exceed the budget is drawn downscaled and stretched, which would soften
  zoomed text.
- To keep zoomed text sharp, the reading area gets a second layer with a
  device-resolution crop covering the viewport plus a margin, snapped to a grid
  in page space. Moving within the margin reuses the crop; the page raster still
  covers everything outside it while a crop is pending. Crops are tiled at 1024
  px with a 24-tile per-page budget, so scrolling renders newly exposed strips and
  a late repair affects a small patch.
- Rasters carry the effective page color, so paper never flashes white in
  Inverted mode. A failed raster shows the correct paper color and is retried
  once; repeated failure requests a fallback sync after scrolling stops.

## Selection, links, and appearance

- While previews are up, PDFKit remains the selection owner. `PreviewHost`
  mirrors `currentSelection` into the preview until the handoff after the
  gesture, and line rectangles are captured in page-relative coordinates so they
  stay with the page as it moves.
- PDFKit ignores a press inside the current selection's bounds, and multiline
  selection bounds include the unselected remainder of the first and last lines,
  so the view clears the selection first (Shift-click excepted) to keep that
  press starting a new selection.
- Selection highlight color and blend are resolved in one place so previews and
  native pages cannot drift; see [rendering.md](rendering.md).
- Appearance changes update preview rasters without rebuilding PDFKit during
  active scrolling; native drawing is refreshed under stationary previews when a
  handoff is demanded.
- Resize, navigation, zoom, activation, and revision changes rebuild geometry or
  request a controlled handoff. Resize and interactive-zoom previews derive the
  scroll position from the logical anchor, not from PDFKit's frozen clip, and
  keep following that anchor while the drag runs.

## Failure handling

- Missing raster: paper color, keep scrolling, request again.
- Unsupported page geometry: paper, marked as not previewable.
- Failed handoff after retry: return to `PreviewIdle` at the current offset, keep
  available rasters, label visibly missing pages, report a nonfatal error, and
  discard any queued click replay. Scrolling can resume and a new demand can
  start a fresh sync.
- Stale layout: discard stale page layouts and rebuild from current native
  geometry.
- Overlay or native view failure: report a nonfatal error and attempt to restore
  the native view at the last known anchor, revealing it only if readiness is
  confirmed.

## Performance budgets and measurements

Measured on a 2304 × 1296 logical, 2× backing, 120 Hz external display and a
1440 × 932, 2×, 60 Hz built-in display, macOS 15.7.9/arm64, Qt 6.11.2, with the
16,825-page ARM manual and the 5,332-page A64 manual:

- Active scrolling: no main-thread work proportional to page count; input and
  layer updates target ≤2 ms p95.
- No frame gap above 16.7 ms p99 during normal motion, and none above 33.3 ms
  except when the OS pauses the display link or occludes the app.
- Raster work runs off the main thread; the main thread only consumes completed
  rasters.
- A demand sync may block up to 250 ms, but only under stationary opaque
  previews and only for a non-scroll action; it must never overlap scrolling.

Final results, 18 profiles per manual covering both appearances, both directions,
fast and slow movement, narrow windows, and ramped high-speed travel:

| Run | Input p95, worst profile (ms) | Frame-gap p99, worst profile (ms) | Maximum frame gap (ms) | Peak cache (MiB) | Result |
| --- | ---: | ---: | ---: | ---: | --- |
| ARM, first DisplayTime run | 0.726 | 15.523 | 20.898 | 125.875 | Pass |
| ARM, final repeat | 0.727 | **19.597** | 25.201 | 125.875 | **Fail**, profile 15 p99 > 16.7 ms |
| A64 | 0.742 | 16.094 | 21.075 | 128.000 | Pass |
| Limit | 2.000 | 16.700 | 33.300 | 128.000 | Required |

Per-profile values are in [scrolling-metrics.csv](scrolling-metrics.csv).
Frame gaps use `SCStreamFrameInfoDisplayTime` (when WindowServer displayed the
frame), not sample-buffer delivery time. Cache accounting includes IOSurface row
padding. The native clip stays stationary with zero native bounds notifications
in every profile.

Known gaps, retained rather than waived:

- Repeated-run consistency of the p99 budget is open: the ARM repeat misses only
  profile 15, and no evidence establishes an OS pause or occlusion.
- Physical momentum, Mos, and trackpad smoothness are manual checks; synthetic
  wheel events with scroll/momentum phases did not move even a plain
  `NSScrollView`.
- The readiness probe and pixel comparisons were not re-run on the ARM manual
  after the legacy page-layer instrumentation was deleted, and they do not cover
  inverted appearance, selection, or find highlights.
- Frame capture granularity is one display interval, so a blank frame replaced
  within one interval is unobservable.

## Verification

Automated on macOS (interactive suite):

- `preview_state_machine`: coordinate and anchor round trips, edges,
  pause/restart, readiness retry and timeout, generation invalidation, and
  layout/geometry invariants.
- `preview_surface`: asynchronous raster delivery, inverted paper, invalidating
  queued delivery, missing-page messages, overlay lifecycle, dark page edges,
  selection highlight after scroll and across rendering modes, Select Text from
  previews including double click and replacing a selection, page number during
  wheel scrolling, low-zoom native handoff, scrolling into middle-drag zoom,
  momentum zoom, Command-wheel zoom, interactive zoom sharpness, anchor, edges,
  and raster reuse.
- `preview_text_handoff`: viewport-edge, fractional-zoom, high-zoom, and
  end-of-document text handoffs.
- `adapter_foundation`: `zoom`, resize anchors and pixel handoffs, live resize for
  fit width/manual/fit page/Contents divider/after scroll, sharp zoomed crops,
  Browse pan and cursor, link cursors, rendering pixels, page-image budget, late
  thumbnail, high-zoom scroll previews, and `pdfkitReadiness`.
- `largeDocumentAcceptance`, `scrollingPixels`, `fastInvertedScrolling`,
  `invertedPageTransitions`, `scrollingBetweenSwipes`,
  `scrollingAcrossPageGap`, `scrollingPastPrefetchedPages`, `sustainedScrolling`
  (opt-in with `MYPDFVIEWER_TEST_PDF`): large-manual pixel, blank-frame, and
  performance checks. `MYPDFVIEWER_CAPTURE_DIR` saves failed captures.

The pixel checks compare backing-resolution captures against the same page drawn
with `PDFPage drawWithBox:`, allow at most one integer pixel of registration per
axis, and require mean RGB error below 1/255. Manual scrolling, momentum,
selection/copy, links, and Preview comparisons remain manual checks.
