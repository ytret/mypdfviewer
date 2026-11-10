# My PDF Viewer — version 1.0 design

Status: agreed product scope, recorded before implementation. Remaining details
are listed separately at the end.

## Purpose and release target

Build a convenient, read-only PDF viewer for technical documents and large
manuals. The main improvements over Preview are multiple tabbed windows and a
searchable table of contents.

Finish **macOS version 1.0 first**, supporting macOS 15. The user has compared the
prototype with Preview and confirmed that its font rendering matches Preview.
Preserve that rendering approach in the application.

The eventual application must also support Ubuntu 24.04 with a shared codebase,
at least for the application backend. Linux implementation and validation are
deferred. The user's first Linux testing opportunity will be on Arch Linux after
the macOS 1.0 tag; Arch testing alone will not establish Ubuntu 24.04 support.

The first release is for personal use, not public distribution.

## Architecture

- Keep C++20 and Qt Widgets for the shared application shell and application
  logic, as established by the prototype.
- On macOS, embed an actual Apple PDFKit view through an Objective-C++ adapter.
  PDFKit owns PDF rendering and native document interaction. Qt must not replace
  its page rendering with a different PDF engine or an intermediate raster view.
- Keep platform-specific PDF APIs behind an adapter boundary. Window and tab
  management, TOC presentation and filtering, session management, and preferences
  belong in shared code where practical.
- Add a separate Linux renderer adapter later. The Linux rendering engine has
  not been selected.
- The prototype may be retained, refactored, or replaced. Its structure is not a
  constraint; preserving the approved rendering behavior is.

## Read-only behavior

The application must not edit or save changes to PDFs. There is no annotation,
markup, form-editing, or document-editing UI. Reading state and preferences are
stored in application data, never in the PDF.

Retain native text selection and copying, as in the prototype.

Password-protected PDFs are outside version 1.0 scope. No password prompt or
password storage is required.

## Windows and tabs

- Support multiple windows, each containing PDF tabs.
- Opening a PDF that is already open focuses its existing tab instead of opening
  another copy by default.
- Provide an explicit **Duplicate Tab** command for viewing different sections of
  the same PDF. A duplicate starts from the source view and then has independent
  reading position and zoom. It inherits the source tab's inversion mode.
- Allow the user to arrange separate views in different windows for side-by-side
  reading and multiple displays.

The precise tab movement gestures, placement of newly opened tabs, and selection
rule when several duplicates exist remain implementation details to settle.

## Reading and page navigation

Version 1.0 has one page layout: **continuous vertical scrolling**.

Provide:

- Fit width.
- Fit page.
- Explicit zoom control.
- Direct page navigation.

Support both PDF page labels and physical page numbers:

- Display a page's label alongside its physical position in the document.
- Accept labels such as `iv` or `D1-123` directly.
- Accept `#38` as an unambiguous request for the 38th physical page.
- Use ordinary page numbers when a PDF has no custom labels.

Single-page and two-page layouts are outside version 1.0 scope.

## Table of contents

The sidebar contains the PDF's TOC, with a search field. Page thumbnails and
personal bookmarks are outside version 1.0 scope.

TOC search uses **live filtering**:

- Filter the outline as the user types.
- Show matching entries and their ancestors, preserving hierarchy and context.
- Arrow keys select results.
- Enter navigates to the selected result.
- Escape clears the filter.

There is **no full-document text search** in version 1.0. TOC search operates on
outline entries, not on page contents.

## Links and navigation history

- Internal PDF links navigate within the current tab.
- Provide Back and Forward navigation history so readers can return after
  following cross-references.
- Cmd-click on an internal link opens its destination in a new tab.
- Links to external files are outside version 1.0 scope. This does not restrict
  explicitly opening another PDF through the application's normal Open command.

External web-link behavior and the exact history rules for TOC selections,
explicit page jumps, and scrolling have not yet been settled.

## Appearance and inversion

Application controls follow the macOS light/dark appearance.

Each PDF tab has three page-color modes:

| Mode | Behavior |
| --- | --- |
| Follow System | Default. Normal colors in light appearance; inverted colors in dark appearance. Reacts to system appearance changes. |
| Normal | Explicitly use the original page colors regardless of system appearance. |
| Inverted | Explicitly invert page colors regardless of system appearance. |

Inversion includes images and diagrams; the user accepts this. No image
preservation or selective recoloring is required.

Manual overrides are per tab and survive session restoration. A duplicated tab
inherits its source tab's mode. A document with no saved reading state starts in
Follow System mode.

Preserve the prototype's native PDFKit rendering and display-time inversion
approach. Appearance changes must not modify the PDF.

## Persistence and restoration

Automatically restore the previous session when the application reopens,
including:

- Windows and their layout.
- Tabs, their ordering, and active selections.
- Reading positions and zoom.
- Sidebar state.
- Per-tab inversion mode.

Represent moved or missing PDFs as recoverable missing-file tabs rather than
silently dropping them from the session.

Also remember a document's reading position and view settings after its last tab
is explicitly closed. Opening that PDF later restores its saved state. If it had
several views, use the most recently active view's state for a subsequent reopen.

All saved state belongs in local application settings. The exact schema, file
identity strategy, and missing-file recovery interaction remain implementation
details.

## Changes to files on disk

Automatically reload an open PDF when it changes on disk.

- Preserve each tab's reading position and view settings where possible.
- Handle all open views of the changed document.
- If a replacement is temporarily unreadable, keep the current document visible
  until a valid version becomes available.

The reload implementation must accommodate common replacement workflows, not
just writes to an existing file. Exact retry behavior and fallback positioning
when pages disappear remain implementation details.

## Keyboard interaction

Use standard macOS keyboard conventions. Vim-style bindings are outside version
1.0 scope.

Provide keyboard access to tabs, TOC search, page navigation, zoom, and
Back/Forward history. **Cmd+F focuses TOC search**, since full-text search is not
part of this release.

Other bindings and menu placement should follow macOS conventions and remain
discoverable through application menus.

## Build and delivery

- Keep the Nix development workflow in `flake.nix`, following the existing
  `~/dev/ytret/kernel` and `~/dev/ytret/fcvm` patterns.
- Deliver a self-contained macOS `.app` that runs without Nix or a separately
  installed Qt runtime.
- Document reproducible build and packaging commands.
- Full Xcode is not a requirement; the prototype has already built using Apple's
  Command Line Tools and using the Nix-provided toolchain and SDK.
- Signing, notarization, and an installer are deferred until public distribution
  is wanted.

## Acceptance criteria

Before calling the macOS application version 1.0:

1. Build and launch the packaged application on macOS 15 without depending on a
   development shell or separately installed Qt.
2. Preserve the native rendering already accepted in the prototype. The user
   performs the final visual comparison with Preview.
3. Verify multiple tabbed windows, existing-tab activation, duplicate views, and
   independent reading positions.
4. Verify TOC filtering, ancestor context, keyboard selection, and navigation on
   a large structured PDF.
5. Verify internal links, Cmd-click destinations, and Back/Forward navigation.
6. Verify physical page jumps, custom page labels, continuous scrolling, and all
   three zoom controls.
7. Verify Follow System mode responds to theme changes and that per-tab manual
   overrides take precedence and persist.
8. Verify session restoration, reopening closed documents, and recoverable
   missing-file tabs.
9. Verify automatic reload for both in-place updates and file replacement,
   including temporary unreadability.
10. Confirm reading, navigation, inversion, reload, and persistence do not write
    changes to the source PDF.

The supplied 447-page ARM manual is a representative large document:

```text
~/Documents/omp/ARM/Architecture/Arm A-profile - Architecture Reference Manual - M.a.a - DDI0487/09 - D1-D6 - AArch64 System Model, Debug and Trace - DDI0487 M.a.a.pdf
```

## Details still to resolve

These were not decided in the interview and should not be treated as agreed
requirements:

- Exact tab movement and detachment interactions, and which existing view is
  selected when a PDF has several duplicates.
- TOC text-matching rules and whether the outline follows the current page while
  scrolling.
- External web-link behavior.
- Which navigation actions create history entries and whether history persists
  across launches.
- File identity across symlinks, renames, and moves; the missing-file recovery UI.
- Fallback behavior for invalid or ambiguous page labels and shortened documents.
- Remaining shortcuts, menu layout, and detailed toolbar/sidebar presentation.
- State storage format and compatibility policy.

Resolve these through standard macOS behavior or further focused discussion as
appropriate. Implementation has not begun as part of writing this document.
