# macOS zoom layout and the annotation scan

Layer: platform (macOS/PDFKit). Covers the synchronous work in `PDFView`'s scale
change, the annotation/visible-page scan that dominated it, and the cache that
removes the final zoom-session stall. Preview composition and handoff are in
[rendering.md](rendering.md); scroll synchronization is in
[scrolling.md](scrolling.md).

## Problem

Toolbar, menu, and shortcut zoom jumps are composed over the frozen native view,
so the new scale is visible before PDFKit lays the document out (see
[rendering.md](rendering.md)). That removed the per-command freeze during a
burst, but the single layout at the end still blocked the main thread for
240-490 ms at 10-20 % on the 16,825-page ARM manual. The cover hid the old scale,
not the input freeze. The goal was to remove that block, not to make the cover
more opaque.

## What the stall is

The setter stack on the manual was:

`-[PDFView _internalSetScaleFactor:]` ->
`NSNotificationCenter postNotificationName:` ->
`-[PDFView _updateAnnotations]` ->
`-[PDFPage fetchAnnotationsWithCompletion:deliveredOnQueue:]` ->
`isRectVisible:onPage:` -> `-[PDFView visiblePages]` ->
`-[PDFViewLayout visiblePagesInBounds:currentPage:]`.

A delayed pass arrives through `__NSFireDelayedPerform` ->
`-[PDFView _syncPageIndexToScrollView]` -> `_updateCurrentPageUsingViewCenter` ->
`setCurrentPageIndex:withNotification:` and reaches the same annotation chain
after the setter returns.

The expensive query is `visiblePages`. It asks the document layout for pages
intersecting the clip, and its cost grows with the document's page count, not
just the pages it returns. `_updateAnnotations` calls it once per annotation on
every page view it rescans. The total is therefore approximately:

```
visible annotations x cost(visiblePages at this document size)
```

At low zoom more pages are visible, so more annotations are rescanned and each
`visiblePages` call is also more expensive. That is why 10-20 % zoom was much
worse than 100 %.

## Measurements

The harness was a throwaway AppKit window with one `PDFView`, `autoScales = NO`,
`kPDFDisplaySinglePageContinuous`, 900 x 760 points, no previews, no Qt, and no
adapter code. `visiblePages` was overridden only to time and count the calls.
Times use `CMClockGetTime(CMClockGetHostTimeClock())`. The manual numbers were
also measured through the production adapter.

### Annotation count is the multiplier

Synthetic documents, 2,000 pages, scale 0.1 -> 0.11, page 0:

| Annotations/page | Setter (ms) | `visiblePages` calls | `visiblePages` total (ms) |
| ---: | ---: | ---: | ---: |
| 0 | 12.8 | 1 | 0.8 |
| 1 | 22.3 | 10 | 8.9 |
| 14 | 86.0 | 127 | 72.0 |
| 40 | 159.2 | 361 | 145.1 |
| 200 | 613.1 | 1,801 | 597.3 |

The same annotation density on more pages makes each scan dearer:

| Pages (14 annotations/page) | Setter (ms) | Calls | Total scan (ms) | Per call (ms) |
| ---: | ---: | ---: | ---: | ---: |
| 2,000 | 86.0 | 127 | 72.0 | 0.57 |
| 8,000 | 210.5 | 127 | 174.2 | 1.37 |
| 16,825 | 379.0 | 127 | 329.8 | 2.60 |

With zero annotations the same 16,825-page document still took 55.1 ms in the
setter, but only one scan of 4.0 ms. Page count alone is not the stall;
annotations multiply the page-count cost.

### The manual

Bare harness, page 0, scale 0.1 -> 0.11:

| Measurement | Baseline | Layout-keyed cache |
| --- | ---: | ---: |
| Setter (ms) | 1,039.7 | 23.0 |
| `visiblePages` calls | 379 | 1 |

Production adapter, page 0, scale 0.1 -> 0.2 (warm annotation caches):

| Measurement | Baseline | Layout-keyed cache |
| --- | ---: | ---: |
| Setter (ms) | 262.6 | 18.8 |
| `visiblePages` calls | 244 | 1 |
| Command -> native settled (ms) | 741-753 | 500-517 |

The settled interval still contains the 140 ms zoom deadline and the covered
handoff, so it is not a visible input block. The setter is the part that froze
input.

Eight commands 100 ms apart through the production adapter, starting at 10 %
and ending near 21 %, measured after the cache:

| Burst measurement | Result |
| --- | ---: |
| Command return p50 / p95 / max (ms) | 0.5-0.6 / 0.72-0.74 / 23.2-23.6 |
| Final PDFKit setter (ms) | 42-52 |
| `visiblePages` calls in final setter | 1 |
| Last command -> native settled (ms) | 503-535 |

One burst step was a 23 ms outlier; every other command was under 2 ms. The
final setter is now one continuous-document layout plus one scan instead of a
layout plus one scan per annotation.

## Hypotheses

- **H1, annotation pass is the whole cost: confirmed.** Cost tracks visible
  annotations, and the stack is entirely inside the scale-change annotation
  pass. Zero annotations reduce the manual setter to its 55 ms layout floor.
- **H2, page-index churn is the trigger: rejected.** On the manual at 100 %,
  1.0 -> 1.01 took 39 ms and 1.0 -> 1.2 took 43 ms; at 10 %, 0.1 -> 0.11 took
  1,040 ms. The current page did not change in the expensive low-zoom case. The
  visible page and annotation count did.
- **H3, `visiblePages` cost: confirmed.** It is O(page count) per call, and the
  annotation pass calls it once per annotation. Caching one geometric answer for
  the current layout removes the multiplication.
- **H4, switch `displayMode` around the assignment: rejected.** Single-page
  mode does make the scale setter cheap, but switching there and back cost
  55-102 ms total on the manual, still ran layout, and did not preserve the
  reading position by itself. Restoring the anchor would add more work, and the
  mode round trip changes which page views PDFKit owns. It is worse than the
  cache and more invasive.
- **H5, native view never holds the continuous layout: not pursued.** It would
  remove the remaining layout floor, but it changes the settled-authority
  contract, hit testing, links, selection, copy, and accessibility. The cache
  removes the stall without changing that architecture.
- **H6, intercept annotation fetch: rejected.** Suppressing or rewriting
  `fetchAnnotationsWithCompletion:` would alter which annotations PDFKit owns
  for links, selection, and forms. Caching the public geometric getter removes
  the expensive query without touching annotation ownership.
- **H7, different scale API: rejected.** `zoomIn:` took 873 ms and `zoomOut:`
  1,068 ms on the manual at 10 %, the same path and cost as assigning
  `scaleFactor`. There is no cheap public scale entry point.

## Fix

`ReadOnlyPDFView` overrides the public `visiblePages` getter and caches its
answer for the current layout. The key is:

- document pointer;
- `scaleFactor`;
- clip bounds;
- document-view bounds;
- `displayMode`, `displayBox`, and `displayDirection`.

`setDocument:` clears the cache. The first query after a scale or clip change
still calls PDFKit; every annotation in that pass, and PDFKit's delayed
`_syncPageIndexToScrollView` pass, reuses the same answer. The first answer was
verified to equal the post-set answer on the manual at several pages and scales.
The implementation reads no private PDFKit layout objects and changes no
annotation, page-view, or layer ownership.

This is why a setter-scoped cache was not enough: the delayed page-index pass
runs after the setter and would otherwise repeat the full annotation scan. The
layout key keeps the cache valid across that turn without keeping a stale answer
after scrolling, zooming, resizing, or changing documents.

## Verification

A regression slot, `zoomScaleReusesVisiblePages`, builds a 100-page document
with 100 link annotations per page and performs a composed jump at 10 %. It
asserts that the final scale set used at most one `visiblePages` scan, then
prints the command, setter, and settle intervals for a single jump and an
eight-command burst. With the cache disabled the same slot reports 244-254 ms in
the setter and hundreds of scans, so the assertion catches the old behavior
without relying on wall-clock thresholds.

Frame-capture assertions are not part of this slot: the final layout runs behind
a static opaque cover, and a frame-gap test cannot distinguish hidden main-thread
work from an idle static surface. Composed-frame cadence is already covered by
`toolbarZoomComposesBeforeLayout` and `pinch_zoom_metrics`.

Validation on this machine (macOS 15.7.9/arm64, built-in 1440 x 898, 60 Hz):

| Check | Result |
| --- | --- |
| 8 GUI-free CTest suites | 8/8 passed |
| `preview_surface` | 65 passed, 1 skipped (`middleZoomPixelHandoff`: fixture needs 1095 x 951) |
| `adapter_foundation` | 23 passed, 3 skipped (display too small) |
| `page_color` | passed |
| `preview_text_handoff` | 2 passed, 16 skipped (display too small) |
| `pinchZoomPerformance` | passed; commit settle 286-295 ms, unchanged |
| `toolbarZoomComposesBeforeLayout` | passed |
| `zoomScaleReusesVisiblePages` | passed with synthetic and ARM manual |

The known `lowZoomNativeHandoff(0.1-0.21)` flake did not occur in this run. No
Linux checks were possible.

## Decision

**Go.** The annotation scan was the remaining stall, and caching the public
`visiblePages` answer removes it while keeping PDFKit as the settled,
authoritative surface. The preview machinery from the previous two changes
remains the only cover and handoff path.

The residual cost is honest: PDFKit still runs one continuous-document layout
when the burst ends, 19-52 ms on the ARM manual at 10-21 %. That is below the
input-freeze scale and stays behind the cover. Removing it entirely would need
the H5 architecture: the native view would hold only the page under the reader,
our surface would own continuous composition permanently, and PDFKit would stop
owning continuous hit testing, links, selection, copy, and accessibility. That
would be a separate migration with different invariants, not a hidden switch.

The cache depends on a public PDFKit getter whose cost and call pattern are
observable but not contractual. Re-run `zoomScaleReusesVisiblePages` and the
zoom suites after macOS updates. If future code changes page-break margins or
page-break display, add those settings to the cache key.
