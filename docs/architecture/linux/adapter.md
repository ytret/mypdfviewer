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
- The Open dialogs and Locate use a `QFileDialog` instance through
  `src/ui/pdf_file_dialog.h`. Qt's `getOpenFile*` convenience functions restrict
  the platform dialog to the local file scheme, which makes KDE's dialog drop
  the Trash, Network, and Recent places and enlarge every Places icon.

The installed desktop entry accepts multiple local PDF paths and advertises
`application/pdf`; it does not override the user's default PDF application.

## Current limits

- Rendering runs on the GUI thread. Complex pages may briefly block interaction
  on their first render; cached pages avoid that work.
- Very high zoom magnifies the bounded page image rather than rendering tiles.
- Text selection stays within its starting page and does not auto-scroll.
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
revision are reused for its views and never leak into another revision. The
shared storage and navigation suites also run on Linux; no macOS SDK is needed.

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
measured sizes instead of querying each destination page again.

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
