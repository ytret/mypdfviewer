# Linux adapter

The Linux build uses Qt PDF, supplied by `qt6-webengine` on Arch Linux. CMake
selects `src/platform/linux` and links `Qt6::Pdf`; Objective-C++, Apple frameworks,
and the native macOS tests are selected only on macOS. The shared shell and
state format are used on both platforms.

Each revision is parsed from an immutable in-memory snapshot. The Qt PDF document
retains its backing buffer for its entire lifetime. Metadata extraction includes
page labels and a nested bookmark outline. A replacement is parsed before it is
attached, so failed attachments and invalid reloads preserve the previous revision.
No PDF bytes are written back to disk.

The viewport lays out pages continuously in points, using 96/72 logical pixels
per point at 100%. Only visible pages are rendered. A per-view image cache is
limited to 64 MiB; each page render is limited to 4096 pixels on its longest edge.
Manual zoom, fit width, and fit page restore the normalized reading anchor after
layout changes. Page dimensions and cumulative heights are cached once per
revision. Layout updates use those sums without traversing the document, and
painting and anchor capture locate the first visible page with binary search.
During window or TOC resizing, cached page images are scaled as previews. After
120 ms without another viewport resize, visible pages are rendered at the final
resolution. A page newly exposed during a drag may show a blank background until
that refinement. Rasters are retained across navigation and unchanged zoom or
appearance; changing revisions or inversion invalidates them.

Rendering composites onto white before optional RGB inversion,
which includes text, images, and diagrams. The shared shell resolves Follow
System into the renderer's inversion flag.

The default Browse tool pans the PDF when you drag with the left mouse button.
Switch to Select Text in the reading toolbar or View menu to drag-select text
within one page. Copy uses the system clipboard.
Internal PDF links pass their destination and keyboard modifiers to the shared
navigation controller; Ctrl-click opens a destination in another tab. Bookmarks
and page entry use the same destinations as the macOS adapter.

Linux uses the desktop's Qt font and application menus. Ctrl shortcuts replace
macOS Command shortcuts, and Ctrl+Tab cycles tabs. Closing the final window exits;
per-document reading state remains available when reopening a PDF. The installed
desktop entry accepts multiple local PDF paths and advertises `application/pdf`.
It does not override the user's default PDF application.

## Current limits

- Rendering runs on the GUI thread. Complex pages may briefly block interaction
  on their first render; cached pages avoid that work.
- Very high zoom magnifies the bounded page image rather than rendering tiles.
- Text selection stays within its starting page, without selection auto-scroll.
- External URL links are ignored. Forms and annotations have no editing UI.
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

`linux_adapter_test` creates an in-memory PDF fixture with labels, bookmarks,
text, colored content, and an internal link. Tests exercise actual metadata,
rendered pixels, selection/clipboard, normalized restoration and resizing,
latest-request navigation, invalid revisions, and shell reload recovery. Resize
regressions also compare the refined page image with a freshly rendered view and
check anchor preservation across mixed portrait/landscape pages in all zoom modes.
Existing
storage and navigation suites also run on Linux. No macOS SDK is needed.

## Large-document resize benchmark

To exercise window resizing and TOC splitter changes through the shared shell:

```sh
QT_QPA_PLATFORM=offscreen MYPDFVIEWER_BENCHMARK_PDF=/path/to/large.pdf \
  ./build-arch/linux_adapter_test largeDocumentResizeBenchmark
```

This optional test is skipped unless the PDF path is supplied. It opens the PDF,
navigates to page index 5000 (or the final page in a shorter document), warms the
view, and measures 24 consecutive resize/paint steps for each operation. Loading
and the idle refinement wait are outside the drag timings; refinement CPU time is
reported separately. Timings include the shared shell and TOC updates.

On the 16,825-page, 156 MiB Arm A-profile Architecture Reference Manual
(M.a.a, DDI0487), using the Arch Linux RelWithDebInfo build with Qt 6.12.0 and
the offscreen platform:

| Operation, 24 steps | Before wall time | After wall time | Before CPU time | After CPU time |
| --- | ---: | ---: | ---: | ---: |
| Window resize | 2671 ms | 128 ms | 2694 ms | 154 ms |
| TOC width | 2695 ms | 129 ms | 2723 ms | 157 ms |

Worst individual steps decreased from 115–116 ms to 12–22 ms. Final refinement
used another 17 ms of CPU after the window drag and 5 ms after the TOC drag.
These measurements
are from a synthetic drag with a warmed page; interactive desktop compositor
performance and first-time page rendering can differ.
