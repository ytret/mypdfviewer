# Appearance and persistence (SPEC-v1 §10.4)

Each tab stores FollowSystem, Normal, or Inverted independently of its effective
colors. **View → Page Colors** selects all three modes; the existing **Cmd+I**
shortcut toggles an explicit Normal/Inverted override. New documents start in
FollowSystem. Duplicates inherit the mode and transfers retain it.

Qt's platform-backed `QStyleHints::colorSchemeChanged` observation updates every
existing PDF view. FollowSystem uses inversion only in dark appearance; overrides
ignore theme changes. Application controls keep the system style. Core Image
inversion is attached to PDFKit's document view, including images. The outer
PDF view and its scrollbars keep the Qt UI's light/dark appearance independently
of the page-color override, so inversion does not turn dark borders white.
The filter is reapplied when PDFKit replaces its document view. Removing it
preserves the native document, zoom, and viewport position. No PDF
serialization or writing is involved.

## Storage and resume ownership

`StateStore` writes `state-v1.json` under
`QStandardPaths::AppDataLocation` (normally
`~/Library/Application Support/ytret/My PDF Viewer/`). One schema-1 JSON checkpoint
contains both session structure and a document resume index, so these cannot
come from different completed writes. `QSaveFile` commits an atomic replacement
with direct-write fallback disabled. Rapid changes debounce for 600 ms; quit
flushes synchronously before any windows or native views are destroyed. The quit
guard prevents teardown events from saving an empty replacement session. A crash
therefore restores the last completed checkpoint. Queued navigation intent is
also captured if quit arrives before PDFKit applies the native update.

The checkpoint contains stable application IDs, canonical paths, remembered file
identities, window geometry/maximization, ordered tabs and active selections,
anchors, zoom modes/factors, appearance modes, and sidebar state. Sidebar state
includes visibility/width, filter, selection, scroll, filtered expansion, and the
unfiltered expansion to restore when the filter clears. Outline paths contain
titles and sibling positions; restoration matches titles if a position changes.
Revision-local outline IDs and native/widget pointers are never serialized.
Navigation history is intentionally session-memory only. No PDF bytes are stored.

A monotonic activity rank chooses each document's resume owner across windows and
duplicates. Its rank is checkpointed even if that view has already closed; an
older view closing later cannot replace it. View switches preserve the previous
owner before promoting the newly active tab. Ordinary native scroll events only
schedule a checkpoint; they do not repeatedly walk/serialize the outline.
Closing a document and opening it again restores the remembered reading/sidebar
state and document identity. Canonical paths merge aliases; remembered filesystem
identity can recognize an explicitly opened rename without searching the disk.

Invalid JSON, invalid references/reading values, and unsupported schemas start a
usable empty window with a visible warning. Writes are disabled for that run,
including at quit, preserving the original file byte-for-byte at its original
path for recovery. To resume saving after recovery, move that file aside while
the app is closed and relaunch. Failed atomic writes also leave the last completed
checkpoint intact and display a warning.

## Startup and missing documents

Startup reconstructs every window/tab and its saved state before loading active
documents. Other document records load on selection. Tabs sharing a visible
record may eagerly create their independent views after its load; their immutable
revision remains shared. Position restoration uses the adapter's existing deferred
geometry-ready path. Off-screen geometry is resized/clamped to an available
display. Finder/CLI requests then use the same registry/open route, selecting an
existing restored tab rather than creating a duplicate.

Missing or unreadable files retain their tabs, anchors, modes, and pending sidebar
state. **Retry** loads the remembered path. **Locate…** validates the selected PDF
before changing the shared record, updates its path/identity, and attaches every
associated view with its retained state. **Close Tab** is also available directly
in the recovery panel. An invalid selection retains the prior record/state and
shows the failure. Recovered documents clamp saved pages through the native
adapter when necessary. Automatic watching, coordinated replacement/reload,
generation cancellation, and history pruning are covered in the
[file lifecycle notes](file-lifecycle.md).

Viewport capture now identifies the page near the horizontal center below the
page gutter. This avoids persisting the preceding rotated page when Fit Page at
the end of a document exposes only its thin edge above the intended page.

## Verification

```sh
cmake -S . -B build-native -DBUILD_TESTING=ON
cmake --build build-native
ctest --test-dir build-native --output-on-failure
MACDEPLOYQT=/opt/homebrew/bin/macdeployqt scripts/package-macos.sh \
  build-native build-native/appearance-persistence-final/mypdfviewer.app build-notice-sources
```

All six CTest groups pass on macOS 15.7.9 / Apple Silicon with Qt 6.12.0.
`state_storage` checks complete JSON round trips, lossless filesystem identity,
atomic replacement, and byte-for-byte corrupt/future-state preservation.
`appearance_persistence` drives the native platform appearance notification and
inspects PDFKit's actual content filters. It covers override precedence, stable
position/zoom across theme changes, multiwindow restoration, IDs, duplicate resume
ownership, filter/visibility, quit snapshot protection, lazy inactive loading,
ordered tabs/active selection, restored-open deduplication, off-screen recovery,
debounced writes, missing-file Retry/Locate shared across views, and unchanged
source bytes. Existing adapter, shell, and reading/navigation checks also pass.
Tests use temporary application-data directories, never the user's saved state.

The standalone bundle contains 28 Mach-O files with only bundle-local/system
dependencies. Strict signature verification passes. In a real Cmd+Q/relaunch of
that bundle, the supplied 447-page ARM manual restored physical page 69 (label
7147), Fit Width, the “debug” TOC filter and expanded ancestors, and explicit
Inverted mode. A screenshot confirmed inverted PDF content alongside normal
system-themed macOS controls. The final app remains available at
`build-native/appearance-persistence-final/mypdfviewer.app`.
