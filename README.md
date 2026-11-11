# My PDF Viewer

A macOS 15+ read-only PDF viewer under development.
The shared shell is C++20 / Qt 6 Widgets. A small Objective-C++ adapter embeds an
actual Apple PDFKit `PDFView`; Qt does not render PDF pages. The adapter foundation,
application shell, reading/navigation, appearance/persistence, and file lifecycle
from [SPEC-v1.md](docs/v1/SPEC-v1.md) §10.1–6 are implemented, including
automated packaging and acceptance checks. The v1.1 candidate covers the seven
[reported bugs](docs/v1/BUGS-IN-v1.md), including the latest Fit Width resize fix.
Visual review of the resize fix is pending.
See the [adapter notes](docs/v1/adapter-foundation.md),
[application-shell notes](docs/v1/application-shell.md),
[reading/navigation notes](docs/v1/reading-navigation.md),
[appearance/persistence notes](docs/v1/appearance-persistence.md), and
[file lifecycle notes](docs/v1/file-lifecycle.md) for architecture and verification.
See the [v1.1 release candidate guide](docs/v1.1/release-candidate.md) for
packaging, bugfix verification, and remaining visual checks.
The Linux adapter remains deferred.

## Development with Nix

The flake follows the development-shell pattern in `fcvm` and `kernel`, including
four host systems and optional `flake.local.nix` additions. Its nixpkgs lock is
the same as `fcvm`'s. The shell is available on Linux, but the current application
requires macOS. Nix provides Qt, the compiler, build tools, and the macOS SDK.

```sh
nix develop
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build build
./build/mypdfviewer.app/Contents/MacOS/mypdfviewer /path/to/document.pdf
```

Before these new files have been added to Git, use `nix develop path:.` so Nix
includes untracked sources. Do not mix Homebrew and Nix dependencies in one build
directory. For developer-specific tools, copy `flake.local.example.nix` to
`flake.local.nix` (untracked); use `path:.` when using that untracked override.

## Build without Nix

Full Xcode is not required. Apple's Command Line Tools include the SDK and clang
needed to link the system PDFKit framework. With Qt 6.8+ and CMake installed:

```sh
cmake -S . -B build-native -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build build-native
open build-native/mypdfviewer.app
```

If Qt cannot be found, add `-DCMAKE_PREFIX_PATH="$(brew --prefix qtbase)"` to the
configure command. Build outputs are local development apps linked to that
environment's Qt installation, not standalone distributable bundles.

## Controls

- Open a PDF with **Open…**, **Cmd+O**, a command-line path, or Finder's Open With.
- Scroll and select/copy text with PDFKit's native interaction (**Cmd+C**).
- Open multiple PDFs in tabs; reopening an open PDF focuses its most recently
  active view across windows.
- **Duplicate Tab** (**Cmd+Shift+D**) copies position, zoom, and inversion mode.
- Cmd-click an internal link to open its destination in a new tab.
- Use **Cmd+1–9**, **Cmd+Shift+[ / ]**, or **Control+Tab** to select tabs.
- Drag tabs to reorder; use the **Window** menu to move tabs to another/new window.
- **Cmd+N** creates a window; **Cmd+W** closes a tab; **Cmd+Shift+W** closes a window.
  Closing the last window keeps the app running; **Cmd+Q** quits.
- **Cmd+F** focuses the live TOC filter. Arrow keys select; Enter navigates; Escape clears.
  **Ctrl+K** deletes from the cursor to the end of the filter.
- **Cmd+L** focuses page entry: use a label (`iv`, `D1-123`) or `#38` for physical page 38.
  The toolbar shows the current label and physical position. **Previous** / **Next** step pages.
- **Cmd+Option+Left / Right** navigate Back / Forward, preserving within-page positions.
- **Cmd+Shift+L** shows/hides the per-tab contents sidebar.
- Set an explicit zoom, use **Cmd++** / **Cmd+-**, **100%** (**Cmd+0**), **Fit width**, or **Fit page**.
- Choose **View → Page Colors → Follow System**, **Normal**, or **Inverted** per tab.
  New documents follow the system theme. **Invert colors** (**Cmd+I**) toggles an explicit override.
  Inversion includes text, images, and diagrams.
- Windows, tabs, reading position, zoom, sidebar, and appearance restore at launch.
  Reopening a closed document resumes its most recently active view.
- Missing-file tabs retain their saved state and offer **Locate…**, **Retry**, and **Close Tab**.
- External PDF updates reload all associated tabs, preserving reading state.
  Invalid or incomplete updates keep the previous version visible with **Retry** and **Locate…**.
  Shortened documents clamp the position and remove history entries for missing pages.

Normal mode uses PDFKit's default text rendering with no PDF bitmap intermediate.
Inversion applies a display-scale-aware Core Image filter chain in sRGB to the
native document view's displayed contents; turning it off removes the filters.
It does not change the document or rerender
it using another PDF engine. Compare physical page size manually with Preview;
zoom percentage labels need not correspond between applications.

There is no save, annotation, or markup UI. Form widgets are made read-only in
memory. Password-protected PDFs currently produce an explanatory error. The
original PDF is opened for reading only and is never written by the application.

## Verification

Verified on Apple Silicon, macOS 15.7.9:

- Built with the Nix shell (Clang 21.1.8, Qt 6.11.2, macOS SDK 15.5).
- Also built with Apple's Command Line Tools and Homebrew Qt 6.12.0.
- `nix flake check path:. --all-systems --no-build` evaluated all four shells.
- Launched the Nix-built app outside the shell and opened the supplied 447-page
  ARM manual. Checked page entry, navigation, scrolling, 100% / fit-width zoom,
  inversion, and restoration of normal colors in the live UI.

Rendering equivalence with Preview remains for manual assessment. No Linux
application build or Linux rendering comparison has been performed.
