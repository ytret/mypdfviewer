# macOS test runs

Test sources live under `tests/`: `unit/` holds the noninteractive suites,
`macos/` the native PDFKit adapter suites, `linux/` the Qt PDF adapter suite, and
`support/` the harness the native suites share. Registration is in
`tests/CMakeLists.txt`.

The macOS build produces two kinds of tests:

- Five noninteractive suites that are safe to run while working:
  `preview_state_machine`, `state_storage`, `navigation_logic`,
  `outline_restoration`, and `settings`. The last two use Qt's offscreen
  widget platform.
- The native PDFKit adapter suite in `adapter_test`. Its CTest groups activate
  application windows, move the physical pointer, and exercise native menus
  and modal dialogs.

The noninteractive suites cover the preview state machine, persisted state,
shared navigation logic, Contents expansion layout, and settings storage,
startup policy, and control binding. Settings tests use unavailable documents
to avoid native PDF windows. The platform suites also cover reading defaults
with real PDFs, duplicate/transfer inheritance, and Settings menu access.
Linux also runs the offscreen Contents test alongside its existing suites.

## Routine tests

Interactive tests are off by default on macOS, so a normal CTest run does not
open windows, change focus, or move the pointer:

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

Configure a separate build directory when native coverage is needed. This keeps
routine CTest runs quiet without rebuilding between configurations:

```sh
cmake -S . -B build-interactive -G Ninja \
  -DCMAKE_BUILD_TYPE=RelWithDebInfo \
  -DMYPDFVIEWER_ENABLE_INTERACTIVE_TESTS=ON
cmake --build build-interactive
ctest --test-dir build-interactive -L interactive --output-on-failure
```

The option registers the existing native groups with their current timeouts and
serial execution, and labels them `interactive`. The macOS release script sets
the option explicitly so release validation keeps the full native coverage.

### Focus and interruption

Explicitly enabled native tests can interrupt work. They repeatedly activate
test windows and the test application, exercise native menus and modal dialogs,
and move the physical pointer to hover and drag targets. The helper restores the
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
an unsuitable display. Run the cases that request large fixtures on the external
display when the built-in display's available geometry is smaller.

The harness centers each window inside the selected display's available area so
windows and pointer targets stay away from screen corners. Application windows,
standalone fixtures, dialogs, and popup anchors are prepared before their first
presentation.
