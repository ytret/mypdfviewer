# Architecture overview

Layer: shared architecture. Applies to both platforms. macOS-specific structure
is under [macos/](macos/adapter.md), Linux under [linux/](linux/adapter.md).

## Layering

```mermaid
flowchart TB
    subgraph Shell["Qt shell (shared)"]
        App[ApplicationController]
        Window[MainWindow]
        Tab[TabController]
        Settings[SettingsWindow]
        Commands[CommandCatalog and KeyBindings]
    end
    subgraph Services["Services (shared)"]
        Registry[DocumentRegistry]
        Outline[OutlineModel and OutlineTree]
        History[NavigationHistory]
        State[StateStore]
        AppSettings[SettingsStore]
    end
    subgraph Boundary["Adapter boundary"]
        Interface["PdfView interface<br/>PdfDocument / PdfRevision"]
    end
    subgraph Platform["Platform adapters"]
        Mac["macos/MacPdfView<br/>PDFKit"]
        Linux["linux/LinuxPdfView<br/>Qt PDF"]
    end

    App --> Window
    App --> Commands
    App --> Registry
    App --> State
    App --> AppSettings
    Window --> Tab
    Tab --> Outline
    Tab --> History
    Tab --> Interface
    Registry --> Interface
    Interface --> Mac
    Interface --> Linux
```

Import direction is downward only. Platform adapters never include shell or
service headers beyond the shared value types they implement; the shell never
includes platform headers. `src/pdf_view.h` is the only abstract interface, and
`createPdfView()` is the only factory the shell uses.

## Components

| Component | Source | Responsibility |
| --- | --- | --- |
| ApplicationController | `src/app/` | Own windows, route every open, duplicate and transfer tabs, remember resume owners, checkpoint and restore sessions, own the fallback menu, the Settings window, and application lifecycle events. |
| MainWindow | `src/main_window.cpp` | Present tabs, menus, toolbar, and Contents for one window; bind controls only to the active tab. |
| TabController | `src/ui/tab_controller.cpp`, `tab_find.cpp`, `tab_outline.cpp`, `tab_reading.cpp` | Own one reading state, its adapter view, history, appearance override, Contents filter and expansion, status messages, and reload banner; forward the resolved page keys to the adapter. |
| CommandCatalog | `src/app/command_catalog.*` | One ordered list of command IDs, titles, categories, scopes, defaults, aliases, and configurability for menus, Settings, and conflict detection. |
| KeyBindings | `src/state/key_bindings.*` | Resolve defaults plus stored overrides, validate edits, detect conflicts, expose effective sequences, and derive the adapter page-key table. |
| DocumentKeys | `src/input/document_keys.*` | Shared page-command enum, default page bindings, whitelist, and sequence-to-page-binding conversion. |
| DocumentRegistry | `src/documents/` | Identify files, own document records and immutable revisions, coordinate loads and reload transactions, watch files, retry failures. |
| PdfDocument / PdfRevision | `src/documents/pdf_document.h` | Immutable PDF bytes plus revision-local page labels and outline; `PdfRevision` is a shared `const` pointer. |
| OutlineModel | `src/navigation/outline_model.*` | One outline tree per revision, indexed for display and lookup. |
| OutlineTree | `src/ui/outline_tree.*` | Per-tab filtered, selectable, expandable presentation of the shared outline. |
| SearchSession | `src/navigation/search_session.*` | Per-tab result accumulation, current result, auto-jump, wrapping, status text, and truncation state. GUI-free. |
| FindBar | `src/ui/find_bar.*` | Lazy per-tab query, match-case, Previous/Next, status, and close controls. |
| NavigationHistory | `src/navigation/navigation_history.h` | Per-tab Back/Forward entries that capture within-page anchors and zoom. |
| StateStore | `src/state/state_store.*` | Atomic session and resume checkpoint (`state-v1.json`). |
| SettingsStore | `src/state/settings_store.*` | Application preferences (`settings-v1.json`), including override-only key bindings. |
| PdfView | `src/pdf_view.h` | Platform adapter: attach revisions, capture/restore state, navigate, zoom, appearance, pointer tool, focus, copy, and accept the resolved page-key table. |

See [shell](shell.md), [navigation](navigation.md), [persistence](persistence.md),
and [file lifecycle](file-lifecycle.md) for behavior, and the platform documents
for implementation.

## Data model

Plain Qt value types cross the adapter boundary; no native or widget pointer is
serialized.

- `PdfRevision`: shared immutable document. `RevisionId` is a monotonic
  generation per document record.
- `PageIndex`: zero-based internally; the UI shows one-based physical numbers.
- `Anchor`: page index plus a normalized top-left viewport position relative to
  the displayed (rotated) crop box, x right and y down. Values may fall outside
  `[0, 1]` when page margins are visible.
- `Destination`: an anchor, optionally with an explicit zoom intent from the PDF.
- `ZoomState`: `FitWidth`, `FitPage`, or `Manual` with an explicit factor.
- `AppearanceMode`: `FollowSystem`, `Normal`, or `Inverted`. The effective
  inversion boolean is derived, never persisted as the only state.
- `ViewState`: anchor, zoom, and appearance mode. This is what adapters capture
  and restore and what persistence stores per tab.
- `OutlineNode`: revision-local ID, title, optional destination, children.
  IDs are not stable across revisions; restoration matches outline paths and
  titles instead.
- `DocumentId`: registry record identity, stable across reloads and renames of
  the same file.
- `SearchRequest` / `SearchResult`: a literal request, plus public result data
  with a stable per-search ID, page, page-local match ordinal, matched text, and
  64-code-unit context. Native highlight geometry stays in the adapter.
- `SearchSession::State`: Idle, Searching, Finished, or Failed. Results are
  sorted by page and page-local ordinal; current-result and auto-jump rules live
  in the session, not in either platform adapter.
- `DocumentKeyBinding`: a page command plus one whitelisted `Qt::Key` and its
  exact keyboard modifiers. Adapters match these directly; sequences never
  cross into native input handling.

All geometry is expressed in points until a platform raster or layer needs
device pixels. Page labels are resolved by `PdfDocument::resolvePage`, so both
adapters share the same label and `#N` rules.

## Adapter boundary

`PdfView` covers two kinds of work:

- **Document work**, performed through `preparePdfDocument` /
  `preparePdfDocumentBytes`: read stable bytes, validate the document, and
  extract page labels and the outline once per revision.
- **View work**: attach a revision, capture and restore `ViewState`, navigate to
  a `Destination`, set zoom and appearance, set the pointer tool, focus the
  native document, hand focus back to a Qt control, copy the native selection,
  accept the resolved `DocumentKeyBinding` table for page-focus keys, report
  readiness, and emit coalesced state changes, navigation requests, and dropped
  files.
- **Search work**: declare `supportsTextSearch()`, start or cancel a literal
  search, set the current result and optionally reveal it, clear highlights, and
  emit result batches plus one terminal Finished or Failed signal. An adapter
  without search may keep the default unsupported implementation so the shell
  never exposes a find bar.

A failed `attachRevision` preserves the current revision, view, and native
search. A successful attachment of a different revision clears native search.
Restore requests are deferred until native geometry is valid and the latest
request wins. Adapters report unsupported documents (for example password
protection) as errors rather than partial state.

## Threading and ownership

- All AppKit/PDFKit/Qt view work runs on the GUI thread.
- PDF bytes may be read and page rasters rendered on worker threads. Workers
  hold weak or `const` references and return results through
  generation-checked or receiver-bound callbacks.
- The Linux search worker owns a separate Qt PDF document built from the
  immutable revision bytes. Cancellation is cooperative, but individual Qt PDF
  calls are not interruptible; replacing a search or attaching a revision waits
  for the current call to return before joining the worker.
- macOS search stays on the GUI thread because PDFKit page text and selections
  are main-thread objects. A timer with a small per-tick budget interleaves
  scanning with input and painting, and cancellation is checked between pages
  and matches.
- The registry holds weak document records: closing the last tab releases the
  record and the bytes it owns.
- Native callbacks are disconnected before a view is destroyed, and Qt foreign
  windows are destroyed before their native container. No delayed callback may
  observe a closed tab or a superseded revision.

## Error handling

- Invalid input (page entry, unreadable document, invalid saved state) leaves
  the current view intact and reports a concise message; it never writes back
  over the source.
- Failed reload transactions roll back all views and retain the previous
  revision.
- Invalid session or settings files start a usable application with a visible
  warning and write nothing that run, preserving the original file for
  recovery.
