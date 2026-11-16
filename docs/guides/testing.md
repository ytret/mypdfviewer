# Testing

Layer: guide. Test sources and registration live in `tests/`: `unit/` holds the
GUI-free Qt suites, `macos/` the native PDFKit adapter suites, `linux/` the Qt PDF
adapter suite, and `support/` the harness the native suites share. Registration
is in `tests/CMakeLists.txt`.

## Suites

Noninteractive, safe to run while working:

| CTest name | Covers |
| --- | --- |
| `preview_state_machine` | macOS scroll session coordinates, anchors, state machine, and sync lifecycle (portable C++, runs everywhere). |
| `state_storage` | Session checkpoint encoding, atomic replacement, corrupt and future state. |
| `navigation_logic` | Labels, filtering, outline model proxies, and history. |
| `search_session` | GUI-free result ordering, auto-jump, wrapping, truncation, failure, and status text. |
| `outline_restoration` | Contents expansion layout using Qt's offscreen platform. |
| `key_bindings` | Command catalog defaults, validation and reserved keys, swap-aware conflict resolution, unknown/fixed IDs, and page-binding extraction. |
| `settings` | Preference storage, startup policy, control binding, key-binding persistence/normalization, conflict and reset behavior, and the Shortcuts page, using unavailable documents so no native PDF window opens. |
| `image_color_spaces` | The in-memory image color space rewrite: classic and stream cross-references, object streams, `Indexed` bases, encryption, malformed files, and idempotence. |

On Linux, `linux_adapter` runs offscreen through CTest. It covers metadata,
rendered pixels, selection and clipboard, restoration and resize, invalid
revisions, reload recovery, default/custom/unbound page keys, and full-text
search: literal and case-mode results, context, non-ASCII and per-page matching,
the 1000-result cap, highlight pixels, reveal, cancellation/join, and the
optional large-document benchmark.

`search_shell` runs offscreen on Linux and covers the shared shell behavior:
lazy find-bar creation, action enablement, debounce and status, origin-page
navigation, revision reset versus failed-attach preservation, background search
state across tab switches, rebound Find and Filter Contents shortcuts, page keys
ignored by text fields, and dropping search from duplicate and transferred tabs.
It does not run on macOS because the native container cannot start under the
offscreen platform; the interactive `text_search` group covers the same shell
flow with a real window.

`macos_text_search` is a GUI-free PDFKit driver suite: literal results and
context, case mode, origin and wrap, exact cap versus truncation, and
cancellation. The interactive `text_search` adapter group covers native search,
reveal, revision clearing, Cmd+F focus routing, Cmd+G/Cmd+Shift+G navigation,
find-bar status, Escape, and reopening with a retained query.

On macOS, `adapter_test` holds the native PDFKit suite. Its CTest groups activate
application windows, move the physical pointer, and exercise native menus and
modal dialogs:

| Group | Focus |
| --- | --- |
| `cursor_first_open` | First-open cursor state. |
| `preview_surface` | Preview host, overlay lifecycle, selection, zoom, handoff. |
| `pinch_zoom_metrics` | Trackpad pinch input, composed preview cadence, per-frame composition cost, content coverage, and commit latency on the large manual. |
| `preview_text_handoff` | Text sharpness across handoff positions and zooms. |
| `adapter_foundation` | Adapter contract, native state, resize, rendering, and readiness. |
| `application_shell` | Opening routes, tabs, windows, menus, About, file drops, rebound native menu equivalents with PDFKit focus, and page keys. |
| `reading_navigation` | Links, history, Contents following and highlighting, metadata. |
| `appearance_persistence` | Native appearance, restoration, resume ownership, missing files. |
| `settings_integration` | Reading defaults, Settings menu behavior, and the window-independent fallback Preferences equivalent. |
| `file_lifecycle` | Reload transactions, watching, retries, missing files, banner layout. |

The platform suites also cover reading defaults with real PDFs,
duplicate/transfer inheritance, and large-document opt-in checks described in the
platform documents.

`pinch_zoom_metrics` is the interactive benchmark for trackpad pinch zooming. It
skips unless `MYPDFVIEWER_TEST_PDF` names a large manual, because the numbers
come from real raster work on text-dense pages:

```sh
MYPDFVIEWER_TEST_PDF="$PWD/build/Arm A-profile - Architecture Reference Manual - M.a.a - DDI0487.pdf" \
  ./build/adapter_test pinchZoomPerformance
```

It synthesizes magnification events at trackpad sample rate through the
production local monitor, then reports per-profile `ACCEPTANCE pinch` rows:
handler percentiles for movement samples, composed preview frames per second,
per-frame composition cost, captured frame gaps, blank frames, the release
event's commit cost, and the settle latency until PDFKit is native and sharp
again. Every composed frame must also fit an 8 ms display interval, which is
what 120 Hz zooming needs. Results and their meaning are in
[macOS rendering](../architecture/macos/rendering.md). Screen capture delivers
roughly two thirds of the displayed frames on the measured machine, so the
preview cadence, not the captured cadence, is the animation check.

## Routine tests

Interactive macOS tests are off by default, so a routine CTest run does not open
windows, change focus, or move the pointer:

```sh
nix develop
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build build
ctest --test-dir build --output-on-failure
```

`adapter_test` is still built. Running it directly, including with Qt Test
arguments, is an explicit interactive operation:

```sh
./build/adapter_test browseLinkCursor browseLinkCursorZoomed
./build/adapter_test customMenuShortcutWithNativeFocus fallbackMenuShortcuts
```

For shortcut work, the focused shared checks are:

```sh
./build/key_bindings_test
./build/settings_test
```

## Separate interactive build

Use a separate build directory for native coverage so routine CTest runs stay
quiet without rebuilding between configurations:

```sh
cmake -S . -B build-interactive -G Ninja \
  -DCMAKE_BUILD_TYPE=RelWithDebInfo \
  -DMYPDFVIEWER_ENABLE_INTERACTIVE_TESTS=ON
cmake --build build-interactive
ctest --test-dir build-interactive -L interactive --output-on-failure
```

The option registers the native groups with their current timeouts and serial
execution and labels them `interactive`. The macOS build script uses
`BUILD_TESTING=OFF` and runs no tests, so native coverage always comes from this
explicit build.

## Focus and interruption

Explicitly enabled native tests can interrupt work. They repeatedly activate test
windows and the test application, exercise native menus and modal dialogs, and
move the physical pointer to hover and drag targets. The helper restores the
pointer after pointer tests but does not restore keyboard focus. Display
selection controls where windows and pointer targets are placed, not keyboard
focus. Window levels are unchanged; the reported obstruction is focus stealing.

Run full native coverage on a separate Mac or macOS VM when it must happen
concurrently with other work on the same desktop. A separate GUI environment is
the only complete isolation.

## Display selection

Every native run selects a display before creating test windows. The default is
the configured primary display. List the connected displays and the identifiers
accepted by `id:<display-id>`:

```sh
./build-interactive/adapter_test --list-test-screens
```

Each line reports the identifier, built-in/external status, available geometry,
scale factor, and macOS-reported maximum refresh rate. Select a display with
`MYPDFVIEWER_TEST_SCREEN`:

| Value | Meaning |
| --- | --- |
| `primary` | Default; use the configured primary display. |
| `builtin` | Use the built-in display. |
| `external` | Use the external display; fail if more than one matches. |
| `id:<display-id>` | Use one particular connected display. |

Examples:

```sh
# Built-in at 60 Hz
MYPDFVIEWER_TEST_SCREEN=builtin \
  ctest --test-dir build-interactive -L interactive --output-on-failure

# External display at its configured 120 Hz
MYPDFVIEWER_TEST_SCREEN=external \
  ./build-interactive/adapter_test sustainedScrolling

# A particular display listed above
MYPDFVIEWER_TEST_SCREEN=id:1 \
  ./build-interactive/adapter_test browseLinkCursor
```

An explicitly selected display that is unavailable or ambiguous fails before
test windows open; the harness never silently substitutes another display. It
also fails if the selected display is disconnected during a run rather than
continuing on another monitor. Fixture sizes are retained where they fit. A
fixture whose required geometry does not fit the selected display is skipped
with the required and available sizes in its message, so run cases that request
large fixtures on the external display when the built-in display's available
geometry is smaller. A skipped case does not hide a regression: the same test
runs the fixture at its full size on a display that fits it.

The harness centers each window inside the selected display's available area so
windows and pointer targets stay away from screen corners. Application windows,
standalone fixtures, dialogs, and popup anchors are prepared before their first
presentation.

## Large-document and pixel checks

Some adapter cases need a local large manual and are skipped otherwise. Set
`MYPDFVIEWER_TEST_PDF` to its full path and run on the selected display with no
concurrent build or test process:

```sh
MYPDFVIEWER_TEST_PDF='/absolute/path/to/manual.pdf' \
  ./build-interactive/adapter_test largeDocumentAcceptance largeDocumentLifecycle \
    largeDocumentOpen scrollingPixels fastInvertedScrolling sustainedScrolling
```

`MYPDFVIEWER_CAPTURE_DIR` optionally saves captured frames for inspection. These
variables configure the test harness only; they never select a production scroll
or rendering path. The pixel and performance methodology is documented in
[macOS rendering](../architecture/macos/rendering.md) and
[macOS scrolling](../architecture/macos/scrolling.md).
