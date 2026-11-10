# macOS v1.1 release candidate

The candidate is **v1.1-rc1**, a bugfix release for macOS 15 or later. The bundle
version is 1.1, build 2. Final visual acceptance is pending; no release tag is
created by the packaging workflow.

## Changes to test

1. Failed PDF updates show a compact banner above the retained document.
2. Scroll notifications no longer rebuild the inversion filters or reapply the
   native appearance. The adapter hosts PDFKit directly in its Qt widget's native
   view. Compare transient scrolling quality with Preview in both color modes;
   this still requires user verification.
3. Fit-width resizing captures the reading anchor before native geometry changes
   and preserves its unrounded PDF coordinates across repeated resizes.
4. PDFKit no longer has a separate foreign Qt window that can receive focus
   without the reader's menubar. Test activation, window switching, and reopening.
5. Tabs, toolbar, status text, and other controls use the regular macOS system
   font size, replacing Qt's smaller class-specific defaults.
6. Inversion uses an sRGB tone-curve wrapper around the native display filter,
   avoiding the excessive glyph weight of linear-light inversion. The filter
   layer follows display backing scale and changes without implicit animations.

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
  --manual 'build-native/Arm A-profile - Architecture Reference Manual - M.a.a - DDI0487.pdf'
```

The defaults use `build-v1.1-rc/` and `build-release/v1.1-rc1/`. Existing output
directories are never overwritten. For a new run, supply another
`--output-dir`; retain failed-run logs. The workflow builds Release, runs all
seven CTest groups (including the new regression cases), runs large-manual
acceptance/lifecycle tests, packages dependencies/notices, signs and verifies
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
`MyPDFViewer-v1.1-rc1-macOS-arm64.zip` (architecture follows host),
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

Check all six reports:

- Trigger an invalid update on a copy of a PDF. The banner should be compact,
  the previous PDF should stay readable, and Retry/Locate should work. Restore a
  valid file and verify the banner clears.
- Compare slow/fast scrolling with Preview at the same physical page size.
  Check freshly revealed pages in Normal and Inverted modes for the reported
  transient blur. Check settled inverted text for excessive boldness as well.
- In fit width, repeatedly widen/narrow the window and resize the TOC sidebar.
  The same PDF location should remain at the top, except when document bounds
  require clamping.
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
