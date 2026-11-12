# Preview components (implementation step 2)

The production input path is unchanged. `PreviewHost` is instantiated only by
its adapter test; the overlay cutover belongs to step 3.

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

For the step 3 adapter, the move callback must clamp the target, align only the
native clip write, and reset `PdfReadinessProbe`. The readiness callback must
verify native document/layout/clip identity and use `pageContents`. Calls to
these components, callbacks, and native mutations belong on the main thread.
The adapter must cancel momentum on demand, manage click replay, rebuild on
layout changes, report failures, and wire memory pressure to cache purging.

Validation: `preview_state_machine` covers coordinate and anchor round trips,
edges, pause/restart, readiness retry and timeout, and generation invalidation.
`preview_surface` covers asynchronous delivery, inversion paper, invalidating
queued delivery, and missing-page messages. Full scrolling and frame-capture
acceptance remains part of steps 3 and 4.

Build and both new test suites pass on macOS 15.7.9. The full CTest run passed
8/9 suites; `adapter_foundation` failed its existing closed-hand cursor assertion
in `foundation`, also reproduced in isolation. Other foundation cases, including
pixel rendering, high-zoom previews and PDFKit readiness, passed. The new host
is not installed in that test's production view hierarchy.
