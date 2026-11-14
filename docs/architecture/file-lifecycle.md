# File lifecycle

Layer: shared architecture. Covers file identity, watching, reload transactions,
retries, and missing files. The registry is shared; byte reading and native
document preparation are implemented per platform.

## Identity and watching

The registry watches each loaded PDF and its parent directory with
`QFileSystemWatcher`. It debounces changes for 250 ms and re-establishes file
watches after replacement. If the parent disappears, it watches the nearest
existing ancestor so recreation can recover. Directory events with an unchanged
file stamp are ignored. Inactive restored documents remain lazy.

Identity uses canonical paths plus device/inode. A replacement at the same path
keeps its document ID. A rename within the watched directory is recognized by
identity, updates titles and the persisted location, and follows the new path.
Explicitly opening another known alias or rename uses the same record. Other
moves use Locate; there is no disk-wide search.

## Read, validate, switch

Initial opens and Locate prepare synchronously. Automatic reload and explicit
Retry read bytes on a registry-owned pool with at most two workers. The shared
`readFileSnapshot` checks descriptor identity, size, and nanosecond modification
and change times before and after reading, and compares the final path to the open
file. A partial or replaced file cannot mutate the immutable bytes displayed by
existing views. After the background read, document validation and metadata
extraction run on the GUI thread; the path stamp is checked again before and
after metadata work.

Every request, file event, and retry advances the record's generation. An event
invalidates pending results immediately, before its debounce expires. Completion
requires the same live record, path, and generation. Workers and completions hold
weak records; closing the last tab cancels its timer and cannot resurrect the
record or publish an obsolete result. Destruction joins outstanding byte reads,
and receiver-bound queued callbacks are removed by QObject teardown.

A validated candidate is staged in every loaded native view before the registry
publishes it. Tabs first capture anchors, zoom, appearance, and Contents paths.
Any failed attachment vetoes publication; staged views reattach the retained old
revision and restore their captured state. Successful publication replaces the
shared outline while its predecessor remains alive through model rebinding. Each
tab then restores its own reading and Contents state and effective appearance.
Contents expansion and selection match paths and titles instead of revision IDs.
Hidden views retain deferred restoration until valid native geometry is available.

Shortened documents clamp anchors to the last remaining page while retaining
within-page coordinates. History entries that refer to removed pages are pruned
from both Back and Forward; valid entries remain independent per tab.

## Failure and recovery

An unavailable, unstable, invalid, locked, or unattached candidate keeps the
prior revision visible in every loaded tab. A non-modal banner above the retained
document offers Retry and Locate; it is sized to its content rather than taking
half the window. Missing tabs without a loaded revision keep the Retry, Locate,
and Close recovery panel and their saved reading state.

Failures retry after 0.5, 1, 2, and 4 seconds, then stop until another relevant
file event or explicit Retry. A new event resets that budget. Retry supersedes
pending work and starts an immediate asynchronous read. Locate validates its
selected path before changing the record; successful recovery updates all
associated tabs. The application never serializes or writes PDFs.

## Platform notes

- **macOS**: byte snapshots and metadata extraction are shared; PDFKit validation
  and page/outline extraction stay on the GUI thread. Loading is otherwise
  synchronous on the GUI thread for initial opens and asynchronous for reload.
- **Linux**: Qt PDF parses each revision from an immutable in-memory snapshot that
  it keeps alive for its lifetime. A replacement is parsed before attaching, so a
  failed attach or invalid reload preserves the previous revision. Reload
  recovery runs through the same registry and shell banner.

## Verification

- `file_lifecycle` (interactive, macOS): separate-window native views, invalid
  in-place writes, atomic replacement, continued watching after reattachment,
  shortening with history pruning, per-view zoom/appearance/Contents restoration,
  same-directory rename and continued watching, removal and recreation,
  transaction veto and rollback, explicit Retry, superseded queued reads after
  Locate, record close during preparation, bounded retry exhaustion followed by
  event recovery, and the compact reload banner layout.
- `appearance_persistence` (interactive, macOS): lazy startup, missing-file
  recovery, and asynchronous Retry within restored sessions.
- `largeDocumentLifecycle` (opt-in, macOS): reload of the supplied ARM manual
  copy through invalid content and atomic replacement, with source hashes checked.
- `linux_adapter`: invalid revisions and shell reload recovery.

All fixtures are temporary copies; tests never use user documents or saved state.
Manual replacement-workflow checks are in the
[release checklist](../guides/release-checklist.md).
