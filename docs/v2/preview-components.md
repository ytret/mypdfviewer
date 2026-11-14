# Preview components and production adapter (steps 2–3)

The macOS production input path uses `OverlayScrollView` for every document
size. Its flipped document view owns the logical offset; native scrollers are
disabled. `PreviewHost` is an opaque sibling between PDFView and the overlay.
Wheel input starts previews before AppKit moves the overlay, keyboard scrolling
and Browse panning use the same offset, and scrollbar hits remain interactive.

`scroll_session.{h,cpp}` contains canonical top-left coordinate conversion,
continuous-page geometry, gap-preserving normalized anchors, `ScrollSession`,
and the callback-based `SyncController`. Geometry is captured once after layout
with `CapturePreviewLayouts`, not queried from PDFKit on scroll frames. Visible
page lookup is logarithmic plus the number of intersecting pages. Layout rows
must be ordered and nonoverlapping (the current continuous vertical layout).

The controller takes a monotonic millisecond clock. The adapter calls `tick`
after input stops and `poll` once per run-loop turn during a demand handoff.
Stopping enters preview idle after 120 ms and never initiates synchronization.
Demand actions can end active scrolling. A handoff requires readiness on two
successive polls, checks the full target identity, and retries once on a later
turn after 250 ms. Each retry has a distinct attempt identity. Input, revision,
and layout changes invalidate pending targets; failure preserves the offset.
The completion callback reports success/failure so the adapter can reveal the
native view or discard pending interaction and report a nonfatal failure.

`PreviewHost` owns opaque paper layers independently of PDFKit. It uses the
existing worker-owned `PageRasterSource` and bitmap/IOSurface helpers, with a
crop/rotation-aware rendering entry point. Visible pages precede directional
lookahead. Requests are canceled when their page set, generation, scale,
color profile or inversion changes; merely moving the same pages does not
restart rasterization. Main-thread completions check request and generation.
The cache holds at most 128 MiB of estimated pixel payload; displayed layers
retain their pixels independently. `purgeRasterCache` releases offscreen cache
ownership under memory pressure. A failed handoff labels missing pages.

The adapter captures PDFKit's ancestor coordinate transform as well as page
crop rectangles: PDFKit zoom changes clip bounds, not necessarily the document
view's frame-to-bounds ratio. Canonical geometry includes centering padding.
Only the sync move callback writes the native clip, with backing alignment and
clamping; logical offsets retain their precision. The readiness callback checks
document, scale, target origin and `pageContents`. Two polls provide the extra
run-loop turn. A failed handoff retains previews, reports a nonfatal error, and
discards queued clicks. A press that cannot be forwarded (no usable layout
geometry yet) is replayed only after readiness and only if the pointer has not
moved. Resumed input cancels the pending attempt.

Select Text presses are never swallowed while previews are up. PDFKit hit-tests
its own layout, so the native viewport is scrolled onto the visible content
first, and the press reaches PDFView in the same event; PDFKit then tracks the
selection inside `mouseDown`, and `PreviewHost` mirrors `currentSelection` into
the preview until the handoff that follows the gesture. A press that arrives
while a sync is in flight is forwarded as well, because that sync has already
moved the native viewport: a double-click must not lose its second click. Only
the scrolling and settling states still spend the press on stopping the
scroll. PDFKit ignores a press that falls inside the current selection's
bounds, and a multiline selection's bounds include the unselected remainder of
its first and last lines, so the view clears the selection first (shift-click
excepted) to keep that press starting a new selection. Browse presses are never
swallowed either; only a queued click replay owns the next press, so a drag
always starts with the first movement.

Resize, navigation, zoom, activation and revision changes rebuild geometry or
request a controlled handoff. The resize and interactive-zoom previews derive
the scroll position from the logical anchor rather than from PDFKit's frozen
clip, and the resize preview keeps following that anchor while the drag runs,
so preview-idle PDFView cannot make them show an older reading position.
Appearance changes update the worker requests without rebuilding PDFView during
active scrolling; native drawing is refreshed under stationary previews when a
handoff is demanded.

Page rasters are bounded by a raster budget (8 Mpx, 4094 px per side); a whole
page that would exceed it is drawn downscaled and stretched, which softens
zoomed text. While previews are up, the reading area of such a page is refined
by a second layer holding a device-resolution crop, positioned above the page
raster. The crop covers the viewport plus a margin and is snapped to a grid in
page space, so moving within the margin reuses it instead of rendering per
scroll step, and the page raster still covers everything outside it while a
crop is pending. Native selection remains
on the PDFDocument. Cache ownership is purged by AppKit memory-pressure events;
visible layers retain their pixels. A worker retries failed rasters once and
requests fallback synchronization after scrolling has stopped.

The former private page-layer KVO, page-count gate, bounds-notification
suppression and wheel-prestart hook have been removed. Readiness still inspects
native page image contents during handoff, as validated in `readiness.md`; it
installs no observers on PDFKit's private layers.

Validation: `preview_state_machine` covers coordinate and anchor round trips,
edges, pause/restart, readiness retry and timeout, and generation invalidation.
`preview_surface` covers asynchronous delivery, inversion paper, invalidating
queued delivery, missing-page messages and the production overlay lifecycle.
The adapter pixel and interaction suites exercise the new sibling surface.
The final macOS build and all nine CTest suites pass (81 seconds total).
Hardware acceptance, large-manual performance budgets and packaging checks
remain implementation step 4.
