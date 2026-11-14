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
| `outline_restoration` | Contents expansion layout using Qt's offscreen platform. |
| `settings` | Preference storage, startup policy, and control binding, using unavailable documents so no native PDF window opens. |

On Linux, `linux_adapter` runs offscreen through CTest. It covers metadata,
rendered pixels, selection and clipboard, restoration and resize, invalid
revisions, and reload recovery.

On macOS, `adapter_test` holds the native PDFKit suite. Its CTest groups activate
application windows, move the physical pointer, and exercise native menus and
modal dialogs:

| Group | Focus |
| --- | --- |
| `cursor_first_open` | First-open cursor state. |
| `preview_surface` | Preview host, overlay lifecycle, selection, zoom, handoff. |
| `preview_text_handoff` | Text sharpness across handoff positions and zooms. |
| `adapter_foundation` | Adapter contract, native state, resize, rendering, and readiness. |
| `application_shell` | Opening routes, tabs, windows, menus, About, and file drops. |
| `reading_navigation` | Links, history, Contents following and highlighting, metadata. |
| `appearance_persistence` | Native appearance, restoration, resume ownership, missing files. |
| `settings_integration` | Reading defaults and Settings menu behavior. |
| `file_lifecycle` | Reload transactions, watching, retries, missing files, banner layout. |

The platform suites also cover reading defaults with real PDFs,
duplicate/transfer inheritance, and large-document opt-in checks described in the
platform documents.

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
execution and labels them `interactive`. The macOS release script enables it
explicitly so release validation keeps full native coverage.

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
fixture whose required geometry does not fit the selected display is reported as
an unsuitable display; run cases that request large fixtures on the external
display when the built-in display's available geometry is smaller.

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

Manual acceptance checks are in [release-checklist.md](release-checklist.md).
