# Repository Guidelines

## Project Structure & Module Organization

My PDF Viewer is a read-only PDF viewer using C++20 and Qt 6 Widgets.
`src/pdf_view.h` defines the shared adapter interface. Platform implementations
live in `src/platform/macos/` (Objective-C++ and PDFKit) and
`src/platform/linux/` (Qt PDF). The macOS adapter is grouped into `document/`
(bytes to native objects and metadata), `rendering/` (page rasters and the
surfaces that compose them), and `view/` (`PdfView` hosting, input, sync,
search). Keep platform-specific behavior there.
Shared application lifecycle, document loading, navigation, persistence, and UI
live in `src/app/`, `src/documents/`, `src/navigation/`, `src/state/`, and
`src/ui/`. Tests are in `tests/`: `unit/` holds the GUI-free Qt suites,
`macos/adapter_*_test.mm` holds the native PDFKit adapter slots, and `linux/`
holds the Qt PDF adapter suite. The adapter harness is shared from `support/`:
`adapter_test.h` declares the suite, `adapter_main.mm` runs it,
`adapter_fixture.{h,mm}` holds its fixtures and probes, and
`test_display.{h,mm}` selects and manages displays. Test registration lives in
`tests/CMakeLists.txt`. Icons and bundle metadata live in `resources/`,
architecture and acceptance notes in `docs/` (start at `docs/README.md`; release
history is in `docs/CHANGELOG.md`), and release utilities in `scripts/`.

## Build, Test, and Development Commands

Use Qt 6.4.2+; macOS requires version 15+, and Linux requires Qt PDF.
Enter `nix develop`, then run:

```sh
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build build
ctest --test-dir build --output-on-failure
```

These configure, compile, and run the registered tests. On macOS the default
CTest registration is GUI-free; configure a separate build with
`-DMYPDFVIEWER_ENABLE_INTERACTIVE_TESTS=ON` for the native PDFKit suite. Native
tests activate windows and move the pointer, so run them on a separate Mac or
VM when they must not interrupt work; see `docs/guides/testing.md`. Launch with
`./build/mypdfviewer file.pdf` on Linux or
`./build/mypdfviewer.app/Contents/MacOS/mypdfviewer file.pdf` on macOS.
Use `nix develop path:.` when untracked sources or local overrides must be
included. Keep Homebrew and Nix dependencies in separate build directories.

## Coding Style & Naming Conventions

Follow `.clang-format`: LLVM-based formatting, four-space indentation, and an
80-column limit. Format changed C++ and Objective-C++ files with
`clang-format -i path/to/file`. Use snake_case filenames, PascalCase types,
camelCase functions, and trailing underscores for C++ member fields, matching
surrounding code. Keep shared interfaces independent of native frameworks.

## Testing Guidelines

Tests use Qt Test and CTest; files follow `*_test.cpp` or `*_test.mm` naming.
Add regression cases for behavioral fixes. Routine macOS CTest covers four
noninteractive suites, including offscreen Contents layout. Run focused native
cases from an interactive build with
`./build-interactive/adapter_test browseLinkCursor browseLinkCursorZoomed`, and
select placement with `MYPDFVIEWER_TEST_SCREEN`. Use
`adapter_test --list-test-screens` for identifiers. Native tests require an
active GUI session and can steal focus; avoid screen corners when moving the
physical pointer because they may trigger hot corners. Linux adapter tests run
offscreen through CTest; its opt-in large-document benchmarks are described in
`docs/architecture/linux/adapter.md`. No numeric coverage threshold is
configured.

## Commit Guidelines

Use short imperative commit subjects describing behavior, such as
`Fix cursor activation and hover tracking`. Identify platform checks that could
not be run. Keep generated build outputs and developer-specific
`flake.local.nix` overrides out of commits.
