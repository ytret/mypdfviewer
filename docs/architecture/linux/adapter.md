# Linux adapter

Layer: platform (Linux/Qt PDF). Covers the Qt PDF implementation, rendering,
limits, and the resize benchmark. Shared behavior is in the architecture
documents under `../`.

## Selection and binding

The Linux build uses Qt PDF, supplied by `qt6-webengine` on Arch Linux. CMake
selects `src/platform/linux` and links `Qt6::Pdf`; Objective-C++, Apple
frameworks, and the native macOS tests are selected only on macOS. The shared
shell, navigation, file lifecycle, and state format are used on both platforms.
Ctrl replaces Cmd in shortcuts, and closing the final window exits the
application.

## Revisions

Each revision is parsed from an immutable in-memory snapshot, and the Qt PDF
document keeps its backing buffer alive for its lifetime. Metadata extraction
includes page labels, page sizes, and a nested bookmark outline. A replacement
is parsed and validated before it is attached, so failed attachments and
invalid reloads preserve the previous revision. No PDF bytes are written back
to disk.

## Viewport and rendering

- Pages are laid out continuously in points, using 96/72 logical pixels per point
  at 100 %. Only visible pages are rendered.
- A per-view image cache is limited to 64 MiB; each page render is limited to
  4096 px on its longest edge. Cached images are retained across navigation and
  unchanged zoom or appearance; changing revision or inversion invalidates them.
- Page dimensions and cumulative heights are cached once per revision. Layout
  uses those sums without traversing the document, and painting and anchor
  capture locate the first visible page with binary search.
- During window or Contents resizing, cached page images are scaled as previews.
  After 120 ms without another viewport resize, visible pages render at final
  resolution. A page newly exposed during a drag may show blank paper until that
  refinement.
- Manual zoom, Fit Width, and Fit Page restore the normalized reading anchor
  after layout changes.

Rendering composites onto white before optional RGB inversion, which includes
text, images, and diagrams. The shared shell resolves Follow System into the
adapter's inversion flag.

## Interaction

- **Browse** is the default tool and pans the PDF on left-drag (closed-hand
  cursor). **Select Text** switches to drag-selection within one page (I-beam
  cursor). Copy uses the system clipboard.
- Ctrl+wheel and middle-button drag zoom, using the same stepped zoom constants
  as macOS.
- Internal PDF links pass their destination and keyboard modifiers to the shared
  navigation controller; Ctrl-click opens a destination in another tab.
  Bookmarks and page entry use the same destinations as the macOS adapter.
- External URL links are ignored. Forms and annotations have no editing UI.
- Linux uses the desktop's Qt font and application menus. Per-document reading
  state remains available when a PDF is reopened later.
- The scroll area installs an event filter for the resolved page-key table.
  Arrow keys scroll 40 logical pixels, Page Up/Down use the scrollbar's page
  step, Home/End jump to its bounds, and Space can be bound as a page-down
  alias. Whitelisted keys that are unbound are consumed rather than falling
  through to the scroll area. Matching requires the exact modifiers; window
  `QAction` shortcuts are resolved by Qt before the scroll area, and text fields
  keep their editing keys because the filter only sees keys while the PDF area
  itself owns focus. Window managers can reserve
  chords before they reach Qt, notably Ctrl+Alt+Left/Right for workspace
  switching and sometimes Ctrl+Alt+F. The application cannot detect or override
  a global grab; choose another binding when a desktop reserves one.
- The Open dialogs and Locate use a `QFileDialog` instance through
  `src/ui/pdf_file_dialog.h`. Qt's `getOpenFile*` convenience functions restrict
  the platform dialog to the local file scheme, which makes KDE's dialog drop
  the Trash, Network, and Recent places and enlarge every Places icon.

The installed desktop entry accepts multiple local PDF paths and advertises
`application/pdf`; it does not override the user's default PDF application.

## Full-text search

Linux implements the shared optional search contract. `supportsTextSearch()`
returns true; the macOS adapter implements the same contract with PDFKit. The
shell installs the same full-text actions on both platforms.

- A `QThread` worker owns a separate `QPdfDocument` created from the revision's
  immutable bytes. It scans pages from the requested origin forward, then wraps.
- Each page is read with `QPdfDocument::getAllText`. Literal matching uses
  `QString::indexOf` with the find bar's case mode. Each accepted match is
  validated with `getSelectionAtIndex(page, start, pattern.size())`; the native
  selection supplies page-space highlight polygons. Matches that do not validate
  are skipped rather than painted at the wrong location.
- Matching is non-overlapping and per page. Page boundaries and newlines in the
  extracted text break a match; overlapping occurrences at the same start are
  not produced. Context is the 64 code units before and after the match.
- Results are batched to the GUI thread. The adapter stores bounds by result ID
  and page, re-emits the public results, and paints all matches in
  `paintEvent`. The current match gets a stronger color; inverted pages use a
  yellow highlight so it stays visible.
- The adapter stores at most `maxResults` (the shell uses 1000). After the cap,
  the worker continues scanning text only. Finding one more match reports
  `searchFinished(true)`; reaching the end without one reports false, so an exact
  1000 is not mislabeled `1000+`.
- Cancellation is an atomic flag checked between pages, matches, and text-only
  cap checks. A new search, `clearSearch`, a successful revision attach, or view
  destruction cancels and joins the previous worker before replacing it. Qt PDF
  calls such as `getAllText` and `getSelectionAtIndex` cannot be interrupted.
  Generation numbers drop queued batches from superseded workers.
- Revealing a result scrolls the first highlight polygon near the viewport's
  top-left. Painting and reveal never create navigation history; the shell
  records the first departure in a find session.
- Inactive-tab searches are allowed and use the same process-global PDFium
  mutex as rendering, so a background search can briefly delay a page render.

## Current limits

- Rendering runs on the GUI thread. Complex pages may briefly block interaction
  on their first render; cached pages avoid that work.
- Very high zoom magnifies the bounded page image rather than rendering tiles.
- Text selection stays within its starting page and does not auto-scroll.
- Full-text search is literal and per page. It does not match across page
  boundaries or newlines, and it has no regex, whole-word, diacritic-folding, or
  cross-line mode. At most 1000 results are retained.
- Full-text search uses each platform's text extraction. Linux relies on
  PDFium through Qt PDF; macOS relies on PDFKit page strings.
- External URLs are ignored; forms and annotations are read-only.
- Password-protected PDFs remain unsupported, as on macOS.
- Automated UI tests use the offscreen platform. Wayland/X11 behavior, desktop
  file-manager integration, mixed-DPI displays, and large-document performance
  still need interactive verification.

## Verification

```sh
cmake -S . -B build-arch -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build build-arch
ctest --test-dir build-arch --output-on-failure
```

`linux_adapter` creates an in-memory PDF fixture with labels, bookmarks, text,
colored content, and an internal link. Tests exercise metadata, rendered pixels,
selection and clipboard, normalized restoration and resizing, latest-request
navigation, invalid revisions, and shell reload recovery. Resize regressions
compare the refined page image with a freshly rendered view and check anchor
preservation across mixed portrait/landscape pages in all zoom modes.
`preparedGeometryHandoff` checks that the page sizes measured while preparing a
revision are reused for its views and never leak into another revision.
`textSearch` covers literal results, context, case modes, non-ASCII extraction,
line-break behavior, empty requests, and replacing a running worker. `searchCap`
distinguishes exactly 1000 from more than 1000, and `searchHighlightAndReveal`
checks highlight pixels and reveal. The shared storage, navigation, and
search-session suites also run on Linux; no macOS SDK is needed.

## Large-document opening

Measuring every page and reading the outline both need each page dictionary,
and PDFium has no bulk API for either. Two costs made large documents slow to
open:

- `QPdfBookmarkModel::setDocument` resolves each destination by page object
  number. PDFium searches its page list for that number, and the list only fills
  in as page dictionaries are parsed, so an unmeasured document re-walked the
  whole page tree once per outline entry. On the ARM manual that was 14.5 s of
  the 18.5 s open.
- Metadata preparation and `attachRevision` each parsed the revision and
  measured every page, so the page dictionaries were prepared twice.

Metadata preparation now measures the pages before extracting the outline, and
the view attaching that revision reuses the measurements instead of measuring
again. The handoff is keyed by the prepared revision object, holds nothing but
page sizes, and is never used for another revision; the view measures its pages
itself when no prepared entry matches. Outline destinations also reuse the
measured sizes instead of querying each destination page again. Loading,
measurement, and outline extraction live in
`src/platform/linux/pdf_document.cpp` behind `pdf_document.h`, so the view in
`pdf_view.cpp` only sees prepared revisions.

On the 16,825-page, 155 MiB ARM manual with the byte cache warm, Arch Linux
RelWithDebInfo, Qt 6.12.0, offscreen platform, and a session saved at page 3131:

| Opening | Before | After |
| --- | ---: | ---: |
| Fresh tab (`openFile`) | 18.4–18.6 s | 4.5–4.6 s |
| Restored session | 18.6–18.7 s | 4.3–4.6 s |

After the change the remaining time is 3.2 s of first-touch page-dictionary
parses, 0.7 s of parsing the snapshot twice, 0.3 s of outline extraction, 0.3 s
of releasing the prepared document, and about 20 ms of byte reading. Sharing
that document with the attaching view would save the second parse and the
release, about 0.6 s, but it would keep a native document alive across
revisions; it is left out until that lifetime cost is acceptable.

The opt-in benchmark reports opening time from `openFile` (or a restored
session) to adapter readiness and first paint:

```sh
QT_QPA_PLATFORM=offscreen \
  MYPDFVIEWER_BENCHMARK_PDF=/path/to/large.pdf \
  MYPDFVIEWER_BENCHMARK_STATE=/path/to/state-directory-copy \
  ./build-arch/linux_adapter_test largeDocumentOpenBenchmark
```

It is skipped unless `MYPDFVIEWER_BENCHMARK_PDF` is set, and the restored
session round runs only when a state directory is supplied. That directory is
copied into a temporary location first, so a live session directory is only
read.

## Large-document resize benchmark

The benchmark drives window resizing and Contents splitter changes through the
shared shell:

```sh
QT_QPA_PLATFORM=offscreen MYPDFVIEWER_BENCHMARK_PDF=/path/to/large.pdf \
  ./build-arch/linux_adapter_test largeDocumentResizeBenchmark
```

It is skipped unless the PDF path is supplied. It opens the PDF, navigates to page
index 5000 (or the final page in a shorter document), warms the view, and measures
24 consecutive resize/paint steps for each operation. Loading and the idle
refinement wait are outside the drag timings; refinement CPU time is reported
separately. Timings include the shared shell and Contents updates.

On the 16,825-page, 156 MiB ARM manual, Arch Linux RelWithDebInfo, Qt 6.12.0,
offscreen platform:

| Operation, 24 steps | Before wall time | After wall time | Before CPU time | After CPU time |
| --- | ---: | ---: | ---: | ---: |
| Window resize | 2671 ms | 128 ms | 2694 ms | 154 ms |
| Contents width | 2695 ms | 129 ms | 2723 ms | 157 ms |

Worst individual steps decreased from 115–116 ms to 12–22 ms. Final refinement
used another 17 ms of CPU after the window drag and 5 ms after the Contents drag.
These numbers come from a synthetic drag with a warmed page; interactive
compositor performance and first-time page rendering can differ.

## Large-document search benchmark

The opt-in benchmark reports first-result latency, finish time, match count,
worker cancellation/join time, and the worst GUI stall observed while the search
is running. It is skipped unless a PDF is supplied. Set
`MYPDFVIEWER_BENCHMARK_SEARCH` to override the default `the` pattern:

```sh
QT_QPA_PLATFORM=offscreen \
  MYPDFVIEWER_BENCHMARK_PDF=/path/to/large.pdf \
  MYPDFVIEWER_BENCHMARK_SEARCH=the \
  ./build-arch/linux_adapter_test largeDocumentSearchBenchmark
```

The benchmark measures from `startSearch` while processing paint events, so it
also exposes UI stalls caused by PDFium lock contention. Cancellation time
includes waiting for the current Qt PDF call to return.
