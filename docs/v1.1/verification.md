# v1.1 implementation and verification

The developer confirmed that rc3 improved Fit Width resizing and reported
white page flashes during fast scrolling in Inverted mode. Rc4 fixes the
page background while PDFKit loads its content. Rc5 addresses delayed text
on sustained scrolling through the ARM manual. Rc6 addresses the progressive
scrolling slowdown after switching appearances on that manual. Rc7 reduces
frame delays during continuous scrolling on the 120 Hz display. Rc8 addresses
white paper and smaller Normal-mode thumbnails seen during Inverted scrolling
at 135% in the manual. Rc9 addresses stutter between swipes and repeated page
lookups during scrolling.
Deliver only a candidate whose complete release workflow passes; its generated
logs and manifest identify the exact verified build.

## Findings and changes

| Bug | Evidence and implementation | Regression coverage | Remaining acceptance |
| --- | --- | --- | --- |
| 1: large reload banner | Baseline probe: 408 px of an 825 px reading area. Give the document layout stretch and bound the banner to its content; revised probe: 56 px. | `reloadBannerLayout`: reject a staged revision, retain the old PDF, check geometry/actions at 700×450 and 1100×900, recover via Retry. Existing reload/rollback tests remain. | Visual review of the real reload error and long messages. |
| 2: transient scrolling blur in both modes | The developer rejected rc1 scrolling and supplied a 60 fps recording (19:26:02, around 1 s), showing Normal-mode blur at 135%. PDFKit presents a separate low-resolution `NSImage` before its sharp native tiles. Replace that temporary page-sized image with a PDFKit render at the current display density, using the same drawing hook as the tiles. Refresh after applying zoom, so suppressed layout notifications cannot leave an image at the previous zoom’s density. Render rotated pages in display orientation and rotate the resulting pixels back for their native layer. Preserve exact pixel pitch and clip fractional bitmap padding. Retain ordinary queued UI notifications; idle/debounce experiments were removed. | `scrollingPixels`: twelve fresh-page jumps in both modes on the 16,825-page ARM manual near page 7297, with UI notifications required. Compare every captured frame with the before/settled images. The rc1 negative control fails this same continuously running native-event-loop harness. Repeated bounded-image runs pass without white or degraded captured frames; earlier timing-only approaches failed repeats. | Continuous trackpad scrolling and Preview comparison on both displays; responsiveness on complex pages. The temporary-image resolution is bounded at extreme zoom; native tiles retain full detail. |
| 3: fit-width position drift | Baseline resizing shifted a page-relative anchor from approximately 0.3500 to 0.3666. Capture before native resize; retain the unrounded PDF anchor between geometry changes until the reader scrolls. The stronger test found and eliminated cumulative pixel-rounding drift as well. | `resizeReadingAnchor`: six cycles of five widths on ordinary and rotated/cropped pages, tolerance 0.002 of page height, plus fit-width and overflow assertions. Existing fit-page/manual zoom tests remain. | Live resizing, TOC sidebar resizing, and document-boundary behavior in normal reading. |
| 4: disappearing native menus | Qt selects a native menubar from its focus window, with a global fallback. A foreign PDF QWindow can receive focus without the reader's menubar. Host the actual PDFView directly inside a native QWidget, keeping focus ownership with the reader window. The exact original intermittent sequence has not been reproduced. | `nativeMenuActivation`: 16 reader-window activations with PDF/TOC focus, actual visible NSMenu checks, correct native Duplicate Tab shortcut routing, active-window closure. Existing no-window/Dock reopen and restoration tests remain. | Repeat the original intermittent workflow and app switching with the packaged candidate. |
| 5: small UI text | Baseline effective tab font was 11 pt while AppKit's regular system size was 13 pt. Set the application font explicitly from the native system size, replacing Qt's smaller class defaults without multiplying by screen pixel density. | Native shell regression checks effective sizes of tabs, tool buttons, TOC, and fields; minimum-size banner checks also run. | Readability and unclipped controls on both reported physical displays; TOC/fields already used 13 pt in the baseline probe, so their perceived size still needs review. |
| 6: excessive inverted text weight/blur | The developer found rc1 text too etched. Its sRGB-wrapped document filter reduced ink on the earlier Helvetica fixture to about 88% of Normal. Invert inside public `PDFView.drawPage:toContext:` instead. The temporary page images also use this hook, closing the initial uninverted-image gap found in earlier experiments. | `renderingPixels`: composited 9/12/24 pt Times glyphs, grayscale, vector colors and an inline image at 100/135/180%, all four rotations including a cropped page. Explicitly hide or raise temporary images to test native inversion, temporary-image inversion, and temporary-versus-native sharpness separately. Assert actual temporary-image pixel density after zoom changes. Require ink and two-dimensional edge contrast within 98–102% and mean RGB complement error below 2/255. Twelve poses pass: native inversion ink 99.9959–100.008%, edge 99.9907–100.008%; temporary inversion ink 99.9998–100%, edge 99.9994–100.001%; temporary-versus-native ink 99.9936–100.011%, edge 99.9834–100.010%. Maximum RGB error is 0.15/255 across these comparisons. Source bytes, selection/copy, native page identity and reading position remain checked. Temporal checks run alongside the settled comparisons. | Developer review of the etched/bold appearance on both physical displays, plus Follow System and selection/diagram behavior. |

For bug 8, six fast scroll bursts through the ARM manual in Inverted mode
reproduced full and partial white pages in rc3. The temporary page layers
still had opaque white paper backgrounds before the inverted pixels arrived.
Rc4 changes only page-sized white backgrounds identified by the existing
layer geometry check. It applies the color immediately and restores the native
paper color when switching back to Normal mode. `fastInvertedScrolling` measures
contiguous white bands in captured frames across three speeds, both directions,
and two zoom levels. With rc3 the test found white bands in all six bursts,
including frames that were white from top to bottom. The fixed development
build showed no qualifying white bands across 489 captured frames.

The rc7 test at 135% reproduced a 116-point white band near physical
page 13014. Rc8 observes paper-color changes after PDFKit attaches a layer.
It also keeps the native thumbnail transparent and places the display-density
inverted image in its own layer at page size. The replacement follows the
thumbnail's visibility while the native tiles load. `invertedPageTransitions`
checks both the center and left side of frames near the reported pages.
`invertedLateThumbnail` exercises a smaller bitmap supplied after attachment
and verifies that the bitmap remains invisible in the window capture.

The snapshot and temporal capture tests use only their own process's windows;
they do not request access to other applications. The scrolling regression uses
a real Qt/AppKit event loop and an AppKit timer to initiate scrolling, rather
than QtTest's manual event pumping or a Qt timer initiating the native gesture.

The settled pixel checks also drain native idle events before capturing.
Mode changes can shift a capture by one physical pixel despite matching reported
PDF geometry. Inversion comparisons register at most one integer pixel per axis,
without resampling; the independent reading-position assertion remains in place.
All three pixel comparisons retain the 98–102% ink/edge limits and 2/255 RGB limit.
Temporary-versus-native comparisons use the same pose without registration.
Set `MYPDFVIEWER_TEST_PDF` to the ARM manual and run
`adapter_test scrollingPixels`. Optional `MYPDFVIEWER_CAPTURE_DIR` saves each
run's frames under distinct filenames for inspection. The full release workflow
runs this opt-in test with the large-document checks.

The capture comparison detects a degraded frame during a discrete fresh-page
jump. It is regression evidence, not a substitute for continuous trackpad
scrolling or Preview comparison. Passing one capture is insufficient: repeated
runs caught failures in timing-only, layer-filter and earlier image experiments.
Standalone PDFKit passed eight Normal-mode controls; suppressing shell
notifications did not establish a fix. No platform limitation has been accepted.

The temporary-image workaround uses public `CALayer` geometry, contents and KVO,
without private class names, selectors or method replacement. It does depend on
PDFKit's temporary-image representation observed on macOS 15.7.9, rather than a
public PDFKit guarantee about its layer hierarchy. Recheck this coverage on OS
updates. Native tiles, selection, annotations, gutters and scrollers keep their
native rendering. Image replacement and AppKit calls stay on the main thread;
background tile notifications never wait for that thread. Weak layer ownership
and cache invalidation release replaced images with their native layers.

Temporary page images are capped at 8,388,608 pixels (32 MiB), with each dimension
at most 4096, to bound allocation for large pages and 1000% zoom. Above that
budget the temporary image has reduced resolution until full-detail native tiles
arrive. Rotation can require a second bounded bitmap during preparation (up to another 32 MiB transiently). `pageImageBudget` exercises repeated mode changes and ordinary/rotated
pages at 1000%, requiring the bound and an actual replacement image. Rendering a
new temporary image is synchronous; physical scrolling acceptance must include
responsiveness on complex pages.

Implementation references: Apple's public
[PDFView drawing hook](https://developer.apple.com/documentation/pdfkit/pdfview/drawpage(_:to:))
and `PDFDocument.pageClass` SDK documentation support native drawing and page
subclassing. Public Core Animation layer geometry and contents provide the
observed temporary-image replacement path. Qt's
[Cocoa backing store](https://github.com/qt/qtbase/blob/6.12/src/plugins/platforms/cocoa/qcocoabackingstore.mm)
requests window display when shell surfaces are flushed; this is a timing lead,
not a proven complete explanation. Rendering and focus changes are in
`src/platform/macos/pdf_view.mm`; layout is in `src/ui/tab_controller.cpp`; the
application font is configured in `src/platform/macos/application_events.mm`.

## Bug 7: live Fit Width resize

The developer's November 11 recording (09:26:16, seconds 5–6) shows transient
side gaps, vertical position changes, and overlapping renders at two scales.
The native window resized before the queued fit and anchor restore ran.
Moving the full relayout into every resize callback also felt stepped on
the 16,825-page ARM manual, where a width change took about 150 ms.

During a window drag the reader now fits and positions cached PDFKit page
images against the current host bounds. It preserves the PDF point at the
top, subject to clamping at the document ends, and lays out PDFKit once at
the final size. `resizeReadingAnchor` now inspects actual page geometry before
queued updates run. `liveResizeFitWidth` uses window captures to check page
width, a single copy of a page marker, and vertical alignment across slow
changes, fast reversals, and the handoff, in both appearances. Native window
edge drags on the ARM manual also exercised the handoff.

## Bug 9. Blank pages during sustained scrolling

The November 11 recording at 10:16:17 shows the page body blank for about
0.5 seconds near the 3-second mark and almost 1.8 seconds later. At 176%,
continuous native wheel events near physical page 14567 reproduced a
blank interval of about 1.6 seconds in Normal mode on rc4.

During the gap PDFKit exposed its temporary image layer with an empty
contents property while visible native tiles were still missing. The adapter
now renders the existing display-density fallback as soon as that empty layer
enters the viewport. The same bitmap can serve the first native temporary-image
update. Inverted temporary images preserve glyph coverage by complementing the
RGB bytes directly in the opaque bitmap. The page raster size limit also applies
to these images. `sustainedScrolling` opens the manual in its own process and
samples both appearances and both directions, with limits on consecutive blank
frames and event-loop delays. Developer acceptance includes continuous trackpad
scrolling on both displays.

In rc5, changing the appearance reused the native view and reattached the
same PDF document to refresh its tiles. Near physical page 14567 at 176%,
the median native wheel handler time rose from about 13 ms to 25 ms after one
switch and 36 ms after two switches. Reversing the order of appearances showed
that the number of switches accounted for the increase. Rc6 creates a fresh
native view for the new appearance and restores the reading position, zoom,
and selection using the existing PDF document. The toolbar also reads one
view-state snapshot per refresh.

The sustained scroll test now alternates appearances and compares the median
native wheel handler time in each appearance before and after two more
switches. It also checks the existing limits on blank intervals and event gaps.
The synthetic wheel timings measure event handling on the test machine.
Trackpad smoothness on each display remains a manual check.

At a nominal 120 wheel events per second, rc6 spent a median 12.9 ms in the
native scroll handler and 26.9 ms between changed frames in the Normal-mode
control run. Sampling showed that PDFKit checked page visibility synchronously
after every clip bounds change. Rc7 coalesces these notifications during live
vertical scrolling in documents with at least 4,000 pages. AppKit moves the
prepared layers while the viewport has room for another scroll step within
them. PDFKit receives bounds notifications near unprepared pages, during
large jumps, and at the end of scrolling. Navigation, zoom, resize, and view
changes restore normal notification delivery.

The sustained scroll test drives native precise wheel events at two speeds and
requests 120 Hz window capture. It checks the median 8.3 ms input budget and
logs the median and 90th percentile gaps between changed frames. The rc6
control fails the input budget. The capture uses synthetic wheel events,
so the comparison with Preview using physical trackpad input is a separate
acceptance check.

The 15:00:59 recording shows a roughly 130 ms gap between changed frames
around 6.2 seconds, near physical page 8345 at 182% in Inverted mode. A
synthetic sequence in the same section measured synchronous PDFKit catch-up
calls above 30 ms. Rc9 keeps bounds updates coalesced across short pauses
between swipes and resumes them when the viewport reaches an unprepared page
or scrolling has been idle for 160 ms. It also reuses the page lookup for
an unchanged temporary image and for reading positions within the same page.

`scrollingBetweenSwipes` checks that an end-of-swipe notification and a 110 ms
pause leave prepared pages ready for the next movement, then verifies that
ordinary bounds updates resume after idle. `sustainedScrolling` adds runs in
both appearances through the reported section and logs peak handler and
frame gaps. The blank-content measurement covers active scrolling. A capture
confirmed that page 14569 can settle on its naturally empty lower margin.
White-flash detection still includes frames after input stops. The automated
checks use native precise wheel events. Repeat
the recorded swipes on the physical trackpad for visual acceptance.

The 15:23:14 recording shows another hitch in the contents at 182% in
Inverted mode. The longest gap between changes near second 8 is 133 ms.
The recording does not capture input events. Synthetic scrolling through
physical pages 14–22 showed redundant synchronous visibility checks near
page boundaries. Rc10 lets AppKit move prepared pages through the empty gap
until the viewport reaches the next page. PDFKit still handles new pages and
restores ordinary visibility checks after scrolling stops.

`scrollingAcrossPageGap` checks that a wheel event that exposes only the gap
does not resume bounds notifications. The sustained scroll capture now runs
through the contents in both appearances and counts bounds notifications.
Physical trackpad smoothness still requires the user's visual check.

## Automated runs and release evidence

Development toolchain: Apple Clang 17, Homebrew Qt 6.12.0, Apple Silicon,
macOS 15.7.9, a graphical desktop with 2× backing scale. Earlier timing-only and
layer-filter experiments passed isolated runs but failed repeats. The rc1
negative control fails the continuously running native-event-loop scroll harness.

The first rc2 Release attempt stopped on a pixel regression and produced no
package; its failed logs remain in `build-release/v1.1-rc2/`. Direct temporary-image
probes then exposed blank rotated fallbacks and stale zoom density. Some earlier
comparisons also mixed rendering paths or compared a one-pixel-shifted capture;
these were corrected rather than changing the color/weight/sharpness thresholds.
The final targeted rendering and high-zoom tests pass (24.73 seconds), covering
all twelve zoom/rotation poses and both rendering paths. A subsequent twelve-jump
manual scrolling run passed in 33.57 seconds, with maximum intermediate error
0.109/255 against the unchanged 1/255 limit and no captured white flashes.
The next Release attempt passed rendering and the other six test groups, but
stopped on keyboard window activation; those logs remain in
`build-release/v1.1-rc2-verified/`. The test helper now retries its activation
request from the native event loop for at most two seconds, retaining the
actual AppKit and Qt activation checks. A fresh keyboard-only launch passed.
The final release workflow reruns all seven CTest groups, large-manual
acceptance/reload/lifecycle, the twelve-jump sharpness capture, and the
six-burst inverted and sustained scrolling captures before packaging. Its logs are authoritative for
the exact candidate, rather than the historical development runs.
Commands and artifact descriptions are in the
[release candidate guide](release-candidate.md). After a successful release run,
the authoritative evidence is generated alongside the candidate:

- `build-release/v1.1-rc10/logs/tests.log` and `tests.xml` contain all seven CTest groups.
- `logs/large-document.log`: supplied manual acceptance, lifecycle, sharpness, and inverted white-flash checks.
- `logs/sustained-scroll.log`: sustained scrolling through the register tables in both appearances.
- `logs/package.log`: dependency/notices and strict signature verification.
- `relocated-launch.json`: clean-environment launch and loaded bundle libraries.
- `manifest.json`: exact source revision/status/hashes, bundle metadata/hashes,
  original manual hash before/after, and explicit pending user visual acceptance.
- `SHA256SUMS`: archive and manifest checksums.

The session schema remains version 1. Existing state/restoration tests cover
round trips, missing documents, overrides, and duplicate resume ownership.
Use a separate state directory for optional manual testing, as described in the
guide. No final release tag is created until acceptance.

## Developer acceptance record

On November 10, 2026, the developer reported etched inverted text and remaining
scroll blur in rc1. On November 11, the developer reported that rc2 looked good
and filed bug 7. The developer subsequently reported improved resizing in rc3
and filed bug 8. Repeat fast Inverted scrolling on the 27-inch 4K monitor at
“Looks like” 2304×1296 and the 15-inch MacBook Air M4 built-in display at
1440×932. Record the candidate, PDF/page, display, steps, and result.
