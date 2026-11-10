# Application shell (SPEC-v1 §10.2)

The shell supports multiple windows and ordered PDF tabs while keeping PDFKit's
native rendering, selection, and copying. All file requests from Finder, command
line arguments, and Open dialogs pass through `ApplicationController::openFile`.
Dialogs and the command line accept multiple PDFs.

## Ownership and identity

`ApplicationController` owns reader windows and the `DocumentRegistry`. `MainWindow`
presents tabs and binds its controls only to the active `TabController`. Each tab
owns its PDF view and has a UUID; windows and document records also have UUIDs.
Inactive view notifications cannot overwrite the active toolbar. Switching tabs
ends toolbar-field editing and returns focus to the selected document.

The registry merges canonical paths, including symlink aliases, and remembers
filesystem device/inode identity to recognize a rename while the record is open.
Replacement at the same canonical path keeps the same identity. Ordinary opening
focuses the most recently active matching tab across all windows, including
explicit duplicates. It restores a minimized target window. No extra PDF bytes or
native handles are loaded for an existing-tab request.

Tabs share immutable revisions and metadata but create independent native
PDFDocuments. Duplicate Tab copies the source position, zoom, and appearance mode,
inserts next to the source, and activates the copy. Cmd-click uses the same path
with an internal-link destination and its explicit zoom intent. The source does
not navigate. Application history and the searchable sidebar are implemented in
[step 3](reading-navigation.md).

The registry holds weak references: closing the last tab releases the record and
PDF bytes. Document resume records and session persistence belong to step 4.
Loading is currently synchronous on the GUI thread, as in the adapter foundation.
Watcher scheduling, coordinated reload, and asynchronous generation checks remain
step 5.

## Commands

| Command | Shortcut or interaction |
| --- | --- |
| New Window | Cmd+N |
| Open PDFs | Cmd+O; supports multiple selection |
| Duplicate Tab | Cmd+Shift+D |
| Close Tab | Cmd+W; closes the window when it was the last tab |
| Close Window | Cmd+Shift+W |
| Next / Previous Tab | Cmd+Shift+] / Cmd+Shift+[; also Control+Tab / Control+Shift+Tab |
| Select Tab 1–9 | Cmd+1 through Cmd+9 |
| Reorder tabs | Drag within the tab bar |
| Move Tab to New Window | Window menu or tab context menu |
| Move Tab to another window | Window > Move Tab to Window |
| Select another window | Window menu |
| Retry a failed open | Retry button or File > Retry Opening PDF |
| Quit application | Cmd+Q |

Transfers preserve the logical tab ID, history, sidebar, and captured view state, create a new native
view in the target, then remove the source. A failed native attachment leaves the
source intact. Fit modes recompute for the destination viewport. The target tab
activates next to its current tab, and an emptied source window closes. Native
views are never reparented across windows. Freeform drag detachment is not provided.

Closing the last window keeps the macOS application running. A window-independent
File menu retains New Window, Open, and Quit. After the last foreign-window host
is destroyed, the controller reinstalls that native menu on a queued callback;
this avoids stale, empty menus from the closed reader. Dock reopening creates an empty
window when none remain. A narrow AppKit bridge wraps Qt's application-delegate
reopen callback, preserves its original implementation, and queues the controller
callback with a guarded lifetime. Quit exits all windows.

Failed opens remain visible as error tabs with Retry and Close. Other tabs retain
their loaded revisions and state. Reading and duplication commands are disabled
for an unloaded tab. Missing-session Locate recovery is part of step 4.

## Verification

Build and run in a graphical macOS session:

```sh
cmake -S . -B build-native -DBUILD_TESTING=ON
cmake --build build-native
ctest --test-dir build-native --output-on-failure
```

The `adapter_foundation` test continues to verify native rendering behavior,
focus/Copy, state restoration, form protection, and unchanged source hashes.
`application_shell` exercises real PDFKit views and checks:

- Independent duplicate position, zoom, native documents, and inherited appearance.
- Active-only toolbar updates, field focus handoff, tab insertion and reordering.
- Shared opening for Finder events, symlink aliases, existing duplicates, and renames.
- Transfer to existing/new windows with ID, within-page position, and zoom retained.
- Native Cmd-click destination tabs without source movement.
- Actual native Cmd+Shift+], Cmd+1, and Cmd+W while PDFKit has focus.
- Retry after an unavailable file appears; an invalid open preserves good tabs.
- Closing the last tab releases its record and callbacks; native application-menu
  New Window and the Dock-reopen delegate work with no reader windows.

On macOS 15.7.9 / Apple Silicon, the standalone build was packaged with
`scripts/package-macos.sh`. All 27 Mach-O files passed dependency verification,
and the bundle passed strict signature verification. The packaged app displayed
the supplied 447-page ARM manual; live UI checks covered duplicate tabs,
independent page positions, tab-selection shortcuts, transfer to a new window,
closing views, and New Window. The Nix development-shell pattern is unchanged.
