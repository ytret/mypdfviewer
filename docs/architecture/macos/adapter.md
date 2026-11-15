# macOS adapter

Layer: platform (macOS/PDFKit). Covers the document/view boundary, native state
capture, focus, transfers, and interaction. Scroll surfaces, previews, and
handoffs are in [scrolling.md](scrolling.md); inversion and rendering quality in
[rendering.md](rendering.md).

## Source map

| File | Responsibility |
| --- | --- |
| `src/platform/macos/mac_pdf_view.{h,mm}` | `PdfView` implementation and adapter lifecycle. |
| `src/platform/macos/pdf_view.mm` | Native view installation, state capture/restore, appearance, revision attach. |
| `src/platform/macos/pdf_view_input.mm` | Mouse, wheel, keyboard, drag-drop, cursor and link handling. |
| `src/platform/macos/pdf_view_preview.mm` | Preview/sync pipeline, overlay input routing, resize and zoom handoff. |
| `src/platform/macos/read_only_pdf_view.{h,mm}` | `PDFView` subclass: draw hook, inversion, selection highlight, pan/select tools, accessibility gating. |
| `src/platform/macos/read_only_pdf_document.{h,mm}` | Document subclass that disables writing and keeps forms read-only. |
| `src/platform/macos/pdf_pane_host.{h,mm}` | Overlay scroll surface, input router, file-drop container. |
| `src/platform/macos/preview_host.{h,mm}` | Opaque preview surface above the native view. |
| `src/platform/macos/page_raster*.{h,mm}` | Worker rasterization, bitmap/IOSurface layout, paper color. |
| `src/platform/macos/scroll_session.{h,cpp}` | Platform-independent scroll state machine, geometry, anchors, sync controller. |
| `src/platform/macos/resize_preview.{h,mm}` | Window/sidebar resize and interactive zoom previews. |
| `src/platform/macos/selection_highlight.{h,mm}` | Selection highlight for inverted paper and previews. |
| `src/platform/macos/pdf_readiness.{h,mm}` | Handoff readiness probes. |
| `src/platform/macos/outline_index.*`, `page_labels.*` | Fast metadata extraction from PDF catalog structures. |
| `src/platform/macos/application_events.mm` | Dock reopen, application font, AppKit bridge. |

## Document and view boundary

`preparePdfDocument(path, revision, error)` reads a stable byte snapshot and
extracts revision-local page labels and outlines on the GUI thread. Descriptor and
path identity, size, and nanosecond modification/change times guard the read. This
is preparation only: an invalid candidate never changes a displayed view.

`PdfRevision` shares `const` bytes and metadata. Each view creates an independent
PDFDocument from those bytes rather than sharing PDFKit's mutable document object,
because selection, annotations, and caches are not safe to share between native
views. ARC owns native objects and no PDFKit type escapes the adapter. No
production code calls PDF serialization or writing APIs.

`ReadOnlyPDFDocument` protects forms, including page zero — which PDFKit can cache
before the document delegate is installed — and lazily created pages. Editing
actions are suppressed. `PDFAnnotation.type` values lack the slash used in
subtype constants.

`attachRevision` stages a candidate view; a failure leaves the current revision
and view untouched. The registry uses the same staging during reload.

## View state

`captureState` returns a zero-based page and the top-left viewport position
relative to the displayed, rotated crop rectangle, with x right and y down.
Fractions can fall outside `[0, 1]` when the viewport includes page margins.
Restoration clamps page indices and native scroll bounds, and explicit destination
zoom is retained.

Fit Width and Fit Page are persistent modes that recompute on viewport changes; a
native scale gesture enters Manual. Appearance mode and effective inversion have
separate setters so Follow System can be derived by the shared shell. System
appearance observation updates existing views and applies the right state when a
view is created or restored.

`restoreState` keeps the latest requested state until the view is visible and has
native geometry, then emits `readyForRestore`. Native page, scale, and clip
notifications produce coalesced `stateChanged` events through context-bound
queued callbacks; there is no repeating toolbar timer. Page and zoom fields are
protected while focused, and native mouse interaction hands Qt focus back to the
container.

## Focus, menus, and copy

The Edit menu routes standard Copy to the native selection. `focusDocument`
gives the native page keyboard focus; `focusControl` returns first-responder
ownership to a Qt control (Contents search, page entry, settings).

Qt installs a window's native menu bar only while it considers the window
focused, which requires Qt's own view to be first responder. Because the page
holds the keyboard, `MacPdfView` lends the responder to the Qt view for one turn
whenever the page takes focus or its window becomes key, then takes it back. The
`NSWindowDidBecomeKeyNotification` observer covers a window that already had the
page focused before AppKit made it key. Without this handshake the fallback menu
bar stays installed and Close Tab/Close Window lose their items and shortcuts.
`ApplicationEvents` also wraps Qt's application-delegate reopen callback to create
a window from the Dock and configures the application font from the native system
size.

## Full-text search

macOS does not implement text search yet. `MacPdfView` inherits
`PdfView::supportsTextSearch() == false` and the default no-op search methods, so
the shell installs no full-text Find actions and never creates a find bar. Cmd+F
remains bound to the Edit-menu **Find in Contents…** action until a native
PDFKit implementation lands. A future implementation can use native
`PDFSelection` results with the same `SearchRequest` / `SearchResult` contract,
including stable IDs, context, current-result reveal, and cap handling, without
changing `SearchSession`, `FindBar`, or the shared menu gating.

## Interaction

- Link mouse gestures are consumed before PDFKit navigation. Ordinary and Command
  clicks emit a C++ destination plus Qt modifiers (Command arrives as
  `ControlModifier`), including `PDFActionGoTo`. External-file actions are
  suppressed; HTTP(S) links open in the default browser through `NSWorkspace`.
- Browse drag pans the page through the same logical scroll path as wheel input;
  the cursor is a fist outside drags. Select Text starts and tracks a native
  selection, including from previews. See [scrolling.md](scrolling.md).
- Files dropped on the native pane are reported to the shell, which opens them in
  a new tab.
- Accessibility hit testing and children are hidden while the preview covers a
  stale native viewport, so assistive technology never inspects content that is
  not on screen.

## Transfer strategy

Transfers recreate the destination native view from the shared revision and
captured `ViewState`, then destroy the source. A native `NSView` is never
reparented across Qt foreign-window containers. Before releasing a native view,
callbacks and notification observers are disconnected, then Qt's foreign-window
container is destroyed. Qt cancels queued callbacks when the adapter object dies.
This is the conservative option the design allows; live native reparenting is not
a dependency.

## Verification

- `adapter_foundation` (interactive): keyboard and copy routing, independent
  views, deferred and rotated-crop restoration, fit modes and resize anchors,
  form protection, rendering/inversion pixels, page-image budget, source hashes,
  and capability probes.
- `application_shell` (interactive): transfers, reused records, native shortcuts,
  and application menu behavior.
- `linux_adapter` covers the equivalent document/view contract on Linux,
  including full-text search. macOS has no search suite because the capability is
  intentionally unsupported.

Native tests need a logged-in graphical macOS session; see
[testing](../../guides/testing.md).
