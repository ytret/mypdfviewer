# macOS v1.1 release candidate

The candidate is **v1.1-rc10**, a bugfix release for macOS 15 or later. The bundle
version is 1.1, build 11. Rc10 lets prepared pages scroll through the gap up
to the next page before PDFKit checks visibility again.

## Changes to test

1. Failed PDF updates show a compact banner above the retained document.
2. Newly revealed pages use a display-density temporary image rendered by
   PDFKit while its native sharp tiles arrive. Both Normal and Inverted modes
   are covered, including the previously uninverted first image. Temporary-image
   density is refreshed after zoom changes, and rotated/cropped pages retain
   the same drawing orientation as native tiles. UI state still
   updates while scrolling. Compare slow/fast scrolling with Preview on both
   reported displays, including complex pages and quick changes of direction.
3. Fit-width resizing captures the reading anchor before native geometry changes
   and preserves its unrounded PDF coordinates across repeated resizes.
4. PDFKit no longer has a separate foreign Qt window that can receive focus
   without the reader's menubar. Test activation, window switching, and reopening.
5. Tabs, toolbar, status text, and other controls use the regular macOS system
   font size, replacing Qt's smaller class-specific defaults.
6. Inversion runs inside PDFKit's native page/tile drawing context, replacing
   rc1's document-level Core Image filters that made text look etched. Temporary
   page images use the same drawing. Small serif glyphs retain native weight
   and edge contrast in the automated comparisons. Appearance changes keep the
   same native document/pages, reading position, selection, and copying.
7. Fit Width updates the visible page display for each window drag event and
   preserves the reading position. PDFKit applies the final geometry when the
   drag ends, avoiding repeated layout of the entire document during the drag.
8. Blank paper stays dark in Inverted mode while PDFKit prepares a page. The
   inverted temporary image has its own layer, so a late native thumbnail
   cannot draw over it. Test the ARM manual at 135% around physical pages 18–25
   and 13014, including quick changes of direction.
9. Visible pages receive a display-density temporary image while PDFKit
   prepares native tiles during sustained scrolling. Switching appearance
   rebuilds the native view with the current document so page visibility checks
   do not slow down on successive switches. During vertical scrolling in large
   documents, AppKit can move prepared pages between PDFKit visibility checks.
   Test around physical page 14567 of the ARM manual at 176% in both appearances.
   Repeat consecutive swipes around physical page 8345 at 182% in Inverted
   mode and through physical pages 14–22 in the contents.

The temporary-image workaround uses public layer APIs but depends on PDFKit's
observed image representation; OS updates require retesting. Temporary images
are limited to 32 MiB each and 4096 pixels per dimension; rotating a bitmap can
require another 32 MiB working buffer transiently. At extreme zoom they
can have reduced detail until the native tiles arrive. Check responsiveness on
complex pages because preparing a temporary image is synchronous.
No session schema change is needed. Existing v1 state remains compatible. The
PDF renderer remains native PDFKit and source documents remain read-only.

## Build and package

Use Apple's Command Line Tools, CMake, Python 3, and a single Qt 6.8+ toolchain.
The verified toolchain for the previous candidate, also used for this work, is
Homebrew Qt 6.12.0 on Apple Silicon / macOS 15.7.9. Do not mix Qt installations in
a build directory.

With matching dependency notices already prepared:

```sh
MACDEPLOYQT=/opt/homebrew/bin/macdeployqt python3 scripts/release-macos.py \
  --qt-prefix /opt/homebrew/opt/qtbase \
  --notice-sources build-notice-sources \
  --manual 'build-native/Arm A-profile - Architecture Reference Manual - M.a.a - DDI0487.pdf' \
  --output-dir build-release/v1.1-rc10
```

The defaults use `build-v1.1-rc/` and `build-release/v1.1-rc10/`. Supply a new
`--output-dir` for each additional run to preserve earlier packages and logs.
The workflow builds Release, runs all
seven CTest groups (including the new regression cases), runs large-manual
acceptance/lifecycle and temporal scrolling tests, packages dependencies/notices, signs and verifies
the bundle, and launches a relocated copy with isolated state and a clean
environment. It records source and document hashes, produces an archive and
checksums, and does not commit or tag.

To prepare notices initially, use `python3 scripts/prepare-notice-sources.py
build-notice-sources`. Details about pinned upstream archives, other Qt
toolchains, licenses, and the existing signing policy are in the
[v1 packaging guide](../v1/release-candidate.md). Source PDFs are not distributed.
The ScreenCaptureKit dependency is used only by the regression test executable,
which captures its own test windows; it is not linked into the shipped app.

Outputs include `My PDF Viewer.app`,
`MyPDFViewer-v1.1-rc10-macOS-arm64.zip` (architecture follows host),
`manifest.json`, `SHA256SUMS`, `TESTING.md`, and `logs/`.

## Final user checks

Launch the packaged app with separate reading state if desired:

```sh
'/path/to/My PDF Viewer.app/Contents/MacOS/mypdfviewer' \
  --state-dir /tmp/mypdfviewer-v1.1-testing '/path/to/manual.pdf'
```

Use these reported display configurations, without changing your normal display
settings:

- 27-inch 4K monitor, “Looks like” 2304 × 1296.
- 15-inch MacBook Air M4 built-in display, “Looks like” 1440 × 932.

Check all nine reports.

- Trigger an invalid update on a copy of a PDF. The banner should be compact,
  the previous PDF should stay readable, and Retry/Locate should work. Restore a
  valid file and verify the banner clears.
- Compare slow/fast scrolling with Preview at the same physical page size.
  Check freshly revealed pages in Normal and Inverted modes for the reported
  transient blur. Check settled inverted text for excessive boldness as well.
- Scroll quickly in both directions through new pages in Inverted mode.
  Check for white pages or horizontal flashes as the pages enter the viewport.
- Sustain a scroll through the register tables around physical page 14567 of
  the ARM manual at 176%. Check that text appears as pages enter the viewport
  and compare slow trackpad movement, fast movement, and momentum with Preview
  on the 120 Hz display. Repeat after switching appearances several times.
  At 182% in Inverted mode, repeat the swipes through the tables around
  physical page 8345 from the 15:00:59 recording and the contents near
  physical page 17 from the 15:23:14 recording.
- In fit width, repeatedly widen/narrow the window and resize the TOC sidebar.
  The same PDF location should remain at the top, except when document bounds
  require clamping.
- Drag the window edge slowly in both directions, then make quick width
  reversals on a large PDF. During the drag, check for transient side gaps, a
  change in reading position, or two copies of a page at different scales.
- Switch apps, windows, and tabs; focus the PDF and Qt fields; close the active
  window; close all windows and reopen from the Dock. Menus should remain visible
  and shortcuts should act on the intended document.
- Compare UI text with system controls on both displays, move the window
  between them, and check the minimum window size for clipped controls.
- Toggle Follow System/Normal/Inverted, verify image/diagram inversion, and
  confirm that selection/copying and reading positions survive the changes.

Also reopen an existing v1 session and exercise normal navigation, duplicates,
reload, and quit/restart. Automated success does not replace these physical
display, intermittent-menu, and Preview-comparison checks.

Record acceptance or remaining defects against each bug in the
[verification notes](verification.md). Do not call the final v1.1 release accepted
until the developer has completed the visual checks.
