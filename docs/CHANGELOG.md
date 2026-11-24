# Changelog

Brief release history. Behavior is documented in the topic documents; entries
below link to them instead of repeating design detail. Earlier per-release
plans, specifications, and acceptance records are preserved in git history.

## Unreleased version

### Added

- Full-text search on Linux and macOS: Ctrl+F/Cmd+F, match case, highlighted
  matches with a distinct current match, Find Next/Previous (F3/Shift+F3 or
  Cmd+G/Cmd+Shift+G), reading-page origin with wrapping, and a 1000-result cap
  with exact `1000+` detection. Linux uses a background worker; macOS scans
  PDFKit page strings incrementally and mirrors highlights into previews. A
  successful revision change clears search. See
  [navigation](architecture/navigation.md), the
  [Linux adapter](architecture/linux/adapter.md), and the
  [macOS adapter](architecture/macos/adapter.md).
- Configurable keyboard shortcuts. Every persistent menu and toolbar command,
  plus page scrolling, now resolves through one command catalog. **Settings >
  Shortcuts** filters commands, validates conflicts and reserved keys, and
  supports Clear, Reset, and Reset All. Overrides apply immediately to every
  window and persist in `settings-v1.json`; defaults preserve platform
  conventions. **Filter Contents** (Ctrl+Alt+F / Cmd+Option+F) shows the
  Contents sidebar and focuses its filter. See
  [shell](architecture/shell.md), [navigation](architecture/navigation.md), and
  [persistence](architecture/persistence.md).

### Changed

- Lower the minimum Qt version to 6.4.2 for Ubuntu 24.04. Older Qt builds
  use palette-based system appearance and Poppler Qt 6 for internal PDF links.

- Linux opens large PDFs about four times faster: page sizes measured during
  metadata preparation are reused by the view, and the outline no longer
  re-walks the page tree for every entry. See
  [linux adapter](architecture/linux/adapter.md).
- Find now opens full-text search on both platforms; the Contents filter has
  its own configurable **Filter Contents** command. See
  [navigation](architecture/navigation.md).
- Linux page keys now use the same 40-pixel arrow step as macOS, use the scroll
  area's page step for Page Up/Down, map Home/End to the document bounds, and
  consume unbound whitelisted page keys instead of falling through. See
  [Linux adapter](architecture/linux/adapter.md).
- Trackpad pinch zoom on macOS composes every frame inside a 120 Hz display
  interval: the whole-page fallback is drawn at display density into a shared
  surface instead of at the live zoom density, cutting the worst frame from
  about 13 ms to under 7 ms on a 16,825-page manual. See
  [macOS rendering](architecture/macos/rendering.md).

### Fixed

- Command-line startup now focuses the restored document window even if the
  pointer moves while the session loads. Startup work runs after Qt finishes
  launching, so AppKit activates the application before the first window is
  ordered front; previously the window could be frontmost without becoming key,
  leaving the fallback menu bar and an inactive-looking reader until a click.
- Zoom commands from the toolbar, View menu, and shortcuts show their result at
  once instead of after PDFKit lays the document out, and consecutive commands
  (stepper clicks, Zoom In held down) no longer stall per step. On a large manual
  that layout spends 250-450 ms walking annotations at 10-20 %, so the window
  used to stay at the old scale while it froze; the new scale is now on screen
  within one display frame and PDFKit lays out once, behind the preview, when the
  commands stop. The final layout no longer scans the whole document once per
  annotation: the visible-page answer is cached for the current layout, cutting
  the final setter from 245-263 ms to 42-52 ms on the ARM manual at 10-21 % and
  leaving only PDFKit's 19-52 ms continuous layout behind the cover. See
  [macOS rendering](architecture/macos/rendering.md) and
  [zoom layout](architecture/macos/zoom-layout.md).
- Page colors on wide-gamut displays: PDFKit draws a device-RGB image without
  color matching when it needs no upscaling, so preview rasters and native tiles
  showed different colors for the same figure. Image color spaces are now
  declared in memory when a revision is prepared; the file on disk is untouched
  and unparsable or encrypted documents are left alone. Costs 90 ms on a 155 MB
  manual and is invisible on ordinary documents. See
  [color-management](architecture/macos/color-management.md).
- In system dark appearance, preview selection highlights used the dark UI
  color while PDFKit kept the light selection color on normal paper; both
  surfaces now match.
- Closing the Settings window no longer disables the reader's shortcuts.
  Closing the focused panel leaves macOS with no key window, so Cmd-W vanished
  until the reader was clicked; the controller now hands the keyboard back
  after the panel hides. A hidden panel also kept its Qt active flag, which made
  the reader's Close Tab action swallow Cmd-W as if Settings were still front.
  See [shell](architecture/shell.md).

## v3

### Added

- Settings window (**Cmd+,**) with startup restoration, defaults for new
  documents (zoom, page colors, Contents visibility, following the reading
  position), and a global current-section highlight option. See
  [persistence](architecture/persistence.md).
- **Collapse parent** in the Contents context menu, and a current-section
  highlight that also selects an ancestor when the exact section has no
  destination. Following the reading position can be turned off per tab. See
  [navigation](architecture/navigation.md).
- Text selection made while previews are visible is mirrored on the preview
  surface and handed to PDFKit when the view synchronizes. See
  [scrolling](architecture/macos/scrolling.md).

### Changed

- Interactive macOS tests moved behind an explicit build option, with display
  selection and a restructured `tests/` tree. See [testing](guides/testing.md).
- Faster Contents expansion, collapse, and restoration; a saved expansion state
  no longer slows macOS document opening. See
  [opening](architecture/macos/opening.md).
- Smoother and sharper zooming: interactive wheel zoom, zoom previews, and
  preview-to-native handoffs. See [rendering](architecture/macos/rendering.md).

### Fixed

- Selected text was invisible or wrongly colored on inverted paper and in
  previews.
- Native menu items could disappear, and menu bar actions could be ignored after
  focus changes. See [shell](architecture/shell.md).
- White lines and rectangles while zooming.
- The selection cursor did not update after scrolling, and the Browse cursor
  could stay stuck after window or CLI activation.

## v2

- Replaces the macOS scroll path with a dedicated scroll surface and preview
  layer: `PDFView` stays frozen while prepared page rasters move, and PDFKit
  catches up only at a hidden handoff. Page-count heuristics and bounds
  notification suppression are gone. See
  [scrolling](architecture/macos/scrolling.md) and
  [rendering](architecture/macos/rendering.md).
- Adds an About window with version, Git revision, and a dirty-worktree marker,
  plus an application icon.
- Adds middle-button drag zoom and Cmd+wheel zoom.
- Adds Browse and Select Text tools, with a fist cursor for Browse.
- Opens PDFs dropped on the window in a new tab.
- Adds context menus for Contents entries and PDF links with open in this tab,
  new tab, or new window; middle click opens a new tab.
- Adds horizontal scrolling to deeply nested Contents entries.
- Makes reading-state capture cheap by caching outline expansion paths, so the
  first checkpoint after a pause no longer stutters.
- Improves opening a large manual with saved Contents expansion, and fixes
  preview cursor, handoff, and low-zoom rendering defects found during
  acceptance.

Known gaps are listed in [scrolling](architecture/macos/scrolling.md); physical
momentum and smoothness checks stay manual.

## v1.2

- Adds Arch Linux support through Qt PDF. The Linux viewer shares tabs, reading
  state, navigation, and reload behavior with macOS. See
  [linux](architecture/linux/adapter.md).
- Fixes distorted macOS page thumbnails.
- Improves macOS scrolling in large PDFs: pages are prepared in the background,
  the viewport can keep moving while an uncached page renders, and blank paper
  follows the current page-color mode. Superseded by the v2 scroll surface.

## v1.1

Bug-fix release for the nine reported v1 defects, all on macOS:

- Failed PDF updates show a compact banner above the retained document.
- Scrolling no longer shows transient bold or blurred text in either page-color
  mode.
- Fit-width resizing keeps the reading position instead of drifting downward.
- The native menu bar follows document focus, so menu items stop disappearing.
- Controls use the regular macOS system font size instead of Qt's smaller
  class defaults.
- Inverted mode no longer renders text blurry or overly bold.
- Live window resizing in Fit Width keeps the reading position and avoids
  overlapping renders.
- Inverted fast scrolling no longer flashes white pages.
- Sustained scrolling in the large ARM manual no longer arrives blank or stalls
  between swipes.

The release shipped with occasional trackpad scrolling stutter open at the
developer's request. Rendering and scrolling changes from this release are
documented in [rendering](architecture/macos/rendering.md); most were later
replaced by the v2 scroll engine.

## v1

Initial macOS release for macOS 15+, with native PDFKit rendering and a read-only
guarantee:

- Multiple windows and tabbed PDFs, existing-tab activation, duplicate tabs, and
  tab transfer between windows. See [shell](architecture/shell.md).
- Searchable Contents with live filtering, ancestor context, keyboard selection,
  page labels and physical page entry, internal links, and Back/Forward history.
  See [navigation](architecture/navigation.md).
- Follow System, Normal, and Inverted page colors per tab, session restoration,
  per-document resume state, and recoverable missing-file tabs. See
  [persistence](architecture/persistence.md).
- Automatic reload on external file changes, including atomic replacement,
  retained documents on failure, and bounded retries. See
  [file lifecycle](architecture/file-lifecycle.md).
- Standalone `.app` packaging with bundled Qt, dependency notices, and
  verification that the bundle runs outside the development environment. See
  [packaging](guides/packaging.md).
