# Implementation specification — decoupled macOS scroll engine (v2)

## 1. Scope and authority

This specification covers the macOS reading surface only. It replaces the
current `PDFView`-driven scroll path with a dedicated scroll surface and preview
layer host. Linux/Qt PDF, file lifecycle, tabs, persistence, and the v2 feature
list are outside this document.

There are no runtime feature flags, environment switches, or parallel scroll
engines. The new path is the only path. A page-count threshold must not select
between the old and new designs. Implementation may proceed in reviewable
commits, but every commit must leave one production scroll path.

The existing wheel-prestart fix is transitional. Once the overlay scroll surface
owns input, the prestart hook and the `scrollClip_` bounds-notification
suppression are removed rather than retained as fallbacks.

## 2. Problem statement

Moving `PDFView`'s clip during scrolling makes PDFKit run page visibility and
layout work on the main thread. Trace evidence from the 5,332-page A64 manual:

- PDFKit scheduled `PDFDocumentView _updateVisibility` roughly 0.8 s after a
  wheel scroll began and blocked the main thread for 210–220 ms.
- At each stop/start boundary, re-enabling bounds notifications took 10–19 ms.
  Restarting shortly afterward produced 30–35 ms frame gaps, and a deferred
  PDFKit visibility pass could land on the restart with a ~220 ms gap.
- PDFKit page notifications during active scrolling produced 19–22 ms frame
  gaps; the Qt toolbar/outline update itself took only 0.2–1.4 ms.
- The blocking work is AppKit/PDFKit main-thread work. It cannot be moved to a
  background thread.

The structural fault is that the same view both renders the document and owns
the scroll position. The fix separates those responsibilities.

## 3. Goals and non-goals

### Goals

- Keep `PDFView` stationary while the user is actively scrolling.
- Scroll prepared page layers through a dedicated surface on the main thread.
- Keep page rasterization and PDF parsing off the main thread.
- Make PDFKit catch-up happen only at a safe handoff, hidden behind previews.
- Preserve native wheel/trackpad momentum, scrollbars, zoom, selection, links,
  navigation, appearance, tabs, persistence, and reload behavior.
- Remove the page-count heuristic and the old bounds-notification suppression.

### Non-goals

- Reimplementing PDF text layout, selection, or link hit-testing.
- Background-thread use of `PDFView`, `NSView`, or AppKit layout.
- Changing Linux behavior or the document/tab/session model.
- Adding text search, editing, annotations, or new page layouts.

## 4. Invariants

1. `PDFView` and its document view never move while the scroll session is
   `Scrolling`.
2. Only the main thread mutates AppKit views, layers, and PDFKit state.
3. The visible page geometry in the preview host matches PDFKit's crop-box
   geometry, scale, rotation, and pixel alignment at the current zoom.
4. At every transition to `Settled`, the PDFView clip and the logical scroll
   offset describe the same document position.
5. A stale handoff must never move a newer scroll position. Every asynchronous
   result carries the session generation it belongs to.
6. PDFView is revealed only after it is confirmed drawable at the current
   target. A failed handoff leaves the preview surface visible at the logical
   offset, with an explicit error for any visible page that has no raster.
7. No user-visible scroll work blocks on PDFKit visibility, layout, or page
   rasterization.

## 5. Architecture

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

### 5.1 Frozen PDFView

`PDFView` remains in the native hierarchy and remains authoritative when
settled. It owns the `PDFDocument`, selection, links, find results, accessibility,
and native page interaction. Its clip is not moved by user scrolling.

- PDFView's scrollers are disabled permanently; the overlay scroll view owns the
  only visible scrollers.
- While `Scrolling`, `Settling`, `PreviewIdle`, or `Syncing`, PDFView is covered
  by `PreviewHost`. It may be hidden or left visible behind opaque previews; it
  must not receive input.
- While `Settled`, `PreviewHost` and the overlay are transparent to page clicks;
  PDFView receives selection, link, and context-menu events normally.
- PDFView is moved only by `SyncController` on a demand sync, explicit
  navigation, zoom, resize, or document replacement.

### 5.2 PreviewHost

`PreviewHost` is an `NSView`/`CALayer` sibling above PDFView, not a sublayer of
PDFView's document view. It owns the prepared page layers:

- page layers are positioned from the current logical offset;
- paper background follows Normal/Inverted mode;
- pages render from `PageRasterPipeline` output, never by blocking on PDFKit;
- page layers use the same crop-box geometry and backing scale as PDFView;
- the host is opaque while active, so PDFView's stale drawing cannot show
  through;
- when settled and PDFView is ready, the host is hidden without animation.

`PreviewHost` must not observe or mutate PDFKit's private page layer tree. The
existing KVO on `contents`/`sublayers` belongs to the old design and is removed.

### 5.3 Overlay scroll surface and input router

The overlay is a transparent `NSScrollView` with a transparent document view
whose logical content size equals the PDF document at the current scale. A
small `ScrollInputRouter` sits in front of AppKit dispatch.

- The router consumes wheel, trackpad, momentum, rubber-banding, and scrollbar
  input before PDFView receives it, and forwards those events to the overlay.
- The overlay is the authoritative `ScrollOffset` for wheel, trackpad, scrollbar,
  and keyboard scrolling.
- Its scrollers remain visible in every state so scrollbar geometry does not
  change when previews appear or disappear.
- In `Settled`, PDFView handles page clicks, text-selection drags, links, and
  context menus. Browse-mode drag panning updates the overlay offset through
  the same scroll path as wheel and trackpad input.
- In `Scrolling`, a page click stops momentum and is consumed; link and selection
  activation waits until the view is synchronized.
- PDFView's own scrollers are always hidden; the layout must account for the
  overlay's scroller inset in every state.

### 5.4 ScrollSession / SyncController

A single state machine owns:

- the current logical offset and viewport;
- the session generation;
- which page layers are visible and which rasters are requested;
- when PDFView may be moved;
- cancellation and resynchronization after resumed input.

### 5.5 PageRasterPipeline

The existing background PDF document and raster queue are retained, but they
serve `PreviewHost` rather than PDFView's layer tree.

- Requests are keyed by revision, page index, scale, color space, and inversion.
- Visible pages are prioritized; direction-aware lookahead is prefetched.
- Requests are cancellable when the viewport or generation changes.
- The cache is bounded; offscreen entries are evicted under memory pressure.
- A missing raster shows the correct paper color, never a blank/white flash.
- Unsupported pages or raster failures fall back per section 12; they never
  block the scroll loop.

## 6. State model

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

- `Settled`: PDFView is visible and authoritative; overlay offset and PDFView clip
  agree; previews hidden.
- `Scrolling`: PDFView frozen; overlay offset changes; previews visible; page
  rasters requested with lookahead.
- `Settling`: input stopped; previews remain; a short debounce allows immediate
  restarts to continue without any PDFKit handoff.
- `PreviewIdle`: previews remain visible and PDFView stays frozen. The controller
  starts no PDFKit sync until a new demand. The toolbar, page label, outline
  selection, and persisted anchor update from the logical offset.
- `Syncing`: a demand sync has captured a target; PDFView is moved to it while
  previews cover the viewport. Confirmed readiness allows the swap. If the
  attempt and its retry fail, the session returns to `PreviewIdle`.
- Any input during `Settling` or `Syncing` increments the generation and returns
  to `Scrolling` without waiting for PDFKit.

`settleDelay` is a single constant in the production code, initially 120 ms. It
only decides when to enter `PreviewIdle`; it never starts a PDFKit handoff. It is
not configurable through environment variables.

## 7. Coordinates and data

- `DocumentPoint`: canonical top-left document coordinate in points, y increasing
  downward. Conversion to/from AppKit's flipped/unflipped document view happens
  only in the adapter.
- `ScrollOffset`: `DocumentPoint` at the top-left of the viewport.
- `Viewport`: viewport size in points.
- `PageLayout`: page index, crop-box rect in document coordinates, rotation, and
  backing scale, valid for the current PDFView layout.
- `SessionGeneration`: monotonically increasing integer for cancellation.
- `ScrollAnchor`: page index plus normalized within-page position, used for
  persistence and handoff. It is captured from the logical offset, not by polling
  PDFView during scrolling.
- `PreviewRequest`: revision, page, target scale, color space, inversion, and
  generation.

All arithmetic uses points; backing-pixel rounding occurs only when placing
layers or computing raster sizes. A handoff must preserve the unrounded logical
offset and only round when writing the final clip origin.

## 8. Scroll lifecycle

### Start

1. First wheel/trackpad/scrollbar input increments the generation.
2. From `Settled`, capture the PDFView clip as `ScrollOffset` and viewport.
   When resuming from previews, use the overlay's current offset and viewport.
3. Show `PreviewHost`; ensure visible page geometry and rasters are requested.
4. Move PDFView's scrollers out of the way and transfer input to the overlay.
5. PDFView remains at the captured position for the rest of the session.

The overlay must begin before AppKit/PDFKit processes the first movement. This is
the architectural replacement for the wheel-prestart hook.

### Active

- Overlay offset changes drive preview page placement every frame.
- Visible pages are updated immediately; lookahead rasters are queued.
- The main thread performs only offset math, layer placement, and cache lookup.
- PDFKit is not asked to update visibility or lay out pages.

### Settle and preview idle

1. After `settleDelay` without input, enter `PreviewIdle`.
2. Keep previews visible and PDFView at its last synchronized position.
3. Do not re-enable bounds notifications or run PDFKit visibility work.
4. Update toolbar, page label, outline selection, and persisted anchor from the
   logical offset.
5. If input resumes, return directly to `Scrolling` from the current logical
   offset. There is no `finishScroll()`/`beginScroll()` cycle and no PDFKit
   catch-up between short pauses.

`PreviewIdle` may last indefinitely while the reader is active. PDFView being
stale is acceptable because previews cover the viewport and all reading chrome is
driven by the logical offset.

### Demand sync

PDFView is synchronized only when something other than scrolling needs it:

- a page-area click, selection, link, context menu, or accessibility request;
- Back/Forward, TOC, page entry, or explicit navigation;
- zoom, Fit Width/Fit Page, or viewport resize;
- tab switch, window deactivation, reload, or close;
- a failure that requires PDFKit to draw a page directly.

A demanded click first synchronizes at the clicked offset, then replays the click
to PDFView after a successful handoff if the pointer has not moved. A sync must
never be started merely because scrolling stopped.

PDFKit's catch-up may block the main thread for up to a few hundred milliseconds.
This is acceptable only when it is demanded by a non-scroll action and while the
preview is stationary and opaque. It must never overlap active scrolling.

## 9. PDFView synchronization

`SyncController` is the only code allowed to move PDFView's clip while a document
is open.

- Before moving, it verifies the target remains inside the document bounds.
- It applies the clip origin, then waits for PDFKit's page views and temporary
  page images for the target, plus one run-loop turn. The readiness wait is
  initially 250 ms per attempt. On timeout, keep the preview visible and allow
  one retry on a later run-loop turn, provided the target is still current.
- "Ready" means PDFKit has laid out the target pages and has a drawable
  representation of every visible page. Before hiding the preview, verify that
  readiness belongs to the active attempt and still applies to the current
  generation, document revision, layout, and target clip origin. Tile refinement
  may continue after the swap.
- If PDFView's scale/layout changed during the handoff, discard the target,
  rebuild page geometry, and use the same single retry for the rebuilt target.
- The handoff is not cancellable once PDFKit starts synchronous work, so the
  generation is checked immediately before and after the move. If it changed,
  previews stay visible and the session returns to `Scrolling`.

Explicit navigation, TOC jumps, page entry, link activation, zoom, resize, tab
activation, window deactivation, and reload all force a controlled sync or cancel
the session before changing PDFView. Ordinary scroll stopping does not.

## 10. Interaction semantics

### Selection, links, and context menus

- In `Settled`, PDFView handles selection, links, and menus normally.
- In `Scrolling`, a click stops momentum and is consumed; it does not activate a
  link or start a selection.
- In `PreviewIdle`, a page click requests a demand sync at the click position and
  is replayed to PDFView once the target is ready. The preview remains visible
  until then.
- In `Syncing`, further clicks are ignored until the state resolves.
- A selection or find highlight that exists when scrolling starts is hidden with
  PDFView during the session and restored at `Settled`. The document selection
  state itself is preserved.
- Text selection, link activation, and accessibility inspection require a
  settled viewport.

### Keyboard and scrollbars

- Page Up/Down, Home/End, Space, and arrow keys scroll the overlay while active.
- Scrollbar dragging uses the overlay; scroller position always reflects the
  logical offset.
- When settled, keyboard events that do not scroll are delivered to PDFView.

### Zoom and resize

- Pinch, Cmd-wheel, and middle-drag zoom end any active scroll session and sync
  first, or use the existing resize-preview path while previews cover the change.
- Fit Width/Fit Page recompute the overlay content size from the final viewport,
  including the overlay scroller inset.
- Resizing settles the current offset, rebuilds page geometry, and reapplies the
  same anchor after layout.

### Appearance

- Preview paper and page pixels use the effective appearance mode.
- Changing appearance while active keeps the current offset and previews; it
  must not reattach or rebuild PDFView during the scroll session.
- At sync, PDFView uses the same appearance, so the swap does not flash.

## 11. Navigation, tabs, and persistence

- Ordinary scrolling never pushes navigation history.
- Back/Forward, TOC, page entry, and internal links capture the departure anchor
  from the logical offset, then perform a controlled sync/navigation.
- Switching tabs ends the session on the old tab and restores the new tab at its
  saved anchor. No preview from one tab may outlive its tab.
- Persistence captures `ScrollAnchor` from `ScrollOffset` when entering
  `PreviewIdle` and on checkpoint. It must not call PDFKit page-visibility APIs
  on every wheel event.
- Reload or revision replacement increments the generation, discards previews
  and raster requests for the old revision, and restores the saved anchor after
  the new document is ready.

## 12. Failure and degradation

- Missing raster: show the page's paper color; keep scrolling; request again.
- Unsupported page geometry: show paper and mark the page as not previewable.
- Repeated raster failure: request a sync at the current offset so PDFView can
  draw the page. Enter `Settled` only when the readiness check succeeds.
- Failed PDFKit handoff after the retry: end the attempt and return to
  `PreviewIdle` at the current logical offset. Keep available rasters visible and
  show a page-unavailable message wherever a visible page has no raster. Report
  the sync failure as a non-fatal error and discard any pending click replay or
  other page interaction. Scrolling can resume immediately. A new demand can
  start a fresh sync.
- PDFView scale/layout mismatch: discard stale page layouts and rebuild from the
  current PDFView geometry.
- Overlay or native view failure: report a non-fatal error and attempt to restore
  PDFView at the last known anchor. Reveal it only if readiness is confirmed.
  If neither surface can display the viewport, show the error in the pane.

## 13. Performance budgets

Measured on the 5,332-page A64 manual and the 16,825-page ARM manual at 120 Hz:

- Active scrolling: no main-thread work proportional to total page count; input
  and layer updates target ≤2 ms p95.
- Active scrolling: no frame gap above 16.7 ms p99 during normal motion; no gap
  above 33.3 ms except when the OS pauses the display link or the app is
  occluded.
- Preview raster work: entirely off the main thread; main thread only consumes
  completed rasters.
- Demand sync: may block up to 250 ms, but only while the viewport is covered by
  static previews and the sync was requested by a non-scroll action. It must not
  overlap active scrolling.
- Memory: bounded preview cache; visible pages and immediate lookahead retained;
  offscreen pages evicted under pressure.

## 14. Testing and acceptance

### Automated

- State-machine tests: start, stop, immediate restart, short pause, cancellation
  during `Settling` and `Syncing`, stale generation, timeout, zoom during scroll,
  resize during scroll, tab switch, reload.
- Coordinate tests: flipped/unflipped mapping, crop-box/rotation geometry,
  backing alignment, anchor round trips, document edges.
- Adapter tests: preserve and extend `sustainedScrolling`,
  `scrollingBetweenSwipes`, `scrollingAcrossPageGap`,
  `scrollingPastPrefetchedPages`, `preparedScrollPagePixels`, and
  `highZoomScrollPreviews`.
- New tests: first wheel begins on the overlay before PDFView moves; no PDFKit
  visibility work occurs during `Scrolling`; scroll input resumes from
  `Settling` or `PreviewIdle` at the same logical offset without moving PDFView;
  demand-sync cancellation preserves offset.
- Handoff failure tests: readiness on the retry permits the swap; two timeouts
  retain previews at the same offset, show a message for missing rasters, and
  discard the queued click. Late readiness from a failed or superseded attempt
  cannot reveal PDFView. Scrolling can resume and a new demand can sync.
- Frame capture: assert no >33 ms gap during active scrolling on the ARM manual;
  handoff gaps are allowed only while previews are opaque.

### Manual

- Physical external mouse with Mos and physical trackpad on the 120 Hz external
  display and the built-in display.
- Start, stop, immediate restart, sub-second pause, long pause, reverse direction,
  page-gap traversal, high zoom, fit width, inverted mode.
- Compare side by side with Preview on the same pages.
- Verify selection, copy, links, context menus, TOC, page entry, Back/Forward,
  tab switching, resize, reload, and dark/light appearance.

### Visual acceptance

- No white/blank flash, page jump, scale change, or misaligned text at handoff.
- Preview page pixels match PDFView's crop, rotation, inversion, and density.
- Scrollbar position and size remain stable across state changes.

## 15. Implementation order

1. **Validate PDFView readiness.** Use the existing drawing override in
   `ReadOnlyPDFView` to test a candidate readiness signal against captured
   handoff frames. Check a cold jump, a return to cached pages, and a viewport
   spanning two pages. Confirm that every visible page is drawable when the
   preview is removed. Resolve any inconclusive results before switching
   production input. The timeout bounds the wait described in section 9.
   Resolved: [readiness.md](readiness.md) selects the page-contents check and
   records cold, cached, and two-page measurements.
2. **Build and test the preview surface and state machine.** Reuse the
   `PageRasterSource` worker and existing bitmap code for a sibling
   `PreviewHost`. Build the logical page geometry and bounded raster cache,
   then implement `ScrollSession` and `SyncController`. Test coordinate and
   anchor round trips, pause and restart, generation changes, retry success,
   and repeated timeouts. Keep the new components off the production input
   path until the cutover. Components and adapter contracts are documented in
   [preview-components.md](preview-components.md).
3. **Switch production scrolling in one commit.** Install the overlay
   `NSScrollView` as the sole scroll surface for every document size. Route
   wheel, trackpad momentum, scrollbar, keyboard, and Browse-mode drag input
   through it. Drive page labels, outline selection, and saved anchors from
   the logical offset. Route native clip moves through `SyncController` and
   connect selection, links, zoom, resize, appearance, navigation, tabs, and
   revision changes to the state machine. Remove `scrollClip_` suppression,
   the wheel-prestart hook, the page-count gate, and PDFKit layer KVO in the
   same commit. Production integration and adapter contracts are documented
   in [preview-components.md](preview-components.md).
4. **Run acceptance checks before packaging.** Run CTest and the adapter's
   pixel and sustained-scroll cases listed in section 14. Measure the section
   13 budgets on both large manuals at 120 Hz. Verify the short-pause restart
   with a physical mouse and trackpad and complete the interaction and visual
   checks in section 14 before packaging v2. Progress and reproducible commands
   are recorded in [acceptance.md](acceptance.md).

## 16. Explicitly removed behavior

- Moving `PDFView`'s clip during ordinary scrolling.
- `postsBoundsChangedNotifications` suppression as the scroll strategy.
- `canPrepareScroll()`/`largeDocumentPages` choosing a different scroll path.
- Watching PDFKit's page layer tree for contents/sublayer changes.
- Re-enabling bounds notifications synchronously at a 160 ms idle timeout.
- Any environment variable or hidden toggle that selects scroll behavior.

## 17. Open engineering questions

These are implementation validation items, not product decisions:

- Whether the overlay can share AppKit's native scroller appearance closely
  enough without custom drawing.
- Which PDFKit readiness signal reliably identifies drawable pages in cold and
  cached handoffs. Validate it in the first implementation step. Resolved:
  page layers of every viewport page carrying image contents, together with one
  run-loop turn; see [readiness.md](readiness.md).
- Whether selection can be rendered over the preview host during active scroll;
  until then, selection is hidden and restored at settle.
- Whether the page-raster cache can meet memory limits on the 16,825-page manual
  without dropping visible pages.
