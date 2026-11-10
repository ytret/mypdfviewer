# File lifecycle (SPEC-v1 §10.5)

The registry watches each loaded PDF and its parent directory with
`QFileSystemWatcher`. It debounces changes for 250 ms and re-establishes file
watches after replacement. If the parent disappears, it watches the nearest
existing ancestor so recreation can recover. Directory events with an unchanged
file stamp are ignored. Inactive restored documents remain lazy.

Identity uses canonical paths plus device/inode. A replacement at the same path
keeps its document ID. A rename within the watched directory is recognized by
identity, updates titles and persisted location, and follows the new path.
Explicitly opening another known alias/rename uses the same record. Other moves
use Locate; there is no disk-wide search.

## Read, validate, switch

Initial opens and Locate prepare synchronously. Automatic reload and explicit
Retry read bytes on a registry-owned pool with at most two workers. The shared
`readFileSnapshot` checks descriptor identity, size, and nanosecond modification
and change times before/after reading, and compares the final path to the open
file. A partial or replaced file cannot mutate the immutable bytes displayed by
existing views. After the background read, PDFKit validation and metadata
extraction run on the GUI thread. The path stamp is checked again before and
after metadata work.

Every request, file event, and retry advances the record's generation. An event
invalidates pending results immediately, before its debounce expires. Completion
requires the same live record, path, and generation. Workers/completions hold
weak records; closing the last tab cancels its timer and cannot resurrect the
record or publish an obsolete result. Destruction joins outstanding byte reads;
receiver-bound queued callbacks are removed by QObject teardown.

A validated candidate is staged in every loaded native view before the registry
publishes it. Tabs first capture anchors, zoom, appearance, and sidebar paths.
Any failed attachment vetoes publication; staged views reattach the retained old
revision and restore their captured state. Successful publication replaces the
shared outline while its predecessor remains alive through model rebinding.
Each tab then restores its own reading/sidebar state and effective appearance.
Outline expansion/selection matches paths and titles instead of revision IDs.
Hidden views retain deferred restoration until valid native geometry is available.

Shortened documents clamp anchors to the last remaining page while retaining the
within-page coordinates. History entries referring to removed pages are pruned
from both Back and Forward; valid entries remain independent per tab.

## Failure and recovery

An unavailable, unstable, invalid, locked, or unattached candidate keeps the prior
revision visible in every loaded tab. A non-modal message offers Retry and
Locate. Missing tabs without a revision retain the existing Retry/Locate/Close
recovery panel and saved reading state.

Failures retry after 0.5, 1, 2, and 4 seconds, then stop until another relevant file
event or explicit Retry. A new event resets that budget. Retry supersedes pending
work and starts an immediate asynchronous read. Locate validates its selected
path before changing the record; successful recovery updates all associated tabs.
The application never serializes or writes PDFs.

## Verification

```sh
cmake -S . -B build-native -DBUILD_TESTING=ON
cmake --build build-native
ctest --test-dir build-native --output-on-failure
MYPDFVIEWER_TEST_PDF='/absolute/path/to/manual.pdf' \
  build-native/adapter_test largeDocumentLifecycle
MACDEPLOYQT=/opt/homebrew/bin/macdeployqt scripts/package-macos.sh \
  build-native build-native/file-lifecycle/mypdfviewer.app build-notice-sources
```

On macOS 15.7.9 / Apple Silicon / Qt 6.12.0, all seven CTest groups pass.
`file_lifecycle` exercises native views in separate windows, invalid in-place
writes, atomic replacement, subsequent in-place writes after watch reattachment,
shortening and history pruning, per-view zoom/appearance/filter restoration,
same-directory rename and continued watching, removal/recreation, transaction
veto/rollback, explicit Retry, superseded queued reads after Locate, record close
during preparation, and bounded retry exhaustion followed by event recovery.
Existing session tests also cover lazy startup and missing-file recovery with
asynchronous Retry. Fixture hashes/bytes remain unchanged by viewer operations.

An opt-in large-document check is provided for a readable copy of the supplied
447-page ARM manual. It tests two different positions, zoom modes, and appearance
settings across invalid content followed by atomic replacement, and compares both
original and temporary-copy SHA-256 hashes. This check could not run here because
macOS denied reading the manual under Documents, including the attempt to stage
a temporary copy. The seven passing groups use generated fixtures. No user
session data is used by tests.
The standalone bundle is `build-native/file-lifecycle/mypdfviewer.app`; packaging
checks bundle-local/system dependencies and applies an ad-hoc signature. Release
acceptance is now covered by the [v1 release candidate workflow](release-candidate.md),
which also ran both opt-in checks using a readable ARM manual copy supplied later.
Final user acceptance and the v1 tag are pending; signing/notarization remain deferred.
