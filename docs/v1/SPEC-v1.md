# Implementation specification — macOS v1.0

## 1. Scope and authority

Implement [DESIGN-v1.md](DESIGN-v1.md) in C++20 / Qt Widgets with an
Objective-C++ PDFKit adapter. Target macOS 15 first and preserve the prototype's
approved native rendering. Keep application logic portable for a later Linux
adapter; Linux implementation and validation are not part of this release.

This is an implementation plan, not an implementation. Section 11 proposes
defaults for details left open in the design; those are not prior user decisions.

Deliver multiple tabbed windows, searchable TOC, internal-link navigation and
history, page labels, continuous scrolling, zoom, appearance modes, persistence,
and automatic reload. Exclude editing, saving PDFs, text search, thumbnails,
personal bookmarks, password entry, external-file links, and other page layouts.

## 2. Component boundaries

```mermaid
flowchart TB
    App[ApplicationController] --> Windows[ReaderWindow instances]
    Windows --> Tabs[TabController instances]
    App --> Registry[DocumentRegistry]
    Tabs --> Registry
    Tabs --> Outline[Outline model and filter]
    Tabs --> History[NavigationHistory]
    App --> Store[StateStore]
    Tabs --> Store
    Registry --> Document[Platform document adapter]
    Tabs --> View[Platform view adapter]
    Document --> PDF[PDFKit document]
    View --> Native[Native PDFView]
```

Suggested source groups: `app/`, `documents/`, `navigation/`, `state/`, `ui/`,
and `platform/macos/`. Prefer small concrete classes; introduce interfaces at the
platform boundary, not a general plugin or command framework.

| Component | Responsibility |
| --- | --- |
| ApplicationController | Own windows; route Finder, CLI, and dialog opens; locate existing tabs; coordinate startup and quit. |
| ReaderWindow | Own tab presentation, menus, toolbar, sidebar, and active-tab bindings. |
| TabController | Own reading state, history, appearance override, and one platform view. |
| DocumentRegistry | Identify open files; own document records; coordinate loading and reload across tabs. |
| DocumentRecord | Hold location, immutable current revision, load status, and watcher state. |
| OutlineModel / Filter | Present the shared outline tree through a per-tab filtered view. |
| NavigationHistory | Maintain per-tab Back/Forward state independently of PDFKit history. |
| StateStore | Serialize session structure and document resume records atomically. |

One document record may serve many tabs. Each tab has its own PDFView and its own
position, zoom, history, TOC state, and appearance mode. Share immutable metadata.
Validate native PDFDocument sharing early; if independent views interfere, use
separate native handles backed by the same immutable PDF bytes.

## 3. Data model

Use plain C++/Qt value types across the platform boundary:

- `DocumentId`, `WindowId`, `TabId`: opaque stable application identifiers.
- `DocumentLocation`: last-known path plus file identity information.
- `RevisionId`: monotonically increasing generation within a document record.
- `PageIndex`: zero-based internally; physical page numbers are one-based in UI.
- `Anchor`: page index and page-relative viewport position, normalized against
  the displayed crop box with a documented top-left coordinate convention.
- `Destination`: anchor or page target plus any explicit destination fit/zoom
  intent. Native PDF destinations are converted inside the adapter.
- `ZoomState`: FitWidth, FitPage, or Manual with an explicit scale factor.
- `AppearanceMode`: FollowSystem, Normal, or Inverted; never persist only the
  currently effective inversion boolean.
- `ViewState`: anchor, zoom state, and appearance mode.
- `OutlineNode`: revision-local ID, title, optional destination, and children.
- `TabState`: document ID, view state, sidebar/filter/expansion state, and status.
- `WindowState`: geometry, ordered tabs, and active tab ID.
- `DocumentResumeState`: most recently active view and relevant sidebar state.

Outline IDs are not assumed stable across file revisions. Restore expansion and
selection by outline path/title when possible; otherwise use reasonable defaults.
No serialized state contains PDFKit pointers or Qt widget addresses.

## 4. Platform adapter contract

Split the prototype's combined open/render interface into document and view
responsibilities:

- Document operations: prepare a revision, expose page count/labels and outline,
  resolve destinations, and report unsupported or invalid documents.
- View operations: attach a revision, capture/restore view state, navigate, set
  zoom mode, set effective inversion, and focus native document interaction.
- View events: position/scale changes, navigation intent including click
  modifiers, and readiness for state restoration.

Use native notifications and view observation to drive controls and persistence;
remove the prototype's periodic toolbar polling. Coalesce rapid scroll events.
Do not overwrite a page/zoom field while the user is editing it.

Keep PDFKit and AppKit operations on the GUI thread initially. Background work
may read file bytes; dispatch results back through generation-checked callbacks.
Extract metadata once per revision without rendering every page. Large outline
work should yield to the event loop where necessary.

Host the real PDFView as in the prototype. Preserve selection/copy, crop-box
display, continuous vertical layout, and display-time Core Image inversion.
Suppress editing actions and keep form widgets read-only in memory. Never invoke
PDF serialization or document-writing APIs.

Disconnect callbacks before destroying a view. Destroy Qt's foreign-window
container before releasing its native NSView. Ensure delayed callbacks cannot
access closed tabs or obsolete revisions.

## 5. Windows, tabs, and commands

All opening paths use one application-level route:

1. Resolve the requested PDF's identity.
2. If an existing tab matches, focus it unless duplication was explicit.
3. Otherwise create a tab, load the document, and restore its resume state or
   initialize Fit Width and Follow System.
4. Keep failures visible and recoverable without disturbing other tabs.

Duplicate Tab copies the current view and appearance into an independent tab.
Cmd-click on an internal link creates another view at that destination without
moving the source view. A newly duplicated tab does not share mutable history.

The active tab supplies window controls and sidebar contents. Rebind signals on
selection changes so inactive views cannot overwrite the active toolbar.
Provide new-window, close-tab, duplicate-tab, tab-selection, and tab-transfer
commands. Exact gestures follow section 11.

Use standard macOS menus and shortcuts. Cmd+F reveals/focuses TOC search. Native
document focus must preserve Copy and ordinary selection/navigation behavior.
Menu enabled states reflect the active tab, including loading and missing states.

## 6. TOC, page entry, and history

Build an outline tree once per revision and give each tab a filter proxy. Matching
keeps matching nodes and their ancestors. Filtering does not navigate by itself.
Arrow keys select results, Enter activates, and Escape clears the filter. Provide
distinct empty states for no outline and no matches.

Maintain a label-to-page lookup per revision. Display the label and physical
position together. `#38` always means physical page 38; custom labels can be
entered directly. Invalid input leaves the view unchanged and gives concise
feedback. See section 11 for numeric-label precedence and ambiguity.

Route internal links, TOC activation, and page entry through TabController:

```mermaid
sequenceDiagram
    participant Source as Native view or TOC
    participant Tab as TabController
    participant History as NavigationHistory
    participant View as Target PDFView
    Source->>Tab: Destination and activation modifiers
    Tab->>History: Capture departure location
    Tab->>View: Navigate or request a new destination tab
    View-->>Tab: Actual position and zoom
    Tab-->>Source: Refresh controls and outline selection
```

Intercept internal-link intent before native navigation so Cmd-click cannot move
the source tab first. Avoid maintaining conflicting native and application Back/
Forward stacks. Back/Forward restore position within a page, not merely its index.

Implement Fit Width and Fit Page as persistent modes that respond to viewport
resizing. Manual zoom preserves the reading anchor where possible. Native zoom
gestures update the shared zoom state.

## 7. Appearance

Observe effective application light/dark appearance. Compute each tab's effective
inversion from its mode: FollowSystem tracks the appearance; Normal and Inverted
override it. Update existing views when appearance changes and apply the correct
state when creating/restoring a view.

Keep application controls on the system theme. Invert all PDF content, including
images. Removing inversion must restore normal PDFKit display without changing
the document, its zoom, or its reading position.

## 8. Persistence and recovery

Use a versioned JSON session snapshot and document resume index under Qt's
application-data location. Write through QSaveFile, debounce routine updates,
and flush at orderly quit. No database is needed for v1.

Persist window layout, tab order/selection, view state, and sidebar state. Derive
document resume state from the most recently active view, not whichever duplicate
happens to close last. Do not retain PDF bytes in persisted application state.

At startup, restore window/tab structure first and load visible documents first.
Inactive tabs may defer native view/document creation until activated. Process
incoming file-open requests through the same registry to avoid restored duplicates.
Apply position only after the view has valid geometry; clamp off-screen windows
to available displays.

Missing files retain their tabs and saved state, with Locate, Retry, and Close
actions. Locating a replacement updates the registry and all associated views.
Malformed state must not prevent startup; preserve the unreadable file for
recovery rather than silently overwriting it. Reject unsupported future schemas.

Capture the session before quit starts destroying windows. Distinguish deliberate
tab/window closure from quit teardown so teardown cannot overwrite the saved
session with an empty one. A crash restores the last completed checkpoint.

## 9. File loading and reload

Read into stable immutable backing bytes so an external rewrite cannot alter the
document currently displayed. Each load/reload request carries a generation;
ignore results superseded by later requests or closed records.

Watch both the PDF and its parent directory. Debounce events, re-establish file
watches after replacement, and accommodate writes and rename-over replacement.
Check for changes during the read and retry unstable candidates.

```mermaid
stateDiagram-v2
    [*] --> Displaying
    Displaying --> Waiting: File change
    Waiting --> Preparing: Debounce expires
    Preparing --> Retaining: Candidate unavailable or invalid
    Retaining --> Waiting: Retry or new event
    Preparing --> Switching: Candidate ready
    Switching --> Displaying: Restore all views
```

Prepare and validate the candidate before replacing the current revision. Capture
all affected tab states, publish the replacement, rebind views, and restore their
positions/settings. Retain the previous revision until switching succeeds; roll
back a failed switch. Cancel or supersede obsolete preparation work.

Transient failure keeps the old document visible with a non-modal status and a
bounded retry backoff. Missing-file tabs without a loaded revision use their
recovery UI. Notify the user if an unrecoverable failure needs intervention.

## 10. Implementation order and verification

1. **Adapter foundation:** split document/view APIs; add state capture/events;
   prove independent views, native focus/shortcuts, link interception, and tab
   transfers. Test a minimal standalone package early. If native reparenting is
   unreliable, recreate the destination view from state instead.
2. **Application shell:** multiple windows/tabs, centralized opening, duplicate
   views, menus, active-tab bindings, and transfer commands.
3. **Reading/navigation:** outline model/filter, page labels, fit modes, internal
   links, Cmd-click destinations, and Back/Forward history.
4. **Appearance/persistence:** system appearance plus overrides, atomic state
   storage, session restoration, document resume state, and missing-file tabs.
5. **File lifecycle:** coordinated reload, replacement detection, stale-result
   cancellation, retries, and shortened-document recovery.
6. **Release candidate:** automate packaging; run the design's acceptance checks;
   provide the app for user testing before the macOS 1.0 tag.

Use Qt Test / CTest for consequential shared behavior: filter hierarchy, label
resolution, history branching, state round trips/recovery, and reload generation
races. Test GUI/native behavior with focused integration/manual checks rather
than tests that mirror widget construction.

Use small fixture PDFs for labels, nested/empty outlines, internal destinations,
unsupported protection, and forms; use the supplied ARM manual for realistic
navigation and responsiveness. Perform update/replacement tests on temporary
copies. Verify source-file hashes remain unchanged by application operations.

Keep CMake and the existing Nix development-shell pattern. Package Qt libraries
and required plugins inside the app using Qt deployment tooling and verify the
result has no required references to the Nix store, Homebrew, or the build tree.
Launch the relocated bundle outside the development environment. Include required
dependency notices. Signing/notarization and an installer remain deferred.

## 11. Proposed defaults for remaining design details

These recommendations make the implementation concrete but remain reviewable:

| Detail | Proposed v1 behavior |
| --- | --- |
| Existing duplicates | Focus the most recently active matching tab across windows. |
| New tabs | Insert next to the source/active tab and activate the new tab. |
| Tab movement | Drag to reorder within a window; commands move a tab to another or a new window. Freeform drag detachment is optional. |
| TOC matching | Case-insensitive literal substring matching against each entry's title; preserve ancestor context. |
| TOC following | Highlight the current section when unfiltered without forcing tree expansion; leave filtered results under user control. |
| History | Successful link, TOC, and explicit page jumps record departures; ordinary scrolling does not push entries. Back/Forward captures the actual departure position; a new jump clears Forward. History is session-memory only. |
| External web links | Open explicit HTTP(S) links in the default browser; other external actions are unsupported. External-file links remain disabled. |
| File identity | Use canonical paths to merge symlink aliases. Remember filesystem identity to recognize a rename when possible; replacement at the same path remains the same document. Use Locate for unresolved moves; no disk-wide search. |
| Page entry | Prefer an exact label match; otherwise accept an ordinary decimal physical number. `#N` always selects physically. Reject ambiguous labels and invalid/out-of-range input without navigating. |
| Shortened documents | Clamp anchors to the last available page; preserve the within-page position where possible. Remove invalid history entries on reload. |
| Last window | Closing it keeps the macOS app running; reopening creates an empty window if none remain. Quit preserves windows still open at quit time. |
| State evolution | Start at schema version 1; make future migrations explicit and preserve incompatible/corrupt input for recovery. |

Remaining visual placement and shortcut choices should follow standard macOS
conventions and be documented in menus. Native-handle sharing and reparenting are
engineering validation tasks, not prerequisites for more product decisions.
