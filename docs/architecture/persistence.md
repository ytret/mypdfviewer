# Appearance, persistence, and settings

Layer: shared architecture. Covers per-tab page colors, session checkpoints,
document resume records, restoration, and application preferences. Files,
watching, and reload transactions are in
[file lifecycle](file-lifecycle.md); rendering of inverted pages is in
[macos/rendering.md](macos/rendering.md) and
[linux/adapter.md](linux/adapter.md).

## Page colors

Each tab stores `FollowSystem`, `Normal`, or `Inverted` independently of its
effective colors. **View > Page Colors** selects all three modes, and **Cmd+I**
toggles an explicit Normal/Inverted override. New documents start from the
configured default. Duplicates inherit the mode and transfers retain it.

Effective inversion is derived: `FollowSystem` tracks the application light/dark
appearance, `Normal` and `Inverted` ignore theme changes. Application controls
keep the system style and are not inverted with the pages. Removing inversion
restores the normal display without changing the document, zoom, or reading
position.

## Session checkpoint

`StateStore` writes `state-v1.json` under `QStandardPaths::AppDataLocation`
(normally `~/Library/Application Support/ytret/My PDF Viewer/` on macOS).
Session structure and the document resume index share one schema-1 JSON
checkpoint, so they cannot come from different completed writes. `QSaveFile`
commits an atomic replacement with direct-write fallback disabled. Rapid changes
debounce for 600 ms; quit flushes synchronously before windows and native views
are destroyed, and a quit guard prevents teardown events from writing an empty
replacement session. A crash therefore restores the last completed checkpoint.
Queued navigation intent is captured if quit arrives before the platform applies
a native scroll or zoom update.

The checkpoint contains stable application IDs, canonical paths, remembered file
identities, window geometry and maximization, ordered tabs and active selections,
anchors, zoom modes and factors, page-color modes, and Contents state. Contents
state includes visibility, width, filter text, selection, scroll position,
filtered expansion, and the unfiltered expansion to restore when the filter
clears. Outline paths store titles and sibling positions; restoration matches
titles if a position changes. Revision-local outline IDs, native handles, and
widget pointers are never serialized. Navigation history is deliberately
session-memory only, and no PDF bytes are stored.

Caption capture identifies the page near the horizontal centre below the page
gutter, which avoids persisting a preceding rotated page when Fit Page at the end
of a document exposes only its thin edge.

## Resume ownership

A monotonic activity rank chooses each document's resume owner across windows and
duplicates. The rank is checkpointed even if that view has already closed, so an
older view closing later cannot replace it. Switching views preserves the
previous owner before promoting the newly active tab. Ordinary scrolling only
schedules a checkpoint; it does not walk or serialize the outline. Closing a
document and reopening it restores the remembered reading and Contents state and
document identity. Canonical paths merge aliases, and remembered filesystem
identity can recognize an explicitly opened rename without searching the disk.

## Startup restoration

Startup reconstructs every window and tab with its saved state before loading
active documents. Other document records load when selected. Tabs sharing a
visible record may create their independent views after it loads while sharing
the immutable revision. Position restoration uses the adapter's deferred
geometry-ready path, and off-screen geometry is resized or clamped to an
available display. Requested files then use the same registry/open route, so a
file already restored is focused rather than opened twice.

If `reopenSession` is disabled, startup opens an empty window instead. If
`restoreReadingState` is disabled, documents open at page 1 using the
new-document defaults.

## Missing and invalid documents

Missing or unreadable files retain their tabs, anchors, modes, and pending
Contents state. **Retry** reloads the remembered path. **Locate…** validates the
selected PDF before changing the shared record, updates its path and identity,
and attaches every associated view with its retained state. **Close Tab** is
available in the recovery panel too. An invalid selection keeps the prior record
and state and shows the failure. Recovered documents clamp saved pages through
the adapter when necessary.

Invalid JSON, invalid references or reading values, and unsupported schemas start
a usable empty window with a visible warning. Writes are disabled for that run,
including at quit, leaving the original file byte-for-byte intact for recovery.
To resume saving after recovery, move that file aside while the app is closed and
relaunch. Failed atomic writes also leave the last completed checkpoint intact and
display a warning.

## Settings

`SettingsStore` writes `settings-v1.json` next to the session checkpoint. The
Settings window edits it and saves automatically:

| Preference | Effect |
| --- | --- |
| Reopen windows and tabs at startup | Restore the previous session structure. |
| Restore previous reading state | Restore page, zoom, page colors, and Contents state; otherwise new documents use the defaults. |
| Zoom / custom zoom percentage | Default zoom and factor for new documents without restored state. |
| Page colors | Default page-color mode for new documents. |
| Show Contents | Default Contents visibility for new documents. |
| Follow reading in Contents | Default for new documents; each tab remembers its own value afterwards. |
| Highlight the current section | Global; applies to every tab, independent of following. |
| Keyboard shortcuts | Override-only map of command ID to a sequence; empty means unbound. |

### Key bindings

`keyBindings` is an additive schema-1 object mapping command IDs from
`src/app/command_catalog.*` to one PortableText `QKeySequence` string. An absent
object means no customizations. Only overrides are stored: a binding equal to
the command's default is normalized away, while an empty string records an
explicit unbinding. Unknown IDs produce a warning, fixed commands such as Quit
are ignored, and both are dropped on the next save.

On load, invalid sequences (unparseable text, truncated chords, more than one
chord), reserved or unsupported keys, and non-configurable commands are rejected
without changing the stored file. Conflicts are resolved in catalog order: the
first command keeps the sequence, while a later command falls back to its
defaults if they are free and otherwise becomes unbound. The resolver accepts a
direct swap of two defaults. Duplicate keys in a hand-edited file therefore
produce a deterministic result with a visible warning. Unknown properties and
this object are additive, so older builds can still read a file that contains
them; an older build may drop the binding data if it writes the file back.

Invalid or unreadable settings start with defaults and a visible warning in the
Settings window; write failures keep the previous file and offer Retry. Settings
never store PDF data or reading positions.

## Verification

- `state_storage` (offscreen): complete JSON round trips, lossless filesystem
  identity, atomic replacement, and byte-for-byte preservation of corrupt or
  future state.
- `settings` (offscreen): preference storage, startup policy, control binding,
  key-binding round trips, override normalization, reset/save failures, and the
  Shortcuts page, using unavailable documents to avoid native windows.
- `key_bindings` (offscreen): catalog defaults, conflict and swap resolution,
  validation of reserved/editing/document keys, unknown and fixed IDs, and
  document binding extraction.
- `outline_restoration` (offscreen): Contents expansion restoration and title
  measurement bounds.
- `appearance_persistence` (interactive, macOS): real appearance notifications
  and native content filters, override precedence, position/zoom stability across
  theme changes, multiwindow restoration, duplicate resume ownership,
  Contents filter/visibility, quit-snapshot protection, lazy inactive loading,
  restored-open deduplication, off-screen recovery, debounced writes, missing
  files with Retry/Locate shared across views, and unchanged source bytes.
- `settings_integration` (interactive, macOS): reading defaults applied to real
  PDFs, duplicate/transfer inheritance, and Settings menu access.
- `readingSnapshotLatency` (interactive, macOS): checkpoint cost with a large
  saved Contents expansion.

Tests use temporary application-data directories and never the user's saved
state. Manual quit/relaunch and theme checks remain manual.
