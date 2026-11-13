# v2 acceptance record

Status: accepted for packaging. On 2026-11-13 the user reported no remaining
bugs after the checkpoint, middle-drag zoom, and Command-wheel zoom
corrections, which closes the physical-input and visual checks below. The
automated evidence is recorded here; the frame-gap p99 miss in the repeated
ARM run and the readiness re-run on the ARM manual are known gaps, not
untested ones.

## Environment

Measured on 2026-11-12, macOS 15.7.9 (24G830), arm64, Qt 6.11.2.
External display: MAG 272URDF, 2304 × 1296 logical pixels, 2× backing scale,
120 Hz. Built-in Retina: 1440 × 932 logical pixels, 2×, 60 Hz.

| Manual | Pages | SHA-256 |
| --- | ---: | --- |
| Arm A-profile Architecture Reference Manual, M.a.a, DDI0487 | 16,825 | `c07b1302a3db0c6bc0490808c771d66684ddd5adfb2ef64fd23e6beeb7b22e48` |
| Arm A64 Instruction Set for A-profile, 2026-09, 111182A | 5,332 | `9741d16a1588b5746a71d297b8ae1813abc9aa5020b57aa2a57f154caa5de55c` |

## Acceptance corrections

The large-manual harness now checks the logical page anchor rather than
PDFKit's cached `currentPage`. A pause retains previews, so pixel captures
explicitly demand a native handoff instead of assuming idle triggers one.
The comparison uses backing resolution and paper interiors, excluding native
shadows and fading scrollers. Each page permits one integer backing-pixel
registration step to account for independently rounded native page origins;
text is never resampled for comparison. The readiness oracle now captures in
sRGB, matching its reference bitmap. A monitor-profile capture previously
misclassified a correctly drawn teal page as missing; the saved frame confirmed
the page was present. Cursor checks first place the physical pointer inside
the native pane and restore it afterward; synthetic mouse movement alone does
not establish AppKit tracking when the user left the pointer elsewhere. Native
cursor/selection checks also wait for the preview handoff to finish.
Mean RGB error must remain below
1/255. Rolling cases must cross pages and install distinct page rasters.

These checks exposed a real fractional-zoom defect: resizing an integer-sized
bitmap to a rounded paper frame stretched its fractional edge padding across
the page and softened text. Full-density previews now preserve bitmap pixel
pitch and clip padding. Deliberately capped high-zoom rasters still fill the
paper frame.

The capture buffer holds up to 1,024 frames so long 120 Hz input sequences are
not truncated at 300 frames. Sustained scrolling records input p95, frame-gap
p99/max, peak cache bytes, native clip movement, and native bounds
notifications. The final four profiles ramp wheel deltas to simulate fast
travel; these do not establish native momentum acceptance. Directly delivered
CGEvents with scroll/momentum phases failed to move even a standalone plain
NSScrollView, so physical momentum remains a required manual check. The A64
cases use populated shared-pseudocode pages 4250–4359. Proportional mapping
landed on nearly empty instruction tails, whose unchanged white pixels are
unsuitable for measuring visible motion. The section 13 limits are
asserted, including the 128 MiB raster-cache bound. Cache accounting includes
IOSurface allocation/row padding rather than estimating width × height × 4.
Frame gaps use ScreenCaptureKit’s `SCStreamFrameInfoDisplayTime`, the host time
when WindowServer displayed the frame, rather than sample-buffer delivery PTS.

## Reproduction

Build and run the regular suite:

```sh
cmake --build build -j4
ctest --test-dir build --output-on-failure
```

Set `MYPDFVIEWER_TEST_PDF` to the full path of each local manual, then run on the
120 Hz display with no concurrent test/build process:

```sh
build/adapter_test sustainedScrolling
```

For the 16,825-page manual, also run:

```sh
build/adapter_test preparedScrollPagePixels scrollingBetweenSwipes \
  scrollingAcrossPageGap scrollingPastPrefetchedPages highZoomScrollPreviews
```

`MYPDFVIEWER_CAPTURE_DIR` optionally saves failed pixel comparisons. These
variables configure the test harness only; they do not select a production
scroll engine.

## Results

The 18-profile runs cover normal/inverted appearance, both directions, fast and
slow movement, narrow windows, and ramped high-speed travel. All profiles keep
the native clip stationary with zero native bounds notifications.

| Run | Input p95, worst profile (ms) | Frame-gap p99, worst profile (ms) | Maximum frame gap (ms) | Peak cache (MiB) | Result |
| --- | ---: | ---: | ---: | ---: | --- |
| ARM, first DisplayTime run | 0.726 | 15.523 | 20.898 | 125.875 | Pass, 18 profiles |
| ARM, final repeat | 0.727 | **19.597** | 25.201 | 125.875 | **Fail**, profile 15 p99 >16.7 ms |
| A64 | 0.742 | 16.094 | 21.075 | 128.000 | Pass, 18 profiles |
| Limit | 2.000 | 16.700 | 33.300 | 128.000 | All required |

The first ARM run used 150 input events in the four middle profiles; the final
harness uses 180 there so A64's taller pages cross at least five pages. Profile
15 uses the same 150-event ramped sequence in both ARM runs. Its final-repeat
failure is retained, not waived as an OS pause: no evidence establishes an OS
pause or occlusion. Repeated-run consistency of the p99 budget remains open.
Earlier sample-PTS runs also showed intermittent p99 misses (16.77–18.13 ms).
They are diagnostic history, not the final DisplayTime measurements.

Per-profile measurements are in [acceptance-metrics.csv](acceptance-metrics.csv).
Full local logs are retained under `build/v2-acceptance/`.

CTest: **9/9 suites passed**, 80.65 seconds, after correcting capture profile
and cursor tracking in the harness. The large-manual adapter run passed all
**11 adapter cases** (13 QtTest passes including setup and cleanup), with no
skips, in 125.04 seconds: seven pixel data rows in both
appearances, short-pause restart, page-gap traversal, prefetch traversal, and
high-zoom previews. Worst mean pixel error was **0.227/255** (limit 1/255).
Physical input, interaction, Preview comparison, and visual observations remain
pending; these automated results do not close those checks.

## Restart stutter follow-up

The user still observed a stutter when starting scrolling after stopping,
waiting, or teleporting. This is a failed manual observation; device/display
details have not yet been supplied.

The automated swipe test did not exercise persistence. The production save
timer fires 600 ms after a state change, and checkpoints capture each tab twice
(window state and document resume state). Each capture previously serialized a
path for every outline entry, including collapsed entries. A hidden-tab probe
on the ARM manual measured **21.341 ms for one capture**, exceeding a display
frame before counting the second capture, other tabs, or the file write.

Outline expansion paths are now cached until expansion, collapse, filtering,
restoration, or a replacement outline changes them. Only entries included in
the saved expansion/baseline receive serialized paths. Reading position and
selection still update on every capture. The ARM probe now measures **0.365 ms
for the first capture and 0.025 ms for ten unchanged captures together**.
The regression also verifies collapse, filter baseline preservation, clearing
the filter, and restoring expansion. A synthetic 16,000-entry outline runs in
the regular persistence suite. After this correction, CTest passed all **9/9
suites** in 83.09 seconds; the separate ARM snapshot regression also passed.

After restarting the reader on commit `fe5161b`, the user confirmed: “It's
gone.” This closes the reported pause/teleport stutter; device/display details
were not supplied, so it does not close the full physical-input matrix. These
measurements do not replace or waive the frame-gap failure above.

## Scrolling to middle-drag zoom follow-up

The user reported laggy zoom and “Page unavailable” on every visible page when
pressing the mouse wheel to zoom during scrolling. The router treated residual
ordinary wheel events (including mouse-smoother output) as new scrolling,
committing an active zoom before forwarding each event. Delayed AppKit clip
movement could also change the logical anchor while zoom was active.

The scroll surface now rejects wheel input while the middle button is held,
and takeover immediately stops momentum. Delayed clip changes during zoom
restore the takeover offset. A drag retains one interactive zoom preview and
commits its scale on release. Starting a new demand handoff also clears the
previous handoff's failure label.

The regression sends wheel input between successive middle-drag events,
requires the native scale to stay unchanged until release, checks stable zoom
preview identity and scroll origin, injects a delayed clip movement, and holds
the gesture beyond both readiness deadlines while checking for error labels.
It covers zooming in/out in normal/inverted appearance. Physical retesting
remains required. All four rows passed on the 16,825-page ARM manual in 39.97
seconds. The full CTest suite, including these four rows on the small fixture,
also passed **9/9 suites**.

During development, the test harness aborted after incorrectly passing a
scroll type to AppKit's mouse-event constructor. That construction was removed;
it was an `adapter_test` crash, not a reader crash.

## Command-wheel zoom follow-up

The middle-drag correction did not initially cover ordinary wheel events
interrupting a Command-wheel zoom. The scroll surface now rejects those events
through the Command-wheel gesture's existing 140 ms idle deadline. Delayed clip
movement also keeps the zoom's takeover position. Ordinary scrolling resumes
after the gesture commits.

The user also reported that one or two wheel motions zoomed excessively.
Previously, each line delta or 40 precise pixels applied a factor of 1.2,
without limiting accelerated packets. For example, ten units in a single
packet could request roughly 6.2 times the scale. Command-wheel now uses a
factor of 1.06 per unit and caps each packet to one unit in either direction.
Two accelerated packets therefore change scale by at most about 12%, while
smaller precise deltas remain proportional. Middle-drag sensitivity is
unchanged. This is a packet bound, not a claim that a physical wheel detent
always produces exactly one event.

The regression dispatches window-bound Command-wheel events through AppKit,
covering line and precise-pixel input, both directions, and normal/inverted
appearance. It checks that residual ordinary wheel input does not commit the
gesture, the zoom preview remains stable, delayed clip movement is rejected,
two accelerated packets stay within the scale bound, and ordinary scrolling
works after commit. All eight small-document rows passed, and all eight rows
passed on the 16,825-page ARM manual in 72.35 seconds. CTest passed **9/9 suites**
in 93.97 seconds, including the Command-wheel and middle-drag regressions.
Physical sensitivity and smoothness still need the user's retest.

## Physical and visual checks — accepted

The user reviewed the reader and reported no defects, which closes this list
for v2.

Use one reader window. Close automated test windows before requesting physical
input; do not run UI automation while the user is checking scrolling.

- External physical mouse with Mos: external 120 Hz display, then built-in.
- Physical trackpad: external 120 Hz display, then built-in.
- Start/stop, immediate restart, short and long pauses, reverse direction,
  cross page gaps, high zoom, fit width, normal and inverted appearance.
- No blank flash, page jump, scale change, text misalignment at handoff, or
  scrollbar size/position jump.
- Selection/copy, links/context menu, TOC/page entry, Back/Forward, tabs,
  resize/reload, and dark/light appearance.
- Compare the same pages with Preview. Close Preview after comparison so only
  the reader remains for further physical scrolling.

Automated wheel delivery does not establish physical mouse, Mos, or trackpad
behavior; these observations are the user's review of the release build.
