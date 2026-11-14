# My PDF Viewer

A read-only PDF viewer for macOS 15+ and Arch Linux, under development.
The shared shell is C++20 / Qt 6 Widgets. The macOS adapter embeds Apple's
PDFKit `PDFView`; the Linux adapter renders with Qt PDF (PDFium).
The macOS adapter foundation,
application shell, reading/navigation, appearance/persistence, and file lifecycle
from [SPEC-v1.md](docs/v1/SPEC-v1.md) §10.1–6 are implemented, including
automated packaging and acceptance checks. v2 replaces the macOS scroll path
with a dedicated scroll surface and preview layer, and adds the About window,
an application icon, drag and Cmd+wheel zoom, Browse/Select Text tools, file
drop, and new outline/link context menus.
See the [adapter notes](docs/v1/adapter-foundation.md),
[application-shell notes](docs/v1/application-shell.md),
[reading/navigation notes](docs/v1/reading-navigation.md),
[appearance/persistence notes](docs/v1/appearance-persistence.md), and
[file lifecycle notes](docs/v1/file-lifecycle.md) for architecture and verification.
See the [v2 release notes](docs/v2/release.md) for changes, packaging, and
verification.
The Linux adapter supports continuous scrolling, page labels, bookmarks, internal
links, text selection within a page, zoom, inversion, and the shared tab,
persistence, and reload features. See the [Linux notes](docs/linux.md) for
implementation details and limitations.

## Development with Nix

The flake follows the development-shell pattern in `fcvm` and `kernel`, including
four host systems and optional `flake.local.nix` additions. Its nixpkgs lock is
the same as `fcvm`'s. Nix provides Qt, the compiler, build tools, and either
Qt PDF on Linux or the macOS SDK on macOS.

```sh
nix develop
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build build
# Linux:
./build/mypdfviewer /path/to/document.pdf
# macOS:
./build/mypdfviewer.app/Contents/MacOS/mypdfviewer /path/to/document.pdf
```

Before these new files have been added to Git, use `nix develop path:.` so Nix
includes untracked sources. Do not mix Homebrew and Nix dependencies in one build
directory. For developer-specific tools, copy `flake.local.example.nix` to
`flake.local.nix` (untracked); use `path:.` when using that untracked override.

## Arch Linux

Install the build tools and Qt dependencies. Arch ships Qt PDF in
[`qt6-webengine`](https://archlinux.org/packages/extra/x86_64/qt6-webengine/files/);
the application links Qt PDF, without embedding a web browser.

```sh
sudo pacman -S --needed base-devel cmake ninja qt6-base qt6-webengine
cmake -S . -B build-arch -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr
cmake --build build-arch
ctest --test-dir build-arch --output-on-failure
./build-arch/mypdfviewer /path/to/document.pdf
```

Optional system installation includes a desktop launcher and PDF file association:

```sh
sudo cmake --install build-arch
```

For a user-local installation, configure with `-DCMAKE_INSTALL_PREFIX="$HOME/.local"`
and install without sudo. Ensure that `$HOME/.local/bin` is in `PATH`.
Qt 6.8 or newer, including its PDF module, is required.

## Build on macOS without Nix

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

## Testing

On macOS a routine CTest run registers only the three GUI-free suites
(`preview_state_machine`, `state_storage`, and `navigation_logic`). They do not
cover the whole application and do not open windows, change focus, or move the
pointer:

```sh
cmake --build build
ctest --test-dir build --output-on-failure
```

The native PDFKit suite is still built, but it is interactive: it activates
windows, moves the physical pointer, and exercises native menus and dialogs.
Register it in a separate build with
`-DMYPDFVIEWER_ENABLE_INTERACTIVE_TESTS=ON`. Choose its display with
`MYPDFVIEWER_TEST_SCREEN=primary|builtin|external|id:<display-id>` and list
displays with `adapter_test --list-test-screens`. See
[docs/v3/testing.md](docs/v3/testing.md) for commands, display selection, and
the focus/interruption caveats. Linux test execution is unchanged.

## Controls

Shortcuts below use macOS names. On Linux, use **Ctrl** in place of **Cmd**
and **Alt** in place of **Option**; **Ctrl+Tab** switches tabs. Closing the
last Linux window quits the application. Open PDFs from a command-line path,
the Open dialog, or your desktop's Open With menu.

- Open a PDF with **Open…**, **Cmd+O**, a command-line path, or Finder's Open With.
- Left-drag with **Browse** (the default) to move around the PDF. Switch to
  **Select Text** in the toolbar or **View** menu to drag-select text and copy it
  with **Cmd+C**.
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
- The current TOC section stays highlighted while you read. Turn this off
  with **Highlight the current section** in Settings.
- **Cmd+Shift+F** toggles automatic scrolling to the current TOC section, also
  available as **Follow reading** in the Contents heading. Each tab remembers
  this setting.
- Set an explicit zoom, use **Cmd++** / **Cmd+-**, **100%** (**Cmd+0**), **Fit width**, or **Fit page**.
- Over the PDF, hold the middle mouse button and drag up to zoom in or down to
  zoom out. You can also hold **Cmd** while scrolling the mouse wheel up or down.
  Both gestures zoom around the point under the cursor when the gesture starts.
  On macOS, you can also pinch with two fingers on a trackpad.
- Choose **View → Page Colors → Follow System**, **Normal**, or **Inverted** per tab.
  New documents follow the system theme. **Invert colors** (**Cmd+I**) toggles an explicit override.
  Inversion includes text, images, and diagrams.
- Windows, tabs, reading position, zoom, sidebar, and appearance restore at launch.
  Reopening a closed document resumes its most recently active view.
- Missing-file tabs retain their saved state and offer **Locate…**, **Retry**, and **Close Tab**.
- External PDF updates reload all associated tabs, preserving reading state.
  Invalid or incomplete updates keep the previous version visible with **Retry** and **Locate…**.
  Shortened documents clamp the position and remove history entries for missing pages.

On macOS, PDFKit draws pages in both modes. Inversion applies inside the native page
drawing context. Newly visible pages can use a temporary PDFKit image while the
native tiles arrive. Compare physical page size manually with Preview because
zoom percentages can differ between applications.

There is no save, annotation, or markup UI. On macOS, form widgets are made
read-only in memory; on Linux, forms are rendered without interactive widgets. Password-protected PDFs currently produce an explanatory error. The
original PDF is opened for reading only and is never written by the application.

## Verification

Verified on Apple Silicon, macOS 15.7.9:

- Built with the Nix shell (Clang 21.1.8, Qt 6.11.2, macOS SDK 15.5).
- Also built with Apple's Command Line Tools and Homebrew Qt 6.12.0.
- `nix flake check path:. --all-systems --no-build` evaluated all four shells.
- Launched the Nix-built app outside the shell and opened the supplied 447-page
  ARM manual. Checked page entry, navigation, scrolling, 100% / fit-width zoom,
  inversion, and restoration of normal colors in the live UI.

Verified on x86_64 Arch Linux with GCC 16.2.1 and Qt 6.12.0:

- CMake/Ninja application and test builds.
- Storage, navigation, and Linux adapter tests using Qt's offscreen platform.
- Linux adapter checks cover labels/bookmarks, failed revision attachment,
  restoration/resizing, zoom, rendered inversion, internal links, selection/copy,
  and recovery after an invalid external update.

Rendering equivalence with Preview and interactive Wayland/X11 desktop behavior
remain for manual assessment. The macOS build was not rerun for the Linux changes.
