# Adapter foundation (SPEC-v1 §10.1)

Implemented on macOS 15 with the prototype's real PDFKit PDFView and display-time
Core Image inversion. The [application shell](application-shell.md) now provides multiple tabs/windows,
centralized opening, duplication, and transfers. Cmd-click opens a destination
tab. Application history remains for step 3.

## Boundary and ownership

`preparePdfDocument(path, generation, error)` reads a stable byte snapshot and
extracts revision-local page labels and outlines on the GUI thread. Descriptor
and path identity, size, and nanosecond modification/change times guard the read.
This is preparation only: an invalid candidate never changes a displayed view.
Reload scheduling, retry, and registry-level generation cancellation are step 5.

`PdfRevision` shares const bytes and metadata. Each `PdfView` creates an independent
PDFDocument from those bytes. This deliberately avoids relying on PDFKit's mutable
selection, annotations, or caches being safe to share between native views. ARC
owns native objects; no PDFKit types escape the adapter. No production code calls
PDF serialization or writing APIs. Form protection includes page zero, which
PDFKit can cache before the document delegate is installed, and lazily created
pages. PDFAnnotation.type values lack the slash used in subtype constants.

`captureState` returns zero-based page and the top-left viewport position relative
to the displayed, rotated crop rectangle, with x right and y down. Fractions can
fall outside [0,1] when the viewport includes page margins. Restoration clamps
page indices and native scroll bounds. Explicit destination zoom is retained.
Fit Width and Fit Page are persistent modes; a native scale gesture enters Manual.
Appearance mode and effective inversion have separate setters; system appearance
observation is step 4.

`restoreState` keeps the latest requested state until the view is visible and has
native geometry. `readyForRestore` is emitted on attachment readiness. Native page,
scale, and clip-bounds notifications produce coalesced `stateChanged` events using
context-bound queued callbacks. There is no repeating toolbar timer. Page and zoom
fields are protected while focused; native mouse interaction hands Qt focus back
to the container. The Edit menu routes standard Copy to the native selection.

Link mouse gestures are consumed before PDFKit navigation. Both ordinary and
Command clicks emit a C++ destination and Qt modifiers (Command is ControlModifier
on macOS). PDFActionGoTo is intercepted as well. External actions are suppressed
at this stage; web-link policy is left for the navigation work. Native Back/Forward
is disabled so the future TabController can own history without two active stacks.

## Transfer strategy

Recreate the destination native view from shared revision and captured ViewState,
then destroy the source. A native NSView is never reparented across Qt foreign-window
containers. The integration test demonstrates transfer from a tab host into another
window, including independent zoom and within-page restoration. This adopts the
spec's conservative fallback directly; live native reparenting is not a dependency.
The shell's transfer commands are implemented in step 2.

Before native view release, callbacks/notification observers are disconnected,
then Qt's foreign-window container is destroyed. Qt cancels queued callbacks when
the adapter QObject dies.

## Verification

On Apple Silicon / macOS 15.7.9, Apple Clang 17 and Homebrew Qt 6.12:

```sh
cmake -S . -B build-native -DBUILD_TESTING=ON
cmake --build build-native
ctest --test-dir build-native --output-on-failure
```

The test needs a logged-in graphical macOS session and window-server/clipboard
access; a headless or restricted sandbox cannot run this native integration test.
It generates small PDFs in a temporary directory with labels, outlines, internal
and external-file links, rotated crop boxes, text, and form widgets. It checks:

- Shared immutable bytes, distinct native documents, independent state and zoom.
- Within-page capture/restore, rotated crop coordinates, deferred hidden-tab restore.
- Persistent fit modes on resize and transition to Manual after native scaling.
- Link interception and Command modifiers without movement of the source view.
- External-file suppression, native text selection and responder-chain copying.
- Actual native Command-C and Command-0 through the application menus.
- Native click focus after editing page controls and toolbar refresh.
- Recreated views in another window; safe destruction with queued restoration.
- Unchanged source SHA-256 after reading operations; failed candidate retention.

A minimal standalone smoke bundle can be made with the Qt deployment tool from
the same Qt installation used for the build:

```sh
scripts/package-macos.sh build-native /tmp/reader-smoke/mypdfviewer.app build-notice-sources
open /tmp/reader-smoke/mypdfviewer.app
```

Prepare `build-notice-sources` as described in the
[release candidate guide](release-candidate.md). The output path must not already
exist. Override `MACDEPLOYQT` if necessary. The
script deploys Cocoa and dependent libraries, removes development-only library IDs
and rpaths, ad-hoc signs, then verifies every Mach-O dependency resolves inside the
bundle or in macOS. It does not perform release signing or notarization. The Nix
shell remains available; this packaging run used the native Homebrew build.

The relocated bundle was launched with Finder/LaunchServices outside the development
shell and displayed the supplied 447-page ARM manual. Live checks covered page entry,
scrolling, Command-0, and inversion toggling. Terminal access to Documents was denied
by macOS privacy, so the manual's hash was not checked; fixture hashes were checked
by the native test. Final rendering equivalence with Preview remains the user's
visual acceptance. Release notices and full acceptance/packaging checks remain step 6.
