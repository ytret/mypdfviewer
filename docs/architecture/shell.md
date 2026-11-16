# Application shell

Layer: shared architecture. Covers windows, tabs, commands, menus, document
focus, and the Settings entry point on both platforms. Native menu mechanics are
in [macos/adapter.md](macos/adapter.md); behavior here is portable unless stated.

## Ownership

`ApplicationController` owns reader windows, the `DocumentRegistry`, session and
settings stores, the Settings window, and the fallback menu bar. `MainWindow`
presents tabs and binds its toolbar, menus, and Contents panel only to the active
`TabController`. Each tab owns its adapter view and a UUID; windows and document
records have UUIDs too.

Inactive views cannot overwrite the active toolbar. Switching tabs ends
toolbar-field editing and returns focus to the selected document; native page,
zoom, and clip notifications from inactive views are ignored. Closing the last
tab of a window closes that window. Closing the last window keeps the macOS
application running.

## Opening a document

All routes — Finder or desktop Open With, command-line arguments, the Open
dialog (multiple selection), dropped files, and session restoration — call
`ApplicationController::openFile`:

1. Resolve the requested file's identity in the registry.
2. If a record or tab already matches, focus the most recently active matching
   tab across windows and restore a minimized target window.
3. Otherwise create a tab, load the document, and apply saved resume state or the
   new-document defaults.
4. Keep failures visible as error tabs with Retry and Close; leave other tabs
   untouched.

Startup work runs from the first event-loop turn rather than in `main()`. Qt
asks AppKit to activate the application while launching; ordering the first
window front before that completes can leave the app frontmost without a key
window when the pointer moves during restoration. Launching first and showing
the window afterwards keeps the reader window key, so its menu bar and active
appearance are correct.

The registry merges canonical paths (including symlink aliases) and remembers
device/inode identity so an open document is recognized after a rename.
Replacement at the same path keeps the document ID. Opening an already open
document does not load extra bytes or native handles. Details are in
[file lifecycle](file-lifecycle.md).

## Duplicates and transfers

**Duplicate Tab** copies the source position, zoom, page-color mode, and
Contents state into an independent tab inserted next to the source, which is then
activated. Duplicates do not share history or sidebar state. A destination tab
opened from a link uses the same path with the link's destination and explicit
zoom intent; the source tab does not move.

Transfers preserve the logical tab ID, history, Contents state, and captured view
state. The destination creates a new native view from the shared revision and
captured state, then the source view is removed; a failed attachment leaves the
source intact. Fit modes recompute for the destination viewport, the tab
activates next to the target window's current tab, and an emptied source window
closes. Native views are never reparented between windows. Freeform drag
detachment is not offered. Search is transient and is not copied by duplicate or
transfer; the new tab starts with its find bar hidden and no active search.

## Commands

`src/app/command_catalog.*` is the single list of persistent commands: each
entry has an ID, title, category, scope, default sequences, optional aliases,
and whether it is configurable. Menus and toolbars bind their `QAction`s through
`ApplicationController::bindAction()`, which applies the resolved shortcut and
reapplies it when Settings changes. The table below lists default shortcuts;
everything except Quit and Select Tab 1–9 can be rebound from
**Settings > Shortcuts**.

| Command | Default shortcut or interaction |
| --- | --- |
| New Window | Cmd+N |
| Open… | Cmd+O; supports multiple selection |
| Duplicate Tab | Cmd+Shift+D |
| Close Tab | Cmd+W; closes the window when it was the last tab |
| Close Window | Cmd+Shift+W |
| Next / Previous Tab | Cmd+Shift+] / Cmd+Shift+[; Ctrl+Tab / Ctrl+Shift+Tab alias |
| Select Tab 1–9 | Cmd+1 through Cmd+9; fixed |
| Reorder tabs | Drag within the tab bar |
| Move Tab to New Window | Window menu or tab context menu |
| Move Tab to Window | Window menu |
| Select another window | Window menu |
| Retry a failed open | Retry button or File > Retry Opening PDF |
| Find | Ctrl+F (Linux) / Cmd+F (macOS); opens or focuses the find bar |
| Find Next / Previous | F3 / Shift+F3 or Cmd+G / Cmd+Shift+G |
| Filter Contents | Ctrl+Alt+F (Linux) / Cmd+Option+F (macOS) |
| About | Help > About My PDF Viewer |
| Settings… | Cmd+,; Edit menu |
| Quit | Cmd+Q; fixed |
| Page scrolling | Configurable page keys; see [navigation](navigation.md) |

On Linux, Ctrl replaces Cmd and Alt replaces Option; a configured Command chord
on macOS maps to Qt's Control modifier. Shortcut normalization stores only
overrides that differ from the defaults; an explicitly cleared command stays
unbound. A sequence that cannot be validated (unsupported key, reserved key, or
another command's binding) is rejected. A hand-edited settings file is resolved
in catalog order: the first conflicting command keeps its binding, later ones
fall back to their defaults when free and otherwise become unbound. See
[persistence](persistence.md) for the stored form.

## Menus and document focus

A reader window owns the native menu bar: File, Edit, View, Go, Window, and Help.
While no reader window is focused, AppKit shows the window-independent fallback
menu from `ApplicationController::defaultMenu_`, so New Window, Open, Settings,
and Quit stay reachable with no windows open. After the last reader host is
destroyed the controller reinstalls that menu on a queued callback, avoiding a
stale empty menu from the closed window. Dock or desktop reopening creates an
empty window when none remain.

Full-text Find, Find Next, and Find Previous actions are installed only when the
active adapter supports text search, which both adapters now do. **Filter
Contents** is a separate command: it shows the Contents sidebar, focuses its
filter field, and selects the existing text. `focusOutlineSearch()` remains
callable for tests. Find is disabled for tabs without a loaded searchable
document; Next and Previous follow the visible find bar and known results.

Which menu bar AppKit shows is decided by Qt, not by the controller: Qt installs
a window's menu bar only for the window it considers focused, and its Cocoa
plugin claims that focus only while Qt's own view is the window's first
responder. A native PDF view holds the keyboard so PDFKit receives key events,
so the macOS adapter lends the responder to the Qt view for one turn whenever the
page takes focus or its window becomes key, then takes it back. Both entry points
matter: a click or tab switch in an already key window, and a window that already
had the page focused before AppKit made it key (for example a document opened in
the background). Skipping the handshake leaves the fallback menu in place, so
Close Tab and Close Window lose both their menu items and their shortcuts. See
[macos/adapter.md](macos/adapter.md) for the implementation.

## Settings

**Settings…** opens a single auxiliary window (a tool window on macOS so it does
not replace the reader's menu bar). Cmd-W closes the panel while it holds the
keyboard and closes the document otherwise: a hidden panel is not active, even
though Qt keeps its platform active flag. Closing the panel hands keyboard
focus back to the most recently used reader, because macOS orders the panel's
key window out without promoting another window, and every shortcut would be
dropped until the reader was clicked. The General page edits startup
restoration, defaults for new documents, and the global current-section
highlight. The Shortcuts page groups every configurable command by category,
filters by title or key, and provides Clear, Reset, and Reset All. Edits
validate before they are applied and show the conflicting or reserved key
inline; valid edits apply to every open window and menu immediately and save
automatically. Write failures are shown in the window with Retry. Preference
semantics are in [persistence](persistence.md).

## Failed and missing documents

Failed opens remain visible as error tabs with Retry and Close; other tabs keep
their loaded revisions. Reading and duplication commands are disabled for an
unloaded tab. Session-restored files that are unavailable become missing-file
tabs with Retry, Locate, and Close, retaining their saved reading state.

## Verification

The shared shell is covered by:

- `application_shell` (interactive): shared opening routes, symlink aliases,
  existing-tab selection, renames, duplicate independence, active-only toolbar
  updates, transfer to existing and new windows, Cmd-click destinations, native
  tab shortcuts, retry and invalid opens, record release, the fallback menu, and
  Dock reopening.
- `nativeMenuActivation` and `nativeMenuFollowsDocumentFocus` (interactive):
  focused-window menu installation, Close Tab/Close Window items, Cmd+W
  routing, and the page-focus-to-window-key ordering.
- `settingsMenu` (interactive): native application menu preservation while the
  panel is active, and Cmd-W routing — panel first, then the document it
  uncovered — with focus returning to the reader. Also `fileDropOverPdfPane`
  and `aboutDialog` (interactive).
- `settings` (offscreen): preference storage, startup policy, control binding,
  key-binding persistence and normalization, conflict/reset behavior, the
  Shortcuts page, and reader focus after the close shortcut closes the panel.
- `key_bindings` (offscreen): catalog defaults, swap-aware conflict resolution,
  validation rules, unknown/fixed IDs, document whitelists, and sequence
  ownership.
- `search_shell` (Linux, offscreen): find-action enablement, find-bar lifecycle,
  active-tab gating, background state across tab switches, rebinding Find and
  Filter Contents, and dropping search from duplicate and transferred tabs.
- `customMenuShortcutWithNativeFocus` and `fallbackMenuShortcuts` (macOS,
  interactive): rebound native menu equivalents with PDFKit focus and the
  window-independent Preferences item.

Manual checks for menus, focus, and display sizing remain manual.
