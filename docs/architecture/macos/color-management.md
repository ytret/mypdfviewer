# macOS page colors

Layer: platform (macOS/PDFKit). Covers how the two renderers resolve page
colors, the measurements behind that, and the in-memory rewrite that makes them
agree. Inversion geometry and the preview pipeline are in
[rendering.md](rendering.md).

## Two renderers, one display

- Native tiles are drawn by PDFKit. The app only enters that path through
  `ReadOnlyPDFView`'s `drawPage:toContext:` override.
- Preview rasters are drawn by the app through PDFKit's own page drawing.
  `ReadOnlyPDFView`'s `drawPage:toBitmapContext:` calls `[super
  drawPage:toContext:]`, and the cropped tile rasters call
  `CGContextDrawPDFPage` on the page's `CGPDFPageRef`, both into a bitmap or an
  `IOSurface` (`rendering/page_raster_source.mm`, `rendering/resize_preview.mm`).
- The built-in display profile on the reference machine is a P3-class ICC
  profile ("Color LCD"). sRGB values are not identity values there: `(0,145,189)`
  becomes `(63,143,185)`.

Both surfaces are drawn into that profile, so text, vector fills, and most
images convert exactly once and agree. The exception is a class of image
content that PDFKit draws itself, described below.

## What each surface does with image content

Measured with `page_color` (`./build-interactive/adapter_test
imageColorSurfaces`) on the reference machine: a page of twelve bands, all
painting `(0,145,189)`, at zoom 1 and 1.35, in Normal and Inverted. Columns are
the window capture of the settled tiles, the pixels the app wrote into its own
preview surface, and the window capture with that raster showing.

| Band | Tiles | Raster | Raster on screen |
| --- | --- | --- | --- |
| vector fill | `3888B8` | `3F8FB9` | `3888B8` |
| `DeviceRGB` image, 1:1 | `0898B8` | `3F8FB9` | `3888B8` |
| `DeviceRGB` image, 2x up | `3888B8` | `3F8FB9` | `3888B8` |
| `DeviceRGB` image, 1/2 down | `0898B8` | `3F8FB9` | `3888B8` |
| ICC sRGB image, 1:1 | `3888B8` | `3F8FB9` | `3888B8` |
| ICC sRGB image, 2x up | `3888B8` | `3F8FB9` | `3888B8` |
| ICC sRGB image, 1/2 down | `3888B8` | `3F8FB9` | `3888B8` |
| display-profile image, 1:1 | `0898B8` | `0091BD` | `0898B8` |
| `Indexed` + `DeviceRGB` base, 1:1 | `0898B8` | `3F8FB9` | `3888B8` |
| `Indexed` + ICC sRGB base, 1:1 | `3888B8` | `3F8FB9` | `3888B8` |
| `DeviceRGB` image in a Form, 1:1 | `0898B8` | `3F8FB9` | `3888B8` |
| `DeviceCMYK` image, 1:1 | `08A8D8` | `00A0D5` | `08A8D8` |

The window capture reads back through the compositor, so its absolute values
differ from the surface pixels. What matters is agreement within one capture:
the last two columns match for every band except the `DeviceRGB` rows.

The rule behind the mismatched rows:

- A device-RGB image placed at one image pixel per device pixel or larger is
  blitted into the tile layer without color matching, so the page values arrive
  unconverted. The same 600 x 100 image drawn twice as large converts, so the
  fast path follows the image's pixel density rather than its color space
  alone. PDFKit reuses it for images inside Forms and for `Indexed` images whose
  base is `DeviceRGB`.
- Everything else converts. Upscaled images go through Core Graphics, images
  that declare a profile convert on both surfaces regardless of scale, and
  `DeviceCMYK` images convert because they cannot be blitted into an RGB layer.
- Preview rasters convert everything, because `CGContextDrawPDFPage` applies
  one color model to all content.

Inverted mode shows the same split on the complements (`F86848` versus
`C87848` for the `DeviceRGB` rows). Inversion complements each encoded channel,
and a complement does not commute with a color conversion, so the gap that is
48 levels in Normal mode stays 48 levels inverted. Body text is near-neutral and
converts by one or two levels, so the visible symptom is a saturated figure or
logo whose color does not match a vector fill of the same page color beside it.

## Options

The destination surface is not the lever. Drawing the same page through
`CGContextDrawPDFPage`, `PDFPage drawWithBox:toContext:`, and
`PDFView drawPage:toContext:` gives identical results for both content kinds in
every destination tried: display-profile bitmap, sRGB bitmap, device-RGB bitmap,
and an `IOSurface` tagged with each. The tile path ignores that choice entirely,
and the raster follows it and stops converting, so neither destination nor
PDFKit's public drawing API can reproduce the tiles.

| Option | Result |
| --- | --- |
| Different destination or `IOSurface` tag | Changes the raster, never the tiles |
| `/DefaultRGB` in page or form resources | Ignored by the tile path |
| `NSWindow.colorSpace = sRGB` | No effect on the tile pixels |
| Render the tiles ourselves | Would make agreement trivial, but replaces PDFKit's tile cache, readiness signals, and sharpen-on-zoom path |
| Unmanaged preview rasters | Matches images, breaks text and vector fills |
| Promote device image color spaces to `ICCBased` | Verified: the tiles convert, the rasters do not change |
| Draw previews through another PDFKit entry point | No effect: every public one converts |

Preview rasters stay managed. Converting is what every text and vector pixel
needs, it is what the tiles already do for that content, and it is the cheaper
side to change.

The preview side is not the side to fix, because PDFKit's own drawing already
does what Core Graphics does. Rendering the fixture at two image pixels per
point through each public entry point gives the converted value on every band,
including the ones the tile pipeline leaves alone:

| Entry point | `DeviceRGB` image at 1:1 | `DeviceCMYK` image | display-profile image |
| --- | --- | --- | --- |
| `CGContextDrawPDFPage` | `3F8FB9` | `00A0D5` | `0091BD` |
| `PDFPage drawWithBox:toContext:` | `3F8FB9` | `00A0D5` | `0091BD` |
| `PDFView drawPage:toContext:` | `3F8FB9` | `00A0D5` | `0091BD` |
| `PDFPage thumbnailOfSize:` | `3F8FB9` | `00A0D5` | `0091BD` |

The fast path exists only inside PDFKit's tile pipeline, which fills PDFKit's own
layer tiles at the view's scale, on PDFKit's threads. No public API hands that
pipeline a caller-provided buffer, a crop rectangle, and a caller-chosen scale,
so it cannot produce the zoom, resize, and worker rasters the preview layer
needs.

## The fix: declare image color spaces

No cheap lever exists. Either the app leaves the gap, or it makes PDFKit convert
these images, which means changing what the document declares. Rewriting the
bytes once, in memory, when a revision is prepared makes every image that
declares a device color space declare an equivalent `ICCBased` space instead.
PDFKit then converts those images like any other image, and both surfaces agree
by construction.

The rewrite is appearance-neutral for the rasters, because Core Graphics already
resolves the device spaces to the profile named here:

| Device space | Core Graphics resolves it to | Page cyan resolves to | Rewritten |
| --- | --- | --- | --- |
| `DeviceRGB` | sRGB IEC61966-2.1 | `3F8FB9` | yes |
| `DeviceGray` | Generic Gray Gamma 2.2 | identity for every gray tried | no |
| `DeviceCMYK` | Generic CMYK | `00A0D5` | no |

So promoting `DeviceRGB` to ICC sRGB changes no preview pixel, and the tiles
move to the value the raster already had.

Scope: image XObjects, images inside Forms (their own `Resources` are
unaffected, only the image object itself), and `Indexed` images with a device
base. Inline images (`BI` `/CS /RGB`) are not covered: they carry their color
space in the content stream, and retagging them means rewriting that stream
rather than an object.

Only `DeviceRGB` and `Indexed` with a `DeviceRGB` base are rewritten.
`DeviceGray` and `DeviceCMYK` already convert on both surfaces, so promoting
them would add bytes and parser risk without moving a pixel.

### What shipped

`promoteImageColorSpaces` in `src/platform/macos/document/device_color_spaces.mm`,
called from `preparePdfDocumentBytes` in `view/pdf_view.mm` before the bytes
reach PDFKit.
Every reader and raster document takes its bytes from that revision, so one call
covers tiles, previews, and the worker rasters. The file on disk is never
written. `MYPDFVIEWER_DISABLE_IMAGE_COLOR_PROMOTION` skips the rewrite, which is
how the measurements below separate its effect from the rest of a build.

The rewrite appends an incremental update instead of re-serializing:

- Each image object is copied verbatim and only its `/ColorSpace` value is
  replaced, so `/Length`, filters, and every other key stay byte-identical. The
  profile object is appended once and the images point at it.
- The update repeats the style of the section it extends: a table appended to a
  table, an xref stream appended to a stream. Core Graphics opens either matching
  pair and rejects both mismatched ones, measured on the fixture, on a hand-built
  stream fixture, and on the ARM manual.
- It leaves the document alone whenever anything is uncertain: no readable
  cross-reference chain, encryption, an unsupported filter or predictor, a
  truncated stream, or more than 128 MB of image data to duplicate. Failure is
  silent and costs only today's rendering.

The declared profile is sRGB IEC61966-2.1, from
`CGColorSpaceCreateWithName(kCGColorSpaceSRGB)`. A device space has no profile
to copy:
`CGColorSpaceCopyICCData(CGColorSpaceCreateDeviceRGB())` returns null. What
makes sRGB correct here is the measurement, not the name: on the reference
display `DeviceRGB` and sRGB resolve to the same values (`3F8FB9` for the
fixture's cyan), so declaring the one leaves the raster untouched and moves the
tiles onto it.

## Where this leaves us

Taken: the rewrite costs 90 ms on a 155 MB manual, less than a millisecond on
ordinary documents, and a five percent longer open on the manual, and it is the
only mechanism that makes both surfaces agree. It is appearance-neutral for
previews by construction and fails open on anything it cannot parse. Measured
effects are in the tables below.

Not taken: unmanaged preview rasters and a self-drawn page. The first trades a
large error on images for a large error on text; the second trades a probe for
the tile cache, the readiness signals, and the sharpen-on-zoom path.

## Context

Declaring an image's color space is a normal producer decision, not a trick.
Ghostscript's `pdfwrite` documents
`-sColorConversionStrategy=UseDeviceIndependentColor`, with a note that
`UseDeviceIndependentColorForImages` does the same, so a converter can write a
page whose device colors are replaced by profile-defined ones, images only if
the producer wants. This rewrite does the same thing in place and at load,
without re-serializing the document the way `pdfwrite` does.

A public workaround for PDFs that Apple's renderer colors wrongly makes the same
move: it embeds a real sRGB profile and tags each image in `/ColorSpace` and in
the JPEG stream, saying in its own words that bare `/DeviceRGB` is
device-dependent and that Apple's PDFKit "applies its own default colour
transform to it instead of assuming sRGB"
([apastuszak/mac-pdf-rgb-fix](https://github.com/apastuszak/mac-pdf-rgb-fix)).
Its symptoms are CMYK, JPX, and profile-less JPEG images, not the density
behavior measured here, so it corroborates the ambiguity of device spaces and
the remedy rather than this specific bypass.

Rebuilding the document with such a converter is not an option for a viewer.
Measured on the same fixture, Ghostscript 10.08 with
`-sColorConversionStrategy=UseDeviceIndependentColor` fixes the plain
`DeviceRGB` images but leaves the `Indexed` one with a device base unconverted,
and it changes the `DeviceCMYK` band's appearance from `00A0D5` to `00ABE8`
because it converts those samples rather than tagging them. On a real document
it also rewrites the file wholesale: 282 KB to 150 KB, images re-encoded with a
Flate predictor, and the calendar's non-embedded Times faces replaced by
`ArialMT` and `Arial-BoldMT` while the extracted text stayed identical. A viewer
may not change fonts or re-encode images, which is why this note takes a narrow
in-memory rewrite instead of a conversion pass.

Apple documents only the general rule, that device-dependent colors are not
promised a consistent appearance across devices; no public report describes the
density dependence itself, so the measurements above are the record of it.

## Measured impact

`documentColorSurfaces` (`./build-interactive/adapter_test
documentColorSurfaces` with `MYPDFVIEWER_TEST_PDF` set) compares the two
surfaces on one page of a real document. It captures the window twice, once
with the tiles showing and once with the app's raster forced up, registers the
two by whole-pixel offset, and compares every pixel inside the page's rectangle
only. The metric is the largest channel difference, not a perceptual one.

| Document | Page, zoom | Rewrite off | Rewrite on |
| --- | --- | --- | --- |
| ARM architecture manual | 20, 1.0 | 0.00 over 1.87 M, 0 over 8 | 0.00 over 1.87 M, 0 over 8 |
| calendar_2026 | 0, 1.0 | 0.09 over 1.97 M, 4349 over 8 | 0.07 over 1.97 M, 3247 over 8 |
| full-page photo, 1700 px | 0, 1.0 | 5.73 over 1.66 M, 389 268 (23.4 %) | 0.50 over 1.66 M, 6 over 8 |

The technical documents show no gap: the manual's device-RGB images are small
and upscaled, and the calendar's only over-8 pixels are a one-pixel handoff
offset on a logo edge, which the rewrite does not touch. The photo row is the
shape of a scan or a photo-bearing export — one untagged `DeviceRGB` image
covering the page at one image pixel per device pixel — and there the two
surfaces differ across the whole figure until the rewrite, after which they
agree to within resampling noise.

That last row is also the check that the fix does not overshoot: the rewrite
moves the tiles onto the rasters, so the raster column is unchanged before and
after on every document measured. Mean channel values over the page area, photo
document:

| | Tiles | Raster | Delta |
| --- | --- | --- | --- |
| rewrite off | 248.9, 209.2, 202.1 | 244.4, 212.8, 206.6 | +4.4, -3.6, -4.5 |
| rewrite on | 244.6, 212.9, 206.7 | 244.4, 212.8, 206.6 | +0.1, +0.1, +0.2 |

Opening cost, measured with `largeDocumentOpen` and the switch above:

| Document | Pages | Size | Rewrite | Open to ready, off to on |
| --- | --- | --- | --- | --- |
| ARM architecture manual | 16 825 | 155 MB | 90 ms | 1706 to 1799 ms (three runs) |
| calendar_2026 | 4 | 282 KB | under 1 ms | 159 to 160 ms |
| full-page photo | 1 | 656 KB | under 1 ms | 166 to 165 ms |

The manual grows by 9 KB because its device-RGB images are small; the photo
document doubles, because appending an object duplicates its image stream. That
duplication is the reason for the 128 MB cap.

## Probe

`page_color` builds its page on the fly, so it needs no fixture file:

```sh
cmake --build build-interactive --target adapter_test
./build-interactive/adapter_test imageColorSurfaces
```

- It skips unless the display profile converts page colors; on an sRGB display
  every conversion is the identity and the table is uninformative.
- It asserts that every band agrees between the tiles and the raster within
  three levels, including the device rows that used to disagree: that is the
  invariant previews depend on and the regression guard for the rewrite. In
  Normal mode it also asserts that PDFKit's own `drawWithBox:toContext:`
  reproduces the raster's pixels, which is what keeps "draw the previews with
  PDFKit instead" closed.
- `PROBE_PDF` measures a prepared file instead of the generated page,
  `PROBE_DUMP_PDF` writes the generated page out, and `MYPDFVIEWER_CAPTURE_DIR`
  saves both window captures. Combine `PROBE_PDF` with
  `MYPDFVIEWER_DISABLE_IMAGE_COLOR_PROMOTION=1` to measure bytes that are already
  re-tagged without the load-time rewrite running again.
- `documentColorSurfaces` takes `MYPDFVIEWER_TEST_PDF`, `PROBE_PAGE`, and
  `PROBE_ZOOM` and only reports.

## Known limits

- The tile behavior is observed, not documented. Re-measure before acting on
  these numbers after a macOS update.
- `page_color` needs an interactive session and steals focus, so it is
  registered with CTest only under `MYPDFVIEWER_ENABLE_INTERACTIVE_TESTS`;
  `documentColorSurfaces` stays a manual probe.
- Only displays whose profile differs from sRGB show any of this. The probe
  skips otherwise.
- The page is the only surface that draws page content today: the app has no
  thumbnails and does not print, so nothing else needs the same treatment.
- Documents whose images already declare a profile are byte-identical after the
  rewrite, so the cost is the parse only. Text-only pages cost the same parse and
  nothing else.
- Linux draws through Qt PDF and is untouched. Whether its renderer takes the
  same shortcut is unmeasured, and the fix would live in that adapter.
