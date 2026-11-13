# Repository Guidelines

## Project Structure & Module Organization

My PDF Viewer is a read-only PDF viewer using C++20 and Qt 6 Widgets.
`src/pdf_view.h` defines the shared adapter interface. Platform implementations
live in `src/platform/macos/` (Objective-C++ and PDFKit) and
`src/platform/linux/` (Qt PDF). Keep platform-specific behavior there.
Shared application lifecycle, document loading, navigation, persistence, and UI
live in `src/app/`, `src/documents/`, `src/navigation/`, `src/state/`, and
`src/ui/`. Tests are in `tests/`: `adapter_test.h` declares the macOS adapter
suite, the `adapter_*_test.mm` groups hold its slots, and
`adapter_fixture.{h,mm}` holds their shared fixtures and probes. Icons and
bundle metadata live in `resources/`, architecture and acceptance notes in
`docs/`, and release utilities in `scripts/`.

## Build, Test, and Development Commands

Use Qt 6.8+; macOS requires version 15+, and Linux requires Qt PDF.
Enter `nix develop`, then run:

```sh
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build build
ctest --test-dir build --output-on-failure
```

These configure, compile, and run the registered tests. Launch with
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
Add regression cases for behavioral fixes. Run focused macOS cases with
`./build/adapter_test browseLinkCursor browseLinkCursorZoomed`.
Native cursor tests require an active GUI session; avoid screen corners when
moving the physical pointer because they may trigger hot corners. Linux adapter
tests run offscreen through CTest. No numeric coverage threshold is configured.

## Commit Guidelines

Use short imperative commit subjects describing behavior, such as
`Fix cursor activation and hover tracking`. Identify platform checks that could
not be run. Keep generated build outputs and developer-specific
`flake.local.nix` overrides out of commits.
