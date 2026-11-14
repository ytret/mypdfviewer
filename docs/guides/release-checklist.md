# Release acceptance checklist

Layer: guide. Manual checks to run against a packaged build before accepting a
release. Automated evidence, sources of known gaps, and reproduction commands are
in the topic documents; this file is copied into release output as `TESTING.md`.

## Prepare

Extract the ZIP, move `My PDF Viewer.app` to any convenient folder, and open it.
Qt and Nix do not need to be installed. Personal candidates are not notarized.
To test without touching the current session, use separate reading state:

```sh
'/path/to/My PDF Viewer.app/Contents/MacOS/mypdfviewer' \
  --state-dir /tmp/mypdfviewer-testing '/path/to/manual.pdf'
```

Use a copy, not an original, for any test that rewrites a PDF. The viewer itself
must never modify a source file.

Reported display configurations used for the physical checks:

- 27-inch 4K monitor, macOS “Looks like” 2304 × 1296, 120 Hz.
- 15-inch MacBook Air M4 built-in display, “Looks like” 1440 × 932, 60 Hz.

Do not change display settings for the test.

## Launch and packaging

- Launch the delivered app on macOS 15 or later; it must not require a development
  shell or a separately installed Qt.
- Open a PDF from Finder/Open With, the command line, the Open dialog (multiple
  files), and by dropping it on a window.
- Open the large ARM manual; it should reach a usable view promptly and keep other
  windows responsive.

## Scrolling and rendering

- Compare slow and fast scrolling with Preview at the same physical page size and
  page, using a physical trackpad and, if available, an external mouse with Mos.
- Check freshly revealed pages in Normal and Inverted modes for transient blur or
  boldness, and settled inverted text for excessive weight.
- Scroll quickly in both directions through new pages in Inverted mode; look for
  white pages or horizontal flashes as pages enter the viewport.
- Sustain scrolling through the ARM register tables around physical page 14567 at
  176 %. Text should appear as pages enter the viewport; compare slow trackpad
  movement, fast movement, and momentum with Preview. Repeat after switching
  appearances several times.
- At 182 % in Inverted mode, repeat swipes through the tables around physical page
  8345 and through the contents near physical page 17.
- Start, stop, and immediately restart scrolling; pause briefly and for longer;
  reverse direction; cross page gaps. There should be no page jump, scale change,
  blank flash, text misalignment, or scrollbar size/position change.

## Zoom and resize

- In Fit Width, repeatedly widen and narrow the window and resize the Contents
  divider. The same PDF location should stay at the top, except where document
  bounds require clamping.
- Drag the window edge slowly in both directions, then make quick width reversals
  on a large PDF. During the drag, check for transient side gaps, a changed
  reading position, or two copies of a page at different scales.
- Zoom with pinch, middle-button drag, and Cmd+wheel. Zoomed text should stay
  sharp, the reading position should remain stable, and ordinary scrolling should
  resume afterwards.
- Switch between Fit Width, Fit Page, and manual zoom; check that fit modes
  survive window and Contents resizing.

## Contents and navigation

- Filter a large outline as you type: matching entries and ancestors remain,
  unrelated children disappear, arrow keys and Enter work, Escape clears.
- Check the no-outline and no-matches messages.
- Turn Follow Reading off and on; confirm the current section is highlighted, and
  that the global highlight setting still selects the section or its ancestor.
- Use the Contents context menu: open in this tab, new tab, new window; middle
  click opens a new tab; Collapse parent works.
- Enter labels such as `iv` or `D1-123`, a plain physical number, and `#38`.
  Invalid and ambiguous input should leave the view unchanged and show a message.
- Follow internal links with a click and with Cmd-click; confirm the source view
  does not move for Cmd-click and that Back/Forward restore the actual position.
- Follow an HTTP(S) link; it should open in the default browser.

## Reading tools and copy

- Browse is the default tool: drag to pan, and check the fist cursor. Switch to
  Select Text, select across several lines, and copy with Cmd+C.
- Select text while previews are visible (during or right after scrolling),
  double-click a word, and replace an existing selection by pressing elsewhere.
- Check selection color in Normal and Inverted modes and while previews cover the
  page.
- Check link hover cursors in both tools, including zoomed pages.

## Appearance

- Toggle Follow System, Normal, and Inverted in View > Page Colors and with Cmd+I.
- Change the macOS appearance while reading; Follow System should follow it and
  explicit overrides should ignore it.
- Confirm images and diagrams invert, controls keep the system theme, and
  selection/copying and reading positions survive mode changes.
- Open Settings (Cmd+,): change startup options and new-document defaults, close
  and reopen the window, and restart to confirm they apply. Write failures should
  be visible with Retry.

## Windows, tabs, and menus

- Arrange windows across displays; duplicate tabs; check independent positions,
  zoom, and page colors.
- Reorder tabs, move a tab to another window and to a new window, and close the
  source window when it becomes empty.
- Use tab shortcuts (Cmd+1–9, Cmd+Shift+[/], Control+Tab) while the PDF has
  keyboard focus.
- Switch apps, windows, and tabs; focus the PDF, Contents search, page entry, and
  Settings. Close the active window, close all windows, and reopen from the Dock.
  Menus must stay visible and shortcuts must target the intended document.
- Compare UI text with system controls on both displays, move a window between
  them, and check the minimum window size for clipped controls.
- Check Help > About My PDF Viewer for version, Git revision, and a dirty marker
  on a modified build.

## Persistence and reload

- Quit and reopen with a multi-window session; confirm windows, tab order, active
  tabs, positions, zoom, page colors, and Contents state are restored.
- Close a document's last tab, then reopen the file; its remembered reading state
  should return.
- Make a saved file unavailable, then Retry, Locate, and Close; other tabs must
  keep working.
- On a copy, trigger an invalid update. The banner should be compact, the previous
  PDF should stay readable, and Retry/Locate should work. Restore a valid file and
  confirm the banner clears.
- Try in-place writes and rename-over replacement on a copy; all open views should
  reload and keep their state.
- Confirm source PDF hashes and modification times are unchanged after reading,
  navigating, zooming, inverting, and reloading.

## Gaps to keep visible

These are known and documented rather than newly reported:

- The ARM repeat profile's frame-gap p99 (19.597 ms) is retained as a known gap;
  repeated-run consistency is open. See `docs/architecture/macos/scrolling.md`
  (Known gaps).
- Physical momentum and Preview comparisons are manual checks by nature; as
  documented, they remain part of this list.
- The readiness probe and large-manual pixel suites exclude inverted appearance,
  selection, and find highlights.
- Linux interactive behavior (Wayland/X11, mixed DPI, file-manager integration)
  still needs manual verification.

## Reporting a defect

Include the candidate version, macOS and Qt versions, PDF and page, display and
appearance mode, zoom mode, exact steps, and a screenshot or short recording for
visual issues. Keep observations separate from suspected causes; passing existing
tests does not establish that a reported visual defect is fixed.
