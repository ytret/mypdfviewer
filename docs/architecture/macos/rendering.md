# macOS rendering

Layer: platform (macOS/PDFKit). Covers page inversion, paper color, selection
highlight, zoom previews, and pixel verification. Scroll mechanics and handoffs
are in [scrolling.md](scrolling.md); the scale-change annotation scan is in
[zoom-layout.md](zoom-layout.md).

## Native rendering stays authoritative

PDFKit draws pages with its own tiles in the settled view. Qt never replaces page
rendering with another PDF engine or a persistent raster view. Prepared rasters
exist only for the scroll, resize, and zoom previews that cover the native view
until it is synchronized. Native text selection, copying, links, accessibility,
crop boxes, and continuous vertical layout are preserved.

## Inversion

Inversion is a display effect that never modifies the document. It runs inside
`ReadOnlyPDFView`'s public `drawPage:toContext:` override rather than through a
document-level Core Image filter:

- The tile context is wrapped in a transparency layer that is filled white and
  then blended with `kCGBlendModeDifference` and white, which complements
  antialiased glyph coverage without filtering a flattened document surface.
  PDFKit may draw tiles off the main thread, so the mode is read once per draw.
- Raster drawing uses the same geometry and complements the bitmap directly.
- Application controls, gutters, and scrollers keep the system theme; only page
  content is inverted. Images and diagrams are inverted too, which is accepted.

The earlier document-wide `CIColorInvert` filter was rejected: it reduced ink
weight and made text look etched, and PDFKit's own temporary page images could
appear uninverted. Inverting at the drawing hook keeps native weight and edge
contrast and uses the same path for previews.

## Paper and native page edges

PDFKit's paper fills are independent of the draw hook, and tile rounding can
expose a sliver of white paper beside inverted content. `alignNativePageEdges`
therefore:

- clips composed pages to the same whole-pixel extent the preview uses, without
  moving text;
- keeps PDFKit's full-page paper layer in sync with the effective appearance
  through a small KVO helper, because PDFKit rewrites paper colors when tiles or
  selection effects arrive;
- applies the same device grid as the raster path (`alignPageRasterTransform`) so
  glyphs snap identically on both surfaces.

This removes the white lines and rectangles that appeared during inversion and
zoom.

## Selection highlight

PDFKit paints its selection with a multiply blend: paper takes the selection
color and glyphs stay dark. Inverted paper is black with light glyphs, where
multiply paints nothing. Both surfaces resolve the highlight in
`rendering/selection_highlight.mm`:

- On inverted paper, the selection color is held at white — the identity of the
  multiply blend — so PDFKit paints nothing, and a `SelectionHighlightOverlay`
  paints the highlight beside PDFKit's page layers using the color the system
  uses on a dark surface.
- Normal paper keeps PDFKit's own highlight untouched. Both surfaces use the
  light selection color there even when the window uses dark appearance;
  inverted paper uses the dark-surface color.
- `PreviewHost` draws the same line rectangles in page-relative coordinates
  while previews are up, so selection color and geometry cannot drift between
  the two surfaces.

## Raster color space

Preview rasters are drawn into the window profile, like PDFKit's tile context,
so text, headings, and vector fills convert exactly once on both surfaces.
Drawing them unmanaged on a wide-gamut display would instead match the one class
of content the tiles leave unconverted, and break everything else.

Image color spaces close that last class: a device-RGB image is declared as
`ICCBased` in the revision's bytes, before PDFKit sees them, so the tiles convert
it like the rasters already do. The measurements and that rewrite are in
[color-management.md](color-management.md).

## Zoom and resize previews

- Interactive zoom (pinch, middle drag, Cmd+wheel) holds one preview that
  recomputes page frames for the current scale and commits on release. Zoom tiles
  are rendered at display orientation so text stays sharp during the gesture.
- Toolbar, menu, and shortcut zoom jumps compose the same preview for the target
  scale and hold it until the commands stop: one command per 140 ms deadline
  retargets the composed frame instead of committing. PDFKit's own scale change
  has to happen before a jump can be final, and its scale-change notification
  walks the annotations of every created page view, asking `visiblePages` once
  per annotation. That getter is O(page count), so the pass used to cost
  250-450 ms at 10-20 % on the ARM manual. `ReadOnlyPDFView` now caches the
  geometric answer for the current layout; one scan serves the setter and
  PDFKit's delayed page-index pass. A layout per command would still freeze the
  window through a whole burst, and a layout before the new picture existed used
  to leave the old scale on screen. A single command is now visible 26 ms after
  the press (was 300-460 ms), and one layout runs behind the cover when the
  burst ends. `captureState` reports the composed scale while a jump waits, so
  repeated Zoom In/Out commands build on each other and a checkpoint stores what
  the reader sees. Anything that has to interpret or move the native surface
  applies a composed jump first: presses, releases, and keys in `routeInput`, a
  scroll in `beginInput`, and every `finishGestureZoom` caller, because PDFKit
  still hit-tests its own layout. Measurements and rejected alternatives are in
  [zoom-layout.md](zoom-layout.md).
- The whole-page fallback that covers a page until its sharp tiles publish is
  drawn at no more than the display's own density, into a shared surface. The
  live zoom density would cost a display interval to draw on the main thread,
  and a copied bitmap adds its upload to the same commit. Sharp tiles, queued at
  no more than 20 Hz, restore device resolution once they publish.
- Fit Width resize uses `ResizePreview` with cached page images: the native
  layout stays frozen during the drag, the reading anchor is followed, and
  PDFKit lays out once at the final size.
- Full-density rasters preserve bitmap pixel pitch and clip fractional padding
  instead of stretching it across the paper frame; stretching was the cause of a
  fractional-zoom softness defect.
- When a page raster is capped by the raster budget, the reading area is refined
  by a device-resolution crop layer (see [scrolling.md](scrolling.md)). At
  extreme zoom, the page outside that crop can remain softer until native tiles
  arrive; this is a bounded, deliberate trade-off.

Burst measurements (ad hoc on the same display and manual) issue zoom commands
100 ms apart, as a stepper click or key repeat does, and 30 ms apart for a held
Zoom In. Every command after the first returns in 0-1 ms, each step is one
presented frame (gap p50 17.7-18.7 ms), and PDFKit lays out once at the end of the
burst. Before the deadline existed the same burst blocked in PDFKit per step:
commands arrived 190-554 ms late and presented gaps were 83.8 ms p50 and 283-601
ms p95. After the visible-page cache, an eight-command burst at 10-21 % returns
in 0.5-0.6 ms p50 and 0.72-0.74 ms p95, with one 23 ms outlier; the final
setter is 42-52 ms and scans visible pages once. The pre-cache setter at the same
page was 245-263 ms; the earlier 240-490 ms layout included the per-annotation
scan. See [zoom-layout.md](zoom-layout.md).

Pinch measurements (`pinch_zoom_metrics`, built-in 60 Hz display at 2x backing,
macOS 15.7.9/arm64, the 16,825-page ARM manual in a 1280 x 820 window) drive
magnification events at 120 Hz through the production router. Zooming 100 ->
190 % and 182 -> 90 % composed 60.3-61.5 preview frames per second, so every
display interval drew a new frame, and no captured frame lost page content.
Composing a frame, including the first one, costs 0.14-0.16 ms p50, 0.22-0.29 ms
p95, and at most 6.9 ms, inside the 8.3 ms a 120 Hz display allows; drawing the
fallback at the live zoom density previously cost up to 13.5 ms when a page
entered the viewport. Movement samples cost 0.01 ms p50 and at most 2.4 ms. The
release event commits the gesture in 60-64 ms zooming in and 188-194 ms zooming
out, where more pages enter the viewport; PDFKit is native and sharp again
282-305 ms after release. Screen capture delivered only 35-41 fps of those
frames, so the preview cadence, not the captured gap percentile, is the
animation check.

## Verification

Rendering checks compare actual window captures with reference drawings, not
just filter counts:

- `renderingPixels`: composited 9/12/24 pt Times glyphs, grayscale, vector colors,
  and an inline image at 100/135/180 %, all four rotations including a cropped
  page. It asserts ink and two-dimensional edge contrast within 98–102 % of
  Normal mode and mean RGB complement error below 2/255, comparing native
  inversion, preview inversion, and preview-versus-native sharpness separately.
  Source bytes, selection/copy, page identity, and reading position are checked
  alongside.
- `pageImageBudget`, `lateThumbnail`, and `highZoomScrollPreviews`: raster budget
  enforcement, late page images, and high-zoom sharpness.
- `fastInvertedScrolling`, `invertedPageTransitions`, `scrollingPixels`: captured
  frames during fast and sustained scrolling in both appearances, with no
  qualifying white bands and no degraded fresh-page frame.
- `zoom`, `resizePixelHandoff`, `liveResize*`, `zoomedCropsStaySharp`,
  `interactiveZoomStaysSharp`, `interactiveZoomAnchorAndEdges`,
  `interactiveZoomKeepsCompletedDetail`, `toolbarZoomComposesBeforeLayout`,
  `zoomScaleReusesVisiblePages`, `pinchZoomPerformance`, `selectionHighlight*`,
  and `darkPageEdges` cover zoom, edge, and highlight regressions.

Captures use only the test process's own windows. Comparisons allow at most one
integer pixel of registration per axis and never resample text. Earlier
timing-only, layer-filter, and temporary-image approaches passed isolated runs but
failed repeats; the current checks run continuously and fail on a single degraded
frame. Pixel assertions are regression evidence, not a substitute for the manual
Preview comparison.

## Known limits

- PDFKit still runs one continuous-document layout when a zoom burst ends:
  19-52 ms on the ARM manual at 10-21 %, behind the cover. The annotation scan
  is cached; the layout itself is not asynchronous. Removing it would require
  the native view to stop owning the continuous layout, which changes settled
  hit testing, links, selection, copy, and accessibility. See
  [zoom-layout.md](zoom-layout.md).
- On a wide-gamut display the tiles and the previews disagree on one class of
  image content: a `DeviceRGB` image drawn with at least one image pixel per
  device pixel is blitted without color matching, while the raster converts it.
  The tiles show the page values, the raster shows the display profile's
  version, and the gap survives inversion. Managed content is unaffected.
  Measurements are in [color-management.md](color-management.md).
- The paper-sync helper and readiness probe depend on PDFKit's observed layer
  structure rather than a public guarantee about its hierarchy. Re-run the
  rendering and capture suites after macOS updates.
- The readiness probe and large-manual pixel suites do not cover inverted
  appearance, selection, or find highlights; the human-facing checklist does.
- Inversion applies to all page content including images; selective recoloring is
  out of scope.
