# macOS adapter

Layer: platform (macOS/PDFKit). Covers the document/view boundary, native state
capture, focus, transfers, and interaction. Scroll surfaces, previews, and
handoffs are in [scrolling.md](scrolling.md); inversion and rendering quality in
[rendering.md](rendering.md).

## Source map

`src/platform/macos/` holds `application_events.mm` only. Everything else is
grouped by concern: `document/` opens bytes into native objects, `rendering/`
turns pages into pixels, and `view/` is the `PdfView` implementation.

### `src/platform/macos/document/` — opening and preparing a revision

| File | Responsibility |
| --- | --- |
| `read_only_pdf_document.{h,mm}` | Document subclass that disables writing and keeps forms read-only; worker-owned raster documents. |
| `device_color_spaces.{h,mm}` | In-memory image color-space rewrite applied before PDFKit sees the bytes. |
| `outline_index.*`, `page_labels.*` | Fast metadata extraction from PDF catalog structures. |

### `src/platform/macos/rendering/` — pixels

| File | Responsibility |
| --- | --- |
| `page_raster*.{h,mm}` | Worker rasterization, bitmap/IOSurface layout, paper color. |
| `preview_host.{h,mm}` | Opaque preview surface above the native view. |
| `resize_preview.{h,mm}` | Window/sidebar resize and interactive zoom previews. |
| `selection_highlight.{h,mm}` | Selection highlights for inverted paper and previews, plus search rectangles. |

### `src/platform/macos/view/` — the adapter view

| File | Responsibility |
| --- | --- |
| `mac_pdf_view.{h,mm}` | `PdfView` implementation and adapter lifecycle. |
| `pdf_view.mm` | Native view installation, state capture/restore, appearance, revision attach. |
| `pdf_view_input.mm` | Mouse, wheel, keyboard, drag-drop, cursor and link handling. |
| `pdf_view_preview.mm` | Preview/sync pipeline, overlay input routing, resize and zoom handoff. |
| `pdf_view_search.mm` | `PdfView` search contract, result storage, reveal, and highlight synchronization. |
| `pdf_search.{h,mm}` | Incremental PDFKit page-string search driver with stable IDs, context, and exact cap handling. |
| `read_only_pdf_view.{h,mm}` | `PDFView` subclass: draw hook, inversion, selection highlight, pan/select tools, accessibility gating, visible-page cache for scale changes. |
| `pdf_pane_host.{h,mm}` | Overlay scroll surface, input router, file-drop container. |
| `scroll_session.{h,cpp}` | Platform-independent scroll state machine, geometry, anchors, sync controller. |
| `pdf_readiness.{h,mm}` | Handoff readiness probes. |
| `pdf_support.h` | AppKit/PDFKit helpers shared by the files above. |

### Top level

| File | Responsibility |
| --- | --- |
| `application_events.mm` | Dock reopen, application font, the native Settings-menu key equivalent, AppKit bridge. |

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

`setZoom` composes a Manual jump as a zoom preview, so the new scale appears
before PDFKit lays the document out, and commits it once the commands stop (see
[rendering](rendering.md)); every other zoom request goes through `restoreState`.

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

## Keyboard and page keys

`MacPdfView::setDocumentKeyBindings()` receives the shell's resolved
`DocumentKeyBinding` table. `documentKeyForEvent()` maps the physical key code:
left/right/up/down (123–126), Page Up (116), Page Down (121), Home (115), End
(119), Space (49), and F1–F12. Fn, caps-lock, and numeric-pad flags are ignored.
Modifiers use Qt semantics: Command becomes `Qt::ControlModifier`, Control
becomes `Qt::MetaModifier`, Option becomes Alt, and Shift stays Shift. A PDFKit
first responder is required, so page keys are handled only while the page owns
the keyboard; a Qt text field, page entry, Contents filter, or find bar keeps its
own editing keys and cursor movement.

A binding matches only when both the key and the complete modifier set match.
Previously Command or Control key-downs were rejected wholesale so AppKit could
handle menu shortcuts; that early rejection is gone. Instead, an unmatched key
that is whitelisted is consumed unless the event carries Command or Control, so
PDFKit's own page defaults cannot fire for an unbound or differently bound page
key, while menu chords and system shortcuts still pass through. An exact binding
is applied to the scroll session before PDFKit sees the event, using 40 points
for arrows and 90% of the viewport for Page Up/Down.

Rebinding a Qt action updates its native menu key equivalent automatically. The
Preferences role is the exception: AppKit pins that item to Command+, even when
the `QAction` changes. `updateNativeSettingsShortcut()` overwrites the
`NSMenuItem` key equivalent and modifier mask in place, finds the item by tag,
Qt's Preferences action, or title, and reapplies it when a window becomes key or
a menu item is added. The title stays AppKit's localized Preferences title. This
keeps the window-independent fallback menu and each reader window's menu in sync
with the configured Settings binding.

## Full-text search

`MacPdfView` implements the shared search contract with PDFKit. `PdfTextSearch`
owns a cancellable scan and iterates `PDFPage.string` from the requested origin
page forward, then wraps. A zero-delay single-shot `QTimer` consumes roughly 6 ms
of work per tick, keeping typing and scrolling responsive without creating a
second PDF document or sharing `PDFSelection` objects across threads.

- Matching is literal, non-overlapping, and per page. Each match is resolved with
  `selectionForRange:` and validated against the extracted page string; index-
  space mismatches are skipped rather than highlighted at the wrong location.
- The driver assigns stable IDs starting at 1, returns 64 code units of context,
  and stores at most `maxResults` selections. After the cap it scans text only
  to distinguish exactly 1000 results from `1000+`.
- A replacement search, `clearSearch`, a successful revision attach, or view
  destruction cancels the driver, stops its timer, and drops its callbacks.
  Cancellation emits no terminal signal.
- `MacPdfView` keeps selections by ID and the current result. The native
  `SearchHighlightOverlay` paints all matches above page layers, with a stronger
  color for the current match. `PreviewHost` mirrors page-relative rectangles
  into preview layers so matches stay visible during scroll and zoom handoffs.
- New-batch geometry is coalesced on a short timer to avoid quadratic work on
  large result sets. Changing the current match recolors existing layers without
  resolving page geometry again.
- `setCurrentSearchResult(id, reveal)` scrolls the first match rectangle near
  the viewport's top-left. Rendering and reveal never record navigation history;
  the shell still records only the first find-session departure.
- The shared `SearchSession`, `FindBar`, menu actions, and revision-reset rules
  are unchanged from Linux.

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
- `text_search` (interactive): native PDFKit results and context, reveal,
  successful-attach clearing, failed-attach preservation, Cmd+F focus routing,
  Cmd+G/Cmd+Shift+G navigation, find-bar status, Escape, and reopening with a
  retained query.
- `macos_text_search` (CTest, GUI-free): the PDFKit driver's literal and
  case-mode results, origin and wrap, cap and truncation, and cancellation.
- `linux_adapter` covers the equivalent document/view contract on Linux,
  including full-text search.

Native tests need a logged-in graphical macOS session; see
[testing](../../guides/testing.md).
