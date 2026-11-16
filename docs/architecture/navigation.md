# Reading and navigation

Layer: shared architecture. Covers Contents, page entry, links, history, zoom
modes, and reading-position following. Native link and selection mechanics are
in the platform documents.

## Contents

Each document record owns one immutable `OutlineModel` per loaded revision,
indexed without copying PDF data. Each tab owns its own `OutlineTree` filter,
selection, expansion state, search text, and sidebar visibility/width, plus a
`NavigationHistory`. Closing a tab disconnects its native callbacks and cancels
queued UI work.

Filtering matches literal, case-insensitive title substrings and keeps matching
nodes with their ancestors. Unrelated children are excluded, including children
of a matching parent. Filtering expands results and never navigates by itself.
Typing is briefly debounced before the proxy is rebuilt; clearing the field or
restoring a tab applies immediately. Clearing the filter restores the
unfiltered expansion. Distinct messages identify a PDF without an outline and a
filter without matches.

When unfiltered, the section at the reading position is selected, falling back
to the nearest ancestor that has a destination. Two independent behaviours build
on that selection:

- **Follow reading** (per tab, View > Follow Reading in Contents / Cmd+Shift+F)
  reveals and scrolls the selected section into view. It never forces expansion
  of filtered results; filtered selection stays under the user's control.
- **Highlight the current section** (global setting) always selects the section
  at the reading position, even when following is off. Turning it off leaves the
  Contents selection entirely user-controlled.

Expansion and collapse affect large trees; expansion paths are cached so a
checkpoint does not reserialize every entry, and batch restoration fixes the
column width instead of measuring every title after each insertion. Entries that
are deeply nested scroll horizontally, and the context menu offers **Collapse
parent** in addition to the open actions below.

**Filter Contents** (Edit menu; default Cmd+Option+F on macOS, Ctrl+Alt+F on
Linux) shows the sidebar, focuses the filter field, and selects its existing
text. Like every persistent command it can be rebound in Settings. The filter
also remains available by clicking the field, and `focusOutlineSearch()` stays as
a programmatic entry point for existing platform tests.

## Full-text search

Full-text search is implemented by the Linux/Qt PDF and macOS/PDFKit adapters.

- Ctrl+F (Linux) or Cmd+F (macOS) opens a find bar for the active tab or focuses
  it if already open.
  Opening from hidden captures the current reading page as the search origin;
  reopening after Escape starts a fresh search from the new reading page.
- Matching is literal and per page over text returned by the platform PDF
  engine. Page boundaries and newlines in the extracted text break a match.
  Match case is a find-bar toggle.
- Typing is debounced by about 200 ms. Enter starts immediately when a restart
  is pending, otherwise it selects the next known result; Shift+Enter selects
  the previous one. Escape closes the bar, clears highlights, and retains the
  query.
- Results stream from the reading page forward and wrap. The shell sorts them by
  page and page-local match ordinal. It auto-jumps once to the first qualifying
  result, then Find Next (F3 / Cmd+G) and Find Previous (Shift+F3 /
  Cmd+Shift+G) wrap over known results.
- The adapter stores at most 1000 matches. After the cap it scans the remaining
  text without building results so the status can distinguish exactly 1000 from
  `1000+`.
- The first reveal in a find session records a navigation-history departure;
  later result jumps do not. Closing the find bar resets that rule.
- Search state is per tab and transient. Duplicate and transferred tabs start
  with no active search. A successful revision attach cancels and clears search;
  a failed attach preserves the displayed revision and its search.
- Linux uses a background worker with its own Qt PDF document, canceled and
  joined before a replacement search or revision attach. macOS scans
  `PDFPage.string` incrementally on the GUI thread from a timer with a small
  per-tick budget, so work is cancellable between pages and matches. Both
  platforms drop stale generations. Background searches in inactive tabs are
  allowed; the Linux worker contends with rendering through Qt PDF's PDFium
  lock.

## Page entry and labels

Each revision builds a label-to-pages lookup once. Page entry first matches an
exact label and then falls back to an ordinary decimal physical number. `#N`
always means physical page N. Duplicate labels are rejected with a request to use
`#N`; malformed and out-of-range input leaves the view unchanged and reports a
concise message. The toolbar field shows the current label alongside
`(physical / total)`. Native notifications never replace text while the field is
being edited, and invalid-entry feedback stays in the status bar until the next
edit or tab selection.

## Links and history

Internal links, Contents activation, and page entry pass through
`TabController`. Successful jumps record the actual departure, including the
within-page anchor and zoom. Scrolling and zooming alone do not push entries.
Back and Forward capture the actual position being left, and a new jump clears
Forward. History navigation preserves the tab's current page-color mode.
Platform-native Back/Forward is suppressed so there is exactly one history owner.
History is per tab, in memory only, and duplicates start empty.

Cmd-click (Ctrl-click on Linux) is intercepted before the platform view handles
an internal link: the destination tab inherits appearance and zoom unless the
destination supplies explicit zoom, and the source position and history are
untouched. Middle click on a Contents entry does the same. Contents entries and
PDF links offer a context menu with open in this tab, new tab, or new window.

HTTP(S) links open in the default browser on macOS. On Linux external URLs are
ignored. Links to external files and other action types stay disabled.

## Zoom and reading position

Fit Width and Fit Page are persistent adapter modes that respond to viewport
resizing (window, splitter, or pane changes), sidebar visibility, and transfers.
Manual zoom preserves the reading anchor where possible; a native zoom gesture
switches the state to Manual. The toolbar percentage field and Cmd++/Cmd+-/Cmd+0
drive manual zoom. Middle-drag and Cmd+wheel zoom are handled by the platform
view and reported as manual zoom changes.

Position restoration uses the adapter's deferred geometry-ready path: the latest
requested state wins and is applied only once native geometry is valid.

## Page keys

Page keys are matched only while the document view owns keyboard focus. Their
defaults are the same on both platforms, and each can be rebound to another
whitelisted page key in **Settings > Shortcuts**:

| Page command | Default keys |
| --- | --- |
| Scroll up / down | Up / Down; 40 logical pixels |
| Scroll left / right | Left / Right; 40 logical pixels |
| Scroll page up | Page Up; also Shift+Space |
| Scroll page down | Page Down; also Space |
| Scroll to top | Home |
| Scroll to bottom | End |

The whitelist also allows F1–F12 with modifiers, so a custom binding can avoid
a desktop or window-manager grab. Text fields, the page entry, the Contents
filter, and the find bar keep their normal editing keys; page keys are not
captured while those controls have focus. An unbound whitelisted page key is
consumed rather than falling through to a platform default. Linux uses the
scroll area's page step for Page Up/Down and its bounds for Home/End; macOS uses
90% of the viewport height for a page. On Linux, Qt resolves window `QAction`
shortcuts before the scroll area receives the key; other whitelisted keys are
consumed by the adapter. On macOS, unmatched Command/Control chords pass back to
AppKit so menus and system shortcuts keep working.

## Commands

The table lists default shortcuts; all persistent commands except fixed tab
selection and Quit are configurable in Settings. Page keys are listed above.

| Command | Default shortcut / interaction |
| --- | --- |
| Find | Ctrl+F (Linux) / Cmd+F (macOS); opens or focuses the find bar |
| Find Next / Previous | F3 / Shift+F3 or Cmd+G / Cmd+Shift+G; find-bar buttons |
| Filter Contents | Ctrl+Alt+F (Linux) / Cmd+Option+F (macOS) |
| Select Contents results | Up/Down; from search, transfers focus to results |
| Activate Contents selection | Enter; clicking an entry also navigates |
| Clear Contents filter or close Find | Escape in the focused field/bar |
| Show/hide Contents | Cmd+Shift+L or View menu |
| Follow Reading in Contents | Cmd+Shift+F or View menu |
| Go to Page | Cmd+L; enter a label or #N, then Enter |
| Previous / Next physical page | Go menu or toolbar |
| Back / Forward | Cmd+Option+Left / Right, Go menu, or toolbar |
| Fit Width / Fit Page | View menu or toolbar |
| Manual zoom | Percentage field, Cmd++ / Cmd+-, Cmd+0 for 100% |
| Open link or Contents entry | Context menu, Cmd-/Ctrl-click, or middle click for a new tab |

The history shortcuts avoid an AppKit punctuation-key conflict with
Cmd+Shift+[/] tab selection.

## Verification

- `navigation_logic` (offscreen): exact and ambiguous label precedence, invalid
  input, recursive literal filtering, ancestor context, empty outlines,
  current-section selection, and history branching with within-page restoration.
  Qt's model tester checks source and proxy model invariants.
- `search_session` (offscreen): result ordering, duplicate rejection, auto-jump,
  manual-selection suppression, wrapping, truncation status, failure, and empty
  results.
- `search_shell` (Linux, offscreen): lazy find-bar creation, action enablement,
  debounce and status, origin-page navigation, revision reset/failure behavior,
  background state across tab switches, rebound Find and Filter Contents
  shortcuts, document keys ignored by text fields, and dropping search from
  duplicate and transferred tabs.
- `outline_restoration` (offscreen): expansion restoration, batch title
  measurement, and final column sizing for large sibling branches.
- `reading_navigation` (interactive, macOS): real native link and history
  shortcuts, Contents search, Enter/Escape, arrow keys, label and physical page
  entry, invalid-entry retention, fit modes across resizes, native zoom,
  independent duplicate history, history/sidebar transfer, current-section
  following and highlighting, middle click, context menus, large-outline
  expansion, and metadata extraction.
- `linux_adapter`: bookmarks, page entry, internal links, filtering debounce,
  selection behavior, literal search results and context, case handling,
  non-ASCII extraction, per-page matching, the 1000-result cap, highlight
  painting, default/custom/unbound page keys, and reveal through the Qt PDF
  adapter.

Manual reading, cross-reference, and large-manual checks remain manual.
