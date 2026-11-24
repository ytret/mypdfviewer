# Product scope and settled decisions

Layer: product. This document records what the application is, what it will not
do, and the decisions that constrain the architecture. Platform limitations are
recorded in the platform documents; see [Known limitations](#known-limitations).

## Purpose

A convenient, read-only PDF viewer for technical documents and large manuals.
The main improvements over macOS Preview are multiple tabbed windows and a
searchable table of contents, with PDF rendering that matches Preview's quality.

The application is for personal use. Public distribution, notarization, and an
installer are deferred until they are wanted.

## Platforms

- **macOS 15 or later**: the reference platform. Rendering uses Apple's PDFKit
  through an Objective-C++ adapter.
- **Ubuntu 24.04 and Arch Linux**: Qt PDF (PDFium) through a Qt adapter,
  sharing the shell, tabs, reading state, navigation, and reload behavior.
  Ubuntu uses its system Qt 6.4.2; Qt versions before 6.6 use Poppler Qt 6
  for internal links.

Both builds share the same C++20 / Qt 6 Widgets shell and state format. Platform
differences are confined to the adapter and to packaging.

## Read-only guarantee

The application must not edit or save PDFs. There is no annotation, markup,
form-editing, or document-editing UI, and no serialization or writing API is
called on a source document. Reading state and preferences live in application
data, never in the PDF. Native text selection and copying are retained.

Password-protected PDFs are unsupported; there is no password prompt. Form
widgets are displayed read-only and cannot be filled in or saved.

## Windows and tabs

- Multiple windows, each containing ordered PDF tabs.
- Opening a PDF that is already open focuses its most recently active tab
  instead of creating another copy, across all windows.
- **Duplicate Tab** starts an independent view from the source position, zoom,
  page-color mode, and Contents state. Duplicates have independent reading
  position, zoom, history, and Contents scroll/filter state.
- Tabs can be reordered within a window and moved to another window or a new
  window. Freeform drag detachment is not provided.

Document identity is a settled decision: canonical paths merge symlink aliases,
filesystem identity recognizes a rename while a document is open, replacement at
the same path is the same document, and unresolved moves use **Locate** rather
than a disk-wide search. See [file lifecycle](../architecture/file-lifecycle.md).

## Opening documents

All opening routes use one application-level path: Finder or desktop
**Open With**, command-line arguments, the Open dialog (multiple selection), a
PDF dropped on the window, and restoring a session. Failures stay visible and
recoverable as error or missing-file tabs without disturbing other tabs.

Opening a large document must stay bounded; measured behavior and its limits
are in [macOS opening](../architecture/macos/opening.md).

## Reading and navigation

One page layout: continuous vertical scrolling. Single-page and two-page layouts
are out of scope.

- Fit Width, Fit Page, and explicit manual zoom. Fit modes stay active across
  viewport resizing, sidebar changes, and tab transfers.
- Direct page navigation accepting both PDF page labels and physical page
  numbers. `#38` always means physical page 38; ordinary decimal input falls
  back to a physical page; ambiguous duplicate labels are rejected with a hint
  to use `#N`.
- Reading position is preserved as a page plus a within-page anchor, including
  across fit-mode changes, window and sidebar resizing, transfers, and document
  reloads.

### Pointer tools and gestures

- **Browse** is the default tool; left-drag pans the page and the cursor is a
  fist outside drags. **Select Text** switches left-drag to text selection within
  the native document. Choosing a tool does not change the reading position.
- Middle-button drag zooms. Cmd+wheel (Ctrl+wheel on Linux) zooms.
- Trackpad and wheel scrolling keep native platform feel, including momentum.
- Internal links and Contents entries accept context menus with open in this
  tab, new tab, or new window; Cmd-click and middle click open a new tab.

## Contents

The sidebar shows the PDF's outline with a search field. Page thumbnails and
personal bookmarks are out of scope.

- **Live filtering** as the user types: matching entries plus their ancestors are
  shown with hierarchy preserved; filtering expands results and never navigates
  by itself.
- Arrow keys select results, Enter activates, Escape clears the filter.
- Distinct empty states for "no outline" and "no matches".
- Unfiltered, the current section is highlighted and optionally revealed and
  scrolled into view. Following the reading position is per tab; highlighting the
  current section is a global setting.
- Deeply nested entries scroll horizontally.
- **Filter Contents** (Ctrl+Alt+F on Linux, Cmd+Option+F on macOS) shows the
  sidebar and focuses/selects the filter field. Ctrl+F (Linux) and Cmd+F
  (macOS) remain full-text search.

## Full-text search

Full-text search is implemented for Linux/Qt PDF and macOS/PDFKit.

- Ctrl+F (Linux) or Cmd+F (macOS) opens or focuses a find bar for the active
  tab. Escape closes it, clears highlights, and retains the query.
- Matching is literal and per page over text extracted by the platform PDF
  engine. A phrase that crosses a page boundary or a newline in the extracted
  text is not matched. Match case is a find-bar toggle.
- The search starts from the reading page and wraps, so results near the reader
  are found first. Results auto-jump once to the first qualifying match; Find
  Next (F3 / Cmd+G) and Find Previous (Shift+F3 / Cmd+Shift+G) wrap over known
  results.
- Matches are highlighted in the page, with the current match distinct. Search
  jumps record the first departure in navigation history for the find session.
- At most 1000 results are stored. The status distinguishes an exact 1000 from
  `1000+` by continuing a text-only scan after the cap.
- Search state is per tab and transient. Duplicate and transferred tabs start
  with no active search. Successful revision changes clear search; a failed
  attachment preserves the displayed revision and search.
- The Linux worker uses its own Qt PDF document and is canceled and joined
  before a replacement search or revision attachment. Background searches in
  inactive tabs are allowed.

## Links and navigation history

- Internal PDF links and Contents activation navigate in the current tab, or in a
  new tab with a modifier. Cmd-click must not move the source view first.
- Back and Forward restore the actual departure position within a page. A new
  jump clears Forward.
- Ordinary scrolling and zooming do not create history entries. History is
  session memory and is not persisted.
- External HTTP(S) links open in the default browser. Links to external files are
  disabled on macOS; on Linux external URLs are ignored.

## Appearance

Application controls follow the macOS light/dark appearance (and the desktop
theme on Linux). Each PDF tab has one of three page-color modes:

| Mode | Behavior |
| --- | --- |
| Follow System | Default. Normal page colors in light appearance, inverted in dark appearance. Reacts to appearance changes. |
| Normal | Original page colors regardless of appearance. |
| Inverted | Inverted page colors regardless of appearance. |

Inversion includes images and diagrams. No image preservation or selective
recoloring is required. Overrides are per tab, survive restoration, and are
inherited by duplicates. Inversion is a display effect and never modifies the
document.

## Persistence and restoration

- The previous session is restored automatically: windows and layout, ordered
  tabs and active selections, reading positions, zoom, sidebar state, and
  per-tab page colors.
- Moved or missing PDFs become recoverable missing-file tabs with Retry, Locate,
  and Close rather than being silently dropped.
- A document's most recently active view supplies its reading state after its
  last tab closes, so reopening the PDF later restores it.
- Startup preferences (reopen session, restore reading state), defaults for new
  documents (zoom, page colors, Contents visibility, following), and keyboard
  shortcuts live in a Settings window and apply as documented in
  [persistence](../architecture/persistence.md).
- All saved state belongs in local application settings. Invalid or unsupported
  state must not prevent startup and must not be overwritten.

## Changes to files on disk

Automatically reload an open PDF when it changes:

- Preserve each tab's reading position, zoom, appearance, and Contents state
  where possible.
- Handle every open view of the changed document, sharing immutable bytes.
- Accommodate common replacement workflows, not only writes to an existing
  file: atomic rename-over, in-place writes, removal and recreation, and a
  temporarily unreadable replacement.
- Never let a partial, invalid, or superseded read change what is displayed.
- On failure keep the previous document visible with a non-modal message,
  bounded retries, and explicit Retry/Locate actions.

## Keyboard and commands

Standard platform conventions are the defaults and remain discoverable through
application menus. Every persistent menu and toolbar command except fixed
tab selection and Quit, including page scrolling, can be rebound from
**Settings > Shortcuts**; edits apply immediately and persist. Conflicts, reserved navigation/editing keys, and unsupported
sequences are rejected with an explanation, and a command can be left unbound.
Ctrl+F (Linux) or Cmd+F (macOS) opens full-text search; F3 / Shift+F3 or
Cmd+G / Cmd+Shift+G move between results. Vim-style modal bindings,
multi-chord sequences, per-document bindings, profiles, and import/export are
out of scope. Current defaults are listed in
[shell](../architecture/shell.md) and [navigation](../architecture/navigation.md).

## Delivery

- The Nix development shell is the documented reproducible environment; native
  Homebrew (macOS) and distribution Qt (Linux) builds are also supported, in
  separate build directories.
- Deliver a self-contained macOS `.app` that runs without Nix or a separately
  installed Qt runtime, with dependency notices included.
- Signing is ad-hoc; notarization and an installer are deferred.
- Reproducible from documented inputs and commands; byte-for-byte determinism
  across toolchains and signing runs is not claimed.

## Architecture constraints

These are settled and drive the documents under `architecture/`:

- C++20 and Qt Widgets for the shell and application logic.
- On macOS, embed a real PDFKit view. PDFKit owns rendering, selection, and
  native document interaction; Qt must not replace page rendering with another
  PDF engine or an intermediate raster view. Short-lived rasters for scrolling
  and zoom are allowed because the native view remains authoritative when
  settled.
- Keep platform PDF APIs behind the adapter interface in `src/pdf_view.h`.
  Windows, tabs, Contents, navigation, session, and preferences live in shared
  code.
- Keep all AppKit/PDFKit view and rendering work on the main thread; PDF byte
  reads and page rasterization may run off-thread.

## Out of scope

- Editing, saving, annotating, filling forms, or writing to source PDFs.
- Page thumbnails and personal bookmarks.
- Password-protected documents.
- Single-page or two-page layouts.
- External-file links; Linux external URLs.
- Vim-style bindings, export, printing, or scripting interfaces.
- Public distribution promises: signing, notarization, installers, automatic
  updates, and Ubuntu 24.04 support.

## Known limitations

Platform limits and open gaps are kept with the design they belong to:

- macOS scroll and rendering gaps: [scrolling](../architecture/macos/scrolling.md),
  [rendering](../architecture/macos/rendering.md),
  [opening](../architecture/macos/opening.md).
- Linux rendering, selection, full-text search, and platform limits:
  [Linux adapter](../architecture/linux/adapter.md).
- macOS text extraction and selection geometry follow PDFKit's page-string
  behavior; matches remain per page and use the platform engine's text.
- Physical input, momentum, and visual comparisons with Preview remain manual
  checks.
