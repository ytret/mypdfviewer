# Full-text search

Status: implemented on Linux; automated suites pass. Manual Wayland/X11, mixed
DPI, and large-manual checks remain. macOS is accounted for in the interface but
has no native implementation; Cmd+F remains the Contents fallback.

## Scope

Implement full-text search for the Linux/Qt PDF adapter. Keep the shared
contract and shell ready for macOS, but do not implement or test macOS
full-text search.

Search matches literal substrings **per page** over text extracted from the
document. A phrase that crosses a page boundary or a line break is not matched.
Matching is case-sensitive or case-insensitive according to the find-bar
toggle.

On macOS:

- `MacPdfView` inherits the default unsupported search behavior.
- Full-text Find, Find Next, and Find Previous are not installed because
  `supportsTextSearch()` is false.
- The find bar is created lazily and is never exposed.
- The Contents filter keeps `Cmd+F` as a temporary fallback so the existing
  shortcut does not regress until native search is implemented.
- The existing macOS build and current macOS tests remain unchanged.
- The documentation records the temporary platform gap.

## Settled decisions

| Decision | Result |
| --- | --- |
| Search scope | Whole document, per-page literal substring over extracted text |
| Match case | Supported via a find-bar toggle |
| Results UI | Find bar only; no results panel in this version |
| Contents filter | Click-only on Linux; macOS keeps `Cmd+F` Contents fallback |
| Find shortcut | `Ctrl+F` on Linux; `Cmd+F` remains the macOS Contents fallback |
| Find bar default | Hidden; constructed lazily on first use |
| Close | `Esc` closes it and clears highlights |
| Navigation | First qualifying result at/after origin; no backward correction |
| History | Only the first reveal in a find session is recorded |
| Duplicate/transfer | Active search is dropped |
| Result cap | 1000 stored; detect and report `1000+` without storing extras |
| Persistence | None; search state is per tab and transient |
| macOS | Accounted for in the interface; not implemented |

## UX behavior

### Opening and closing

Every tab starts with the find bar hidden and no search state.

`Ctrl+F` on Linux:

- If the bar is hidden: show it, capture the current reading page as the
  **search origin**, and focus and select the query field.
- If the bar is visible: focus and select the query field without changing the
  origin.

The macOS `Cmd+F` equivalent is reserved for the future native implementation;
until then it remains the Contents fallback described below.

If the bar is reopened with a retained query, start a new search from the
current reading page.

`Esc` closes the bar:

- cancel any running search,
- clear results, the current match, the status, and all highlights,
- retain the query text for the next open,
- return focus to the document.

`Esc` must not steal the existing Contents-filter Escape behavior when focus is
in the Contents sidebar.

On macOS, the find bar is never shown and full-text Find actions are not
installed. `Cmd+F` continues to reveal and focus the Contents filter until
native search exists.

### Find bar contents

- Query field with a clear button.
- Match-case checkbox.
- Previous and Next buttons.
- Status label.
- Close button. It follows `Esc`'s clear/retain/return-focus behavior.

Give each control a stable object name and accessible name; existing tests
locate other reader controls with `findChild<QLineEdit *>()` and
`findChild<QCheckBox *>()`.

Behavior:

- An empty query means no active search: cancel the worker, clear results,
  highlights, and status, and disable Previous/Next. Enter does nothing.
- Typing a non-empty query starts a debounced search (about 200 ms).
- Enter starts a search immediately if the query or match case changed, or if
  the debounce is pending. Otherwise Enter selects the next known match.
- Shift+Enter does the same for the previous match.
- Changing the query or match case immediately cancels the old search and
  clears its results, highlights, and status; the debounced new search then
  restarts from the same find-session origin.
- While a restart is pending, Previous and Next are disabled. While searching,
  they operate on matches found so far and are disabled until at least one
  result is known.
- Status text: `Searching… (N)` while results are arriving, `Searching…` while
  no result is known yet, `N of M` when finished, `N of 1000+` when truncated,
  `No matches`, or a concise failure message. With no current result, use
  `M matches` or `1000+ matches`.

### Auto-jump

- The search origin is the reading page when the find bar was opened. Within
  that page, all matches qualify; the origin is page-granular.
- As results arrive, auto-jump once to the first qualifying result received
  whose page is at or after the origin. Linux emits batches in scan order, so
  this is the document-first qualifying result. Adapters that emit out of order
  do not cause a later backward jump; an earlier qualifying result that arrives
  later remains available for Previous/Next but does not move the view.
- `TabController` calls `SearchSession::markAutoJumpComplete()` when the user
  navigates or selects a result manually.
- If the search finishes without any qualifying result and auto-jump has not
  been dismissed by user navigation, wrap to the first document-ordered
  result.
- Query edits do not reset the origin; closing and reopening the find bar does.
- `TabController` keeps a per-find-session flag. Before the first reveal, it
  records the pre-reveal reading state in `NavigationHistory`, even when the
  match is already visible; later Previous/Next and wrap reveals do not add
  history entries. Closing the find session resets the flag.
- The adapter's reveal never records history itself.

### Duplicates and transfers

- Duplicate and transfer create a tab with no active search and a hidden find
  bar.
- Transferring a tab drops its active search; the reading position and existing
  navigation history are preserved.

### Tab switching and revisions

- Search state is per tab. Switching tabs does not cancel a running search, so
  returning to a tab shows its accumulated results. Background searches are
  bounded by `maxResults` and check cancellation between pages and matches.
- A successful attachment of a different revision cancels and clears the
  adapter's native search state and the shell's `SearchSession`, status, and
  highlights. The find bar stays visible with its retained query but no active
  search; it does not restart automatically.
- A failed attachment preserves the current revision and its active search.

## Architecture

### Shared search types

Add `src/documents/search.h`:

```cpp
using SearchResultId = quint64;

enum class SearchMode { Literal }; // Regex later

struct SearchRequest {
    QString pattern;
    SearchMode mode = SearchMode::Literal;
    bool matchCase = false;
    PageIndex originPage = 0;
    int maxResults = 1000;
};

struct SearchResult {
    SearchResultId id = 0;
    PageIndex page = 0;
    // Zero-based ordinal of the match within the page, in document order.
    int indexOnPage = 0;
    QString text;
    QString contextBefore;
    QString contextAfter;
};
```

Notes:

- `SearchMode::Literal` is the only implemented mode. The request shape leaves
  room for `Regex` without changing the adapter interface.
- `id` is monotonic within one search and is never reused within that search.
  `0` means “no current result”.
- `indexOnPage` is a match ordinal, not a character offset. Character offsets
  stay internal to the adapter so a future macOS implementation can use native
  selection indices without changing the shell.
- Context fields are the 64 code units before and after the match on the same
  page, clamped to the page text.
- `maxResults` must be positive. The shell never sends an empty pattern or a
  non-positive cap; an adapter treats such a request as an empty finished
  search.

### Adapter boundary

Extend `PdfView` in `src/pdf_view.h` with default no-op/unsupported
implementations so the macOS build is unaffected:

```cpp
virtual bool supportsTextSearch() const { return false; }

virtual void startSearch(const SearchRequest &request) {}
virtual void cancelSearch() {}
virtual void setCurrentSearchResult(SearchResultId id, bool reveal) {}
virtual void clearSearch() {}

signals:
    void searchResultsAdded(const QVector<SearchResult> &results);
    void searchFinished(bool truncated);
    void searchFailed(const QString &message);
```

Contract:

- Results may arrive in any order for accumulation; the shell sorts by
  `(page, indexOnPage)` for navigation. Adapters should emit in scan order so
  the first arrival is also the document-first result, which gives stable
  auto-jump behavior.
- IDs are unique within a search and are not reused.
- The adapter owns native match objects, highlight geometry, the current match,
  and reveal behavior. `SearchResult` intentionally carries no geometry.
- The shell owns the query and options, result accumulation, the current
  result, history, and UI.
- `setCurrentSearchResult(id, reveal)` updates the current match. Reveal scrolls
  to the first bounding rectangle of that match without recording history.
- `clearSearch` removes all highlights and native match state.
- On a **successful** attachment of a different revision, the adapter cancels
  and clears native search. A failed attachment preserves it. The shell mirrors
  the reset because it owns `SearchSession` and the find bar.
- Results, completion, and failure signals are delivered on the GUI thread.
- The adapter stores at most `maxResults` results. If it detects at least one
  additional match, it reports `searchFinished(true)`; if it reaches the end
  without finding another match, it reports `searchFinished(false)`. See the
  Linux worker for the exact detection rule.
- Each started search emits exactly one terminal signal: `searchFinished` or
  `searchFailed`. A canceled or superseded generation emits neither; stale
  signals are dropped by the adapter.
- An adapter that encounters a catastrophic worker failure emits
  `searchFailed(message)` and no `searchFinished`.

### Shared search session

Add `src/navigation/search_session.{h,cpp}` as GUI-free state. It stores:

- the `SearchRequest`,
- accumulated results sorted by `(page, indexOnPage)`,
- the current result ID,
- the state (`Idle`, `Searching`, `Finished`, `Failed`),
- the truncated flag,
- whether auto-jump has completed.

Behavior:

- Appends batches and inserts them in stable document order, ignoring duplicate
  IDs.
- Records the first qualifying result received at or after `originPage` and
  exposes it as the auto-jump target exactly once, unless auto-jump has already
  been marked complete.
- Does not move the current result backward if an earlier qualifying result
  arrives after auto-jump; the earlier result is still available for
  navigation.
- Exposes `markAutoJumpComplete()` so `TabController` can stop auto-jump after
  user navigation or manual result selection.
- On finish, if auto-jump has neither happened nor been marked complete,
  selects the first qualifying result if one exists; otherwise selects the
  first result.
- Implements Previous and Next with wrap over known results.
- Produces the status text described above.
- Clears on a new search, close, or revision reset.
- Exposes the full result list for a future results view.

Keep result presentation out of `FindBar`; the find bar only owns the query,
status, and navigation. This leaves room for a future results tab and for
filtering within results without changing the adapter.

### Shell wiring

- Add `src/ui/find_bar.{h,cpp}` with named controls.
- `TabController` houses the find bar in the reader pane and creates it lazily
  on the first `showFind()` call. Tabs that never open Find therefore contain no
  extra `QLineEdit` or `QCheckBox`, preserving existing test lookups and startup
  work. `showFind()` is a no-op when `supportsTextSearch()` is false.
- `TabController` owns the `SearchSession`, connects adapter signals, and calls
  `setCurrentSearchResult(id, reveal)` when the current result changes. It also
  marks auto-jump complete when the user navigates or selects a result.
- `TabController` offers `showFind()`, `closeFind()`, `findNext()`,
  `findPrevious()`, `supportsTextSearch()`, `findVisible()`, and
  `canFindNext()`/`canFindPrevious()` for action gating.
- `TabController` resets the session, status, and highlights after a successful
  revision attach and preserves them after a failed attach.
- `MainWindow` adds Find, Find Next, and Find Previous actions:
  - Find is enabled only for loaded tabs with `supportsTextSearch()`.
  - Find Next and Find Previous are enabled only when the find bar is visible
    with a non-empty query and at least one known result.
  - `Ctrl+F` for Find on Linux (the macOS `Cmd+F` remains the Contents
    fallback),
  - standard next/previous shortcuts (`F3` / `Shift+F3` on Linux; the macOS
    next/previous shortcuts are reserved for the future native implementation).
- On Linux, remove the `Find in Contents…` menu action and its shortcut. Keep
  `focusOutlineSearch()` as a programmatic method because existing macOS tests
  call it directly.
- On macOS, install only the `Find in Contents…` action and `Cmd+F` as the
  temporary fallback. Do not install the full-text Find actions or their
  shortcuts until `MacPdfView` supports search; this also avoids ambiguous
  `Cmd+F` registrations.
- Escape handling: the query field handles it directly; a tab-level shortcut
  handles it when the find bar is visible, guarded so Contents focus keeps its
  existing Escape behavior.
- Opening and closing focus follow the existing macOS-safe
  `focusControl`/`focusDocument` pattern, even though only Linux enables the
  feature now.

## Linux implementation

### Search worker

- Add a background search worker for `LinuxPdfView`.
- The worker owns a separate `LoadedPdf`/`QPdfDocument` created from the
  immutable revision bytes. Create, use, and destroy that document in the
  worker thread.
- Clamp `originPage` to `[0, pageCount - 1]` before scanning.
- Scan pages from `originPage` forward, then wrap to `0 … originPage - 1`. This
  makes the 1000-result cap favor matches from the reading position instead of
  filling up on early pages.
- For each page:
  - `QString text = document.getAllText(page).text();` A page whose text cannot
    be extracted is treated as empty; `searchFailed` is reserved for a
    worker-level failure, not a single empty or unreadable page.
  - Find literal matches with `QString::indexOf` using `Qt::CaseSensitive` or
    `Qt::CaseInsensitive`.
  - Matches are non-overlapping and left-to-right. After a match, continue at
    `start + max(1, matchedText.size())`.
  - Use `document.getSelectionAtIndex(page, start, pattern.size())` to obtain
    page-space bounds and the selected text.
  - Validate that the selected text matches the query under the active case
    mode. If it does not, skip that occurrence and continue from
    `start + 1`; this is a defensive fallback for unusual Unicode/index-space
    behavior rather than a silently wrong highlight.
  - Build the public `SearchResult` with a zero-based per-page match ordinal and
    a private record of highlight rectangles.
  - Extract 64 code units of context before and after the match.
  - Stop at `maxResults` results, then continue text-only scanning after the
    last stored match through the rest of the scan order (without building
    results or geometry). If one more literal match is found, set `truncated`
    and stop. If the remaining scan order contains no additional match, report
    `searchFinished(false)`. This makes `1000+` exact rather than a guess.
- Emit results in batches to keep the UI responsive. The private worker payload
  carries both public results and their geometry; the public adapter signal
  carries only `SearchResult` values.
- Cancellation:
  - atomic flag checked between pages, between matches, and during the
    text-only truncation scan,
  - generation counter so stale batches and terminal signals are dropped,
  - no timed wait that leaves a `QThread` running. `startSearch`,
    `attachRevision`, and the adapter destructor cancel the worker and join it
    before replacing or releasing the document. The only uninterruptible
    units are individual Qt PDF calls such as `getAllText(page)` or
    `getSelectionAtIndex(...)`; cancellation is checked between them.
- Use one worker at a time. A new search cancels and joins the previous worker
  before launching its replacement; the 200 ms debounce prevents repeated
  teardown while typing.

Do not use `QPdfSearchModel`: its flags are fixed to case-insensitive and its
timer searches only one page per 100 ms, which is unsuitable for large manuals.

### Private worker payload

The worker-to-adapter channel is not part of `PdfView`. Define an internal
payload in the Linux adapter:

```cpp
struct SearchUpdate {
    QVector<SearchResult> results;
    // Parallel to results; page-space bounds for each result's highlight.
    QVector<QVector<QPolygonF>> bounds;
    bool finished = false;
    bool truncated = false;
    QString error;
};
```

The worker emits it with its generation number. The adapter validates the
generation, stores bounds by result ID and page, re-emits
`searchResultsAdded`, and emits exactly one terminal signal. Declare the payload
metatype if it crosses a queued connection.

### Highlighting and reveal

- Store match rectangles and IDs in the adapter, indexed by page for paint-time
  lookup.
- Paint matches in `LinuxPdfView::paintEvent` using the existing selection
  translate/scale approach:
  - all matches translucent,
  - the current match stronger and distinct,
  - colors adjusted for inverted pages.
- Draw search highlights without changing text selection, copying, or mouse
  input.
- `setCurrentSearchResult(id, reveal)` updates the current match. When
  requested, reveal positions the first bounding rectangle of the match at the
  viewport's top-left with a small margin, clamped to the page and document
  bounds, and updates the scrollbars without recording history.
- `clearSearch` removes all highlights and native match state.
- A successful `attachRevision` cancels and clears search before replacing the
  document; a failed attachment leaves the current search untouched.
- Highlights are painter-only and must not affect text selection, copying, or
  mouse input.

### Performance and cancellation

Add an optional `largeDocumentSearchBenchmark` using
`MYPDFVIEWER_BENCHMARK_PDF`, reporting:

- time to the first result,
- time to cap/finish,
- cancellation/join latency,
- match count,
- worst UI stall observed while a search is running.

Watch for PDFium lock contention between text extraction and page rendering;
document measured behavior. Background searches in inactive tabs are allowed;
the benchmark should cover rendering while another tab searches.

## macOS accounting

This plan does not implement macOS search.

- `MacPdfView` does not override search and therefore reports
  `supportsTextSearch() == false`.
- Shared UI builds on macOS; full-text Find actions are not installed and the
  find bar stays hidden and is not constructed.
- `Find in Contents…` and `Cmd+F` remain as the macOS fallback. Remove the
  fallback when native search lands.
- No PDFKit search session, highlight overlay, preview changes, or macOS search
  tests are part of this work.
- The adapter contract is deliberately platform-neutral so a future macOS
  implementation can provide native `PDFSelection` results, stable IDs,
  context, and cap handling without changing `SearchSession`, `FindBar`, or
  `MainWindow`.
- `focusOutlineSearch()` remains for existing tests; only its Linux menu and
  shortcut entry are removed.
- Product and platform docs explicitly state that full-text search is currently
  Linux-only and that matching is per page.

## Extensibility seams

- **Regex later:** add `SearchMode::Regex` and `QRegularExpression` handling
  inside the Linux worker; no adapter signature or shell changes.
- **Results tab later:** `SearchSession` already exposes the stable,
  document-ordered result set with context; a future panel can wrap it without
  touching adapters.
- **Second-stage search across results:** filter or reorder the session's result
  list in the shell; the adapter is not involved.
- **More match options later:** add fields to `SearchRequest`; existing adapters
  can ignore unsupported options or report them.
- **Platform parity later:** implement `startSearch`, `cancelSearch`,
  `setCurrentSearchResult`, and `clearSearch` in `MacPdfView`, and return true
  from `supportsTextSearch()`. Remove the macOS Contents fallback at the same
  time.
- **Cap policy:** lives in `SearchRequest`, so it can become a preference
  without changing the protocol.

### Multi-threaded search later

The shell-side contract is already compatible with multiple producers: batches
may arrive out of order, results carry stable IDs and page-local ordering, and
the session sorts them. Auto-jump uses the first qualifying result received and
never corrects backward, so a parallel implementation that wants
document-first auto-jump must aggregate before emitting or emit in scan order.
The Linux implementation in this plan is deliberately a single sequential
worker.

A future parallel implementation would need to add:

- a worker pool with shared cancellation and per-worker generation stamps,
- a deterministic cap policy (for example, atomic reservation of result IDs),
- completion aggregation before emitting the terminal signal,
- thread-safe batching into the GUI thread.

A backend caveat applies: Qt PDF serializes PDFium API calls through a
process-global recursive mutex, so multiple `QPdfDocument` instances do not
provide real CPU parallelism for text extraction. A meaningful multi-threaded
speedup would require a different extraction path, not just additional workers.
This plan leaves the door open at the data-flow boundary but does not design or
implement parallel search.

## Testing plan

### Shared and offscreen

New `search_session` unit suite (GUI-free):

- batch ordering and stable sort by page/index,
- unique result IDs and duplicate-ID rejection,
- auto-jump to the first qualifying result received,
- no backward correction when an earlier result arrives later,
- user navigation completes auto-jump,
- wrap after finish when no qualifying result exists,
- Previous and Next over known results,
- truncated status and `1000+` formatting,
- match-case restart and empty-query reset,
- failed state and terminal-signal handling,
- clear/reset behavior.

Linux-only find-bar and shell offscreen suite:

- the find bar is hidden and not constructed by default,
- `Ctrl+F` opens it and captures the origin,
- `Esc` closes it, clears highlights and status, and retains the query,
- Contents filter remains click-only on Linux with no Find shortcut,
- Find Next/Previous are disabled when the bar is hidden, the query is empty,
  or no result is known,
- clearing the query cancels and clears,
- history receives only the first search departure,
- duplicate and transfer drop search,
- a successful revision attach clears search; a failed attach preserves it,
- per-tab find state and tab switching,
- background search state when switching tabs.

Put the unit suite in `tests/unit/search_session_test.cpp`, the Linux shell
suite in `tests/linux/search_shell_test.cpp`, and register both in
`tests/CMakeLists.txt`. Register the Linux suite under the Linux branch with
`QT_QPA_PLATFORM=offscreen`.

### Linux adapter

Extend `linux_adapter_test`:

- literal case-insensitive and case-sensitive results,
- result pages, ordinals, text, and context,
- non-overlapping matches,
- search from an origin page and wrap,
- exactly 1000 matches reported as not truncated,
- more than 1000 matches reported as truncated,
- cancellation by a new query and join latency,
- clear on a successful revision attach and preservation on a failed attach,
- reveal changes the reading page without adding history,
- highlights do not affect selection or copy,
- an inverted-mode smoke check,
- a non-ASCII smoke check for index-space alignment,
- the optional large-document benchmark.

Add fixtures with exactly 1000 occurrences and more than 1000 occurrences for
the cap tests.

### macOS

No new search tests. Existing interactive tests continue to build and run
unchanged; `focusOutlineSearch()` keeps working programmatically, and the lazy
find bar does not add `QLineEdit`/`QCheckBox` children to tabs that never open
Find.

## Documentation updates

- `docs/product/scope.md`: remove full-text search from out of scope; state
  Linux-only availability, per-page matching, and the macOS gap; update `Ctrl+F`
  and Contents wording for the macOS fallback.
- `docs/architecture/navigation.md`: find bar, hidden-by-default and lazy
  construction, auto-jump, origin, first-reveal history, cap, per-page matching,
  Contents click-only on Linux, macOS Contents fallback.
- `docs/architecture/shell.md`: Find, Find Next, and Find Previous actions,
  platform installation/gating, and Find Next/Previous enablement rules.
- `docs/architecture/overview.md`: `SearchRequest` and `SearchResult`,
  `SearchSession`, `FindBar`, Linux worker threading, and private worker payload.
- `docs/architecture/linux/adapter.md`: scan-from-origin worker,
  `getAllText`/`getSelectionAtIndex`, exact cap detection, cancellation/join,
  per-page matching, Unicode/index-space handling, background searches,
  benchmark, and limits.
- `docs/architecture/macos/adapter.md`: search not implemented,
  `supportsTextSearch()` false, Contents fallback, future implementation note.
- `docs/guides/testing.md`: `search_session` and Linux shell suites; no macOS
  search suite.
- `docs/CHANGELOG.md`: feature entry with Linux-only scope.

## Implementation phases

1. **Contract and shared logic**
   - Search types, default `PdfView` search API, `supportsTextSearch()`,
     `SearchSession`.
   - `search_session` unit tests.
   - Verify macOS still builds with no adapter changes.

2. **Shell UI and commands**
   - Lazy, hidden-by-default `FindBar`.
   - `TabController` session wiring, origin, Escape and focus, first-reveal
     history, revision reset.
   - `MainWindow` Find, Find Next, and Find Previous actions; remove the Linux
     Contents Find action and shortcut; keep the macOS fallback.
   - Linux offscreen shell and find-bar tests.

3. **Linux adapter**
   - Background worker, literal matching, private geometry payload, batching,
     exact cap, cancellation and join.
   - Highlight painting, current match, reveal, successful-revision clearing.
   - Adapter and cap tests; large-document benchmark.

4. **Hardening and documentation**
   - Reload, duplicate/transfer, appearance and inverted checks, focus and
     Escape edge cases, Unicode/index-space checks.
   - Platform and architecture docs, CHANGELOG.
   - Manual Linux checks on Wayland/X11, mixed DPI, and a large manual.

## Risks and mitigations

- **Linux-only parity gap:** explicitly documented; macOS does not install the
  full-text UI and keeps the Contents fallback rather than presenting a broken
  full-text find.
- **PDFium lock contention:** text extraction may briefly compete with
  rendering, especially for searches in inactive tabs. Measure, keep the cap,
  and cancel between pages/matches; if measurements show unacceptable stalls,
  cancel on tab deactivation as a follow-up.
- **Streaming navigation semantics:** results arrive incrementally and auto-jump
  uses the first qualifying result received. Document this clearly; Linux emits
  in scan order so the visible behavior is document-first.
- **Cap bias and tail cost:** scan from the reading position and wrap so the
  cap favors nearby matches. Detecting exact `1000+` requires a text-only scan
  after the cap when no extra match exists; measure that tail.
- **Escape conflicts:** guard the tab-level Escape handler so Contents focus
  retains its existing behavior.
- **Thread shutdown:** never destroy a running worker. Cancel and join before
  replacing the document; the only uninterruptible units are individual Qt PDF
  calls.
- **Unicode/index-space behavior:** validate selected text before using it and
  add a non-ASCII test; skip a malformed occurrence rather than painting a
  wrong highlight.
- **Test widget lookup:** lazy find-bar creation keeps existing
  `findChild<QLineEdit *>()` and `findChild<QCheckBox *>()` tests stable; new
  find-bar controls have object names.
- **Future regex, results, and second-stage search:** stable IDs, document
  order, request mode, context fields, and a UI-independent `SearchSession`
  keep those changes out of the adapter boundary.
