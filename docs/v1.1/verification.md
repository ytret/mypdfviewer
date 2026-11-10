# v1.1 implementation and verification

Status: candidate implementation prepared; developer visual acceptance pending.
The source bug list remains the acceptance checklist, not a list of closed bugs.

## Findings and changes

| Bug | Evidence and implementation | Regression coverage | Remaining acceptance |
| --- | --- | --- | --- |
| 1: large reload banner | Baseline probe: 408 px of an 825 px reading area. Give the document layout stretch and bound the banner to its content; revised probe: 56 px. | `reloadBannerLayout`: reject a staged revision, retain the old PDF, check geometry/actions at 700×450 and 1100×900, recover via Retry. Existing reload/rollback tests remain. | Visual review of the real reload error and long messages. |
| 2: transient scrolling blur in both modes | Scroll updates previously reset native appearance and assigned new filter objects. Make those updates idempotent, retain the filter graph while scrolling, disable implicit filter animations, and keep native PDFKit hosting in the Qt widget. This removes identified sources of rendering churn; it does not prove they were the only cause of the reported blur. | `renderingPixels` checks filter identity survives scrolling; existing navigation, copy, zoom, and large-document tests exercise native rendering. | Compare newly revealed pages against Preview at the same physical size in both modes. This bug remains unaccepted until that comparison passes. |
| 3: fit-width position drift | Baseline resizing shifted a page-relative anchor from approximately 0.3500 to 0.3666. Capture before native resize; retain the unrounded PDF anchor between geometry changes until the reader scrolls. The stronger test found and eliminated cumulative pixel-rounding drift as well. | `resizeReadingAnchor`: six cycles of five widths on ordinary and rotated/cropped pages, tolerance 0.002 of page height, plus fit-width and overflow assertions. Existing fit-page/manual zoom tests remain. | Live resizing, TOC sidebar resizing, and document-boundary behavior in normal reading. |
| 4: disappearing native menus | Qt selects a native menubar from its focus window, with a global fallback. A foreign PDF QWindow can receive focus without the reader's menubar. Host the actual PDFView directly inside a native QWidget, keeping focus ownership with the reader window. The exact original intermittent sequence has not been reproduced. | `nativeMenuActivation`: 16 reader-window activations with PDF/TOC focus, actual visible NSMenu checks, correct native Duplicate Tab shortcut routing, active-window closure. Existing no-window/Dock reopen and restoration tests remain. | Repeat the original intermittent workflow and app switching with the packaged candidate. |
| 5: small UI text | Baseline effective tab font was 11 pt while AppKit's regular system size was 13 pt. Set the application font explicitly from the native system size, replacing Qt's smaller class defaults without multiplying by screen pixel density. | Native shell regression checks effective sizes of tabs, tool buttons, TOC, and fields; minimum-size banner checks also run. | Readability and unclipped controls on both reported physical displays; TOC/fields already used 13 pt in the baseline probe, so their perceived size still needs review. |
| 6: excessive inverted text weight/blur | Linear-light inversion excessively brightens antialiased glyph edges. Wrap inversion with sRGB encode/decode tone curves, match the layer's display backing scale, and restore its original scale when removing filters. Native pages, documents, and selection stay intact. | Current-process ScreenCaptureKit snapshots compare actual composited glyph area and edge contrast across three Normal/Inverted round trips. The old single filter added about 39% ink on the fixture; the revised path measured about 88% of Normal-mode glyph area and 96% of edge contrast, within the test's bounds. Existing Follow System, overrides, duplicate/restart, and source-hash tests remain. | Developer visual acceptance of text, images/diagrams, and scrolling on both displays. |

The glyph test permits 80–110% of the Normal-mode ink area and 85–115% of its
horizontal edge contrast. Fractional native tile placement and offscreen filter
composition can change individual antialiasing pixels; the test therefore checks
weight and sharpness rather than requiring byte-identical inverted pixels. It
captures only the test process's own window and does not require permission to
capture other applications.

Implementation references: Apple's
[Core Image color-management documentation](https://developer.apple.com/documentation/coreimage/cicontextoption/workingcolorspace)
documents the linear working space; the
[filter reference](https://developer.apple.com/library/archive/documentation/GraphicsImaging/Reference/CoreImageFilterReference/index.html)
describes the tone curves. Qt's
[Cocoa menu implementation](https://github.com/qt/qtbase/blob/6.12/src/plugins/platforms/cocoa/qcocoamenubar.mm)
selects the focus-window menubar or global fallback. The rendering and focus
changes are in `src/platform/macos/pdf_view.mm`; layout is in
`src/ui/tab_controller.cpp`; the application font is configured in
`src/platform/macos/application_events.mm`.

## Automated runs and release evidence

Development toolchain: Apple Clang 17, Homebrew Qt 6.12.0, Apple Silicon,
macOS 15.7.9, a graphical desktop with 2× backing scale. The initial seven-group
baseline passed. After implementing the new regressions, all seven groups passed
in 22.05 seconds. The final Release workflow reruns them, then the opt-in large
ARM manual acceptance and lifecycle checks, before packaging.

Commands and artifact descriptions are in the
[release candidate guide](release-candidate.md). After a successful release run,
the authoritative evidence is generated alongside the candidate:

- `build-release/v1.1-rc1/logs/tests.log` and `tests.xml`: all seven CTest groups.
- `logs/large-document.log`: supplied manual acceptance/lifecycle and PDF hash checks.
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

Pending for all six bugs. Test with the 27-inch 4K monitor at “Looks like”
2304×1296 and the 15-inch MacBook Air M4 built-in display at 1440×932. In
particular, do not close bug 2 based only on the filter-identity regression or
bug 4 based only on synthetic activation cycles. Record the tested candidate,
PDF/page, display, steps, and result when the candidate is reviewed.
