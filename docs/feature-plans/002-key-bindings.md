# Configurable key bindings

Status: implemented; shared and macOS checks pass. Linux runtime and the
manual platform checks below remain pending. This plan makes the reader's
shortcuts configurable, adds a Contents-filter shortcut, and moves page
scrolling onto the same binding model. It supersedes the "Contents filter is
click-only" decision in
[001-full-text-search](001-full-text-search.md); that document stays as the
historical record of the full-text-search work.

## Scope

Make the commands a reader actually invokes rebindable from Settings, persist
the overrides, apply them immediately on both platforms, and keep the default
experience identical to today's standard platform conventions.

In scope:

- Every persistent menu and toolbar command, including New Window, Open,
  Settings, Close/Duplicate Tab, Find, Find Next/Previous, zoom, Fit Width/Page,
  Show Contents, Follow Reading, page colors, Go to Page, Back/Forward, tab
  switching, and page navigation.
- Every keyboard action that currently lives in the PDF surface: scroll up,
  down, left, and right, page up/down, and document top/bottom. Those include
  the current arrow keys and the native macOS Page Up/Down/Home/End/Space
  handling.
- A new **Filter Contents** command that shows the Contents sidebar, focuses
  its filter field, and selects the existing text. This is the "find in the
  table of contents" action requested for the plan.
- A Settings page with one editor per command, filtering, Clear, Reset, and
  Reset All, plus conflict feedback.
- Additive persistence in `settings-v1.json`; the schema version does not
  change.
- Conflict detection across platform defaults, overrides, aliases, and reserved
  context keys.
- Tests for the shared model, the Settings UI, Linux key delivery, and native
  macOS key and menu delivery; documentation updates listed at the end.

Out of scope:

- Multi-chord sequences (for example `Ctrl+K Ctrl+C`), Vim-style modal
  bindings, and per-document or per-tab bindings.
- Import/export, portable profiles, and sharing bindings between machines.
- Rebinding mouse gestures, the context menus, or menu structure.
- Quit, About, Select Tab 1–9, and dynamic Window-menu entries.
- Text-editing keys inside fields, dialogs, and the tab bar.
- A command palette or a menu item that opens Settings on the Shortcuts page.

## Settled decisions

| Decision | Result |
| --- | --- |
| Configurable set | 40 persistent commands: all menu/toolbar commands plus the 8 page-scrolling commands |
| Excluded | Quit, About, Select Tab 1–9, dynamic Window-menu entries, context menus, and text editing |
| Binding model | One primary sequence per command; an empty sequence means unbound |
| Aliases | Fixed secondary sequences that exist only while the command uses its platform default |
| Scopes | Application, Window, and Document focus |
| Document execution | The adapter matches and executes page keys; the shell only supplies the resolved table |
| Filter Contents | New Edit-menu command, default `Ctrl+Alt+F` on Linux and `Cmd+Option+F` on macOS |
| Persistence | Add a `keyBindings` object to the existing schema-1 `settings-v1.json`; no schema bump |
| Stored values | Overrides only, as Qt portable text; `""` means explicitly unbound; a missing entry means the default |
| Defaults | A shared command catalog resolves Qt standard keys once at startup |
| Conflict rule | Sequences are unique across all scopes, aliases, and fixed shortcuts |
| Invalid edits | Rejected with the conflicting command named; the previous binding stays |
| Invalid file | Structural invalidity follows the existing preserve-and-disable rule |
| Hand-edited conflicts | Deterministic fallback with a visible warning; startup does not rewrite the file |
| Editing UI | Settings → Shortcuts, filterable, one `QKeySequenceEdit` per command |
| Reset | Per command and all commands; reset removes the override instead of copying the default |
| Applying | Immediate to every open window, tab, and document view; no restart |
| macOS input | `MacPdfView::routeInput` matches the document table; unmatched keys pass through |
| Linux input | The scroll area's event filter matches the table; whitelisted keys are consumed even when unbound |
| Linux behavior change | Home/End and Space/Shift+Space paging start working; arrow behavior is unchanged |
| Multi-window | Bindings are application-wide; every window and tab is updated |
| Multi-chord | Not supported; the editor captures one chord and the file rejects longer sequences |
| Unknown command IDs | Ignored with a warning and dropped from the in-memory overrides |
| Command IDs | Stable dot-separated strings stored in JSON; they are part of the settings contract |

## UX behavior

### Defaults

The defaults remain the standard platform conventions. `Ctrl` below means the
Command key on macOS; `Alt` means Option. The Settings page and menus display
native glyphs, so macOS shows `⌘F`, not `Ctrl+F`.

The tables also list fixed keys so the complete key map is visible in one place.
"Configurable" is the property of the command, not of individual sequences.

#### Application and File

| Command | ID | Scope | Linux default | macOS default |
| --- | --- | --- | --- | --- |
| New Window | `app.newWindow` | Application | `Ctrl+N` | `Cmd+N` |
| Open… | `app.open` | Application | `Ctrl+O` | `Cmd+O` |
| Settings… | `app.settings` | Application | `Ctrl+,` | `Cmd+,` |
| Duplicate Tab | `file.duplicateTab` | Window | `Ctrl+Shift+D` | `Cmd+Shift+D` |
| Close Tab | `file.closeTab` | Window | `Ctrl+W` | `Cmd+W` |
| Close Window | `file.closeWindow` | Window | `Ctrl+Shift+W` | `Cmd+Shift+W` |
| Retry Opening PDF | `file.retryOpen` | Window | none | none |

#### Edit and Window

| Command | ID | Scope | Linux default | macOS default |
| --- | --- | --- | --- | --- |
| Copy | `edit.copy` | Window | `Ctrl+C` | `Cmd+C` |
| Find… | `edit.find` | Window | `Ctrl+F` | `Cmd+F` |
| Find Next | `edit.findNext` | Window | `F3` | `Cmd+G` |
| Find Previous | `edit.findPrevious` | Window | `Shift+F3` | `Cmd+Shift+G` |
| Filter Contents | `edit.filterContents` | Window | `Ctrl+Alt+F` | `Cmd+Option+F` |
| Select Next Tab | `window.nextTab` | Window | `Ctrl+Shift+]` or `Ctrl+Tab` | `Cmd+Shift+]` or `Control+Tab` |
| Select Previous Tab | `window.previousTab` | Window | `Ctrl+Shift+[` or `Ctrl+Shift+Tab` | `Cmd+Shift+[` or `Control+Shift+Tab` |

The tab-control aliases are expressed as `Meta+Tab` and `Meta+Shift+Tab` in Qt
terms on macOS because Qt maps the physical Control key to `MetaModifier`.
They intentionally do not use Command+Tab, which the system owns.

#### View and Go

| Command | ID | Scope | Linux default | macOS default |
| --- | --- | --- | --- | --- |
| Browse | `view.browseTool` | Window | none | none |
| Select Text | `view.selectTextTool` | Window | none | none |
| Zoom In | `view.zoomIn` | Window | `Ctrl++` or `Ctrl+=` | `Cmd++` or `Cmd+=` |
| Zoom Out | `view.zoomOut` | Window | `Ctrl+-` | `Cmd+-` |
| Actual Size | `view.actualSize` | Window | `Ctrl+0` | `Cmd+0` |
| Fit Width | `view.fitWidth` | Window | none | none |
| Fit Page | `view.fitPage` | Window | none | none |
| Show Contents | `view.toggleContents` | Window | `Ctrl+Shift+L` | `Cmd+Shift+L` |
| Follow Reading in Contents | `view.followReading` | Window | `Ctrl+Shift+F` | `Cmd+Shift+F` |
| Invert Colors | `view.invertColors` | Window | `Ctrl+I` | `Cmd+I` |
| Page Colors: Follow System | `view.colorsSystem` | Window | none | none |
| Page Colors: Normal | `view.colorsNormal` | Window | none | none |
| Page Colors: Inverted | `view.colorsInverted` | Window | none | none |
| Back | `go.back` | Window | `Ctrl+Alt+Left` | `Cmd+Option+Left` |
| Forward | `go.forward` | Window | `Ctrl+Alt+Right` | `Cmd+Option+Right` |
| Previous Page | `go.previousPage` | Window | none | none |
| Next Page | `go.nextPage` | Window | none | none |
| Go to Page… | `go.goToPage` | Window | `Ctrl+L` | `Cmd+L` |

The Back/Forward defaults deliberately keep the existing
`Ctrl/Cmd+Alt/Option` shape. The AppKit punctuation conflict with
`Cmd+Shift+[` and `Cmd+Shift+]` is why tab switching and history do not share
plain bracket chords.

#### Page scrolling

These commands have no menu items. They are active only while the PDF page has
keyboard focus, which is what lets plain arrows scroll the page without stealing
arrows from the page entry, the find bar, the Contents filter, or the Contents
tree.

| Command | ID | Default | Alias |
| --- | --- | --- | --- |
| Scroll Up | `document.scrollUp` | `Up` | none |
| Scroll Down | `document.scrollDown` | `Down` | none |
| Scroll Left | `document.scrollLeft` | `Left` | none |
| Scroll Right | `document.scrollRight` | `Right` | none |
| Scroll Page Up | `document.scrollPageUp` | `PageUp` | `Shift+Space` |
| Scroll Page Down | `document.scrollPageDown` | `PageDown` | `Space` |
| Scroll to Top | `document.scrollTop` | `Home` | none |
| Scroll to Bottom | `document.scrollBottom` | `End` | none |

Line scrolling keeps the existing 40-pixel step. Page scrolling keeps each
adapter's existing amount: 90% of the viewport height on macOS and the scroll
area's page step on Linux. Home/End go to the start and end of the document.
Horizontal scrolling clamps at the page edges exactly as it does today.

Aliases are part of the default binding only. If the reader rebinds or clears a
command, its aliases stop working; Reset restores them. This avoids the "I
rebound it but the old key still works" surprise and makes Clear mean clear.

#### Fixed keys

| Command or behavior | Keys | Why not configurable |
| --- | --- | --- |
| Quit | `QKeySequence::Quit` (`Cmd+Q` / `Ctrl+Q`) | Platform role and an application-lifetime action |
| About | none | AppKit role-managed dialog |
| Select Tab 1–9 | `Cmd+1`…`Cmd+9` / `Ctrl+1`…`Ctrl+9` | One nine-command family, not nine independent bindings |
| Escape / Return / Enter / Tab / Backtab | contextual | Focus traversal, dialog acceptance, find-bar and Contents cancellation |
| Close Settings | `QKeySequence::Close` in the Settings window | Dialog-level behavior, outside the reader command model |
| Cut, Paste, Select All, Undo, Redo | platform standard | Text fields and native controls own their editing behavior |
| Copy | platform standard | Reserved for `edit.copy`, which is the one editing action the reader also implements for text fields |
| Delete / Backspace | platform standard | Text editing |

The Window menu's "Move Tab to New Window", "Move Tab to Window", window list,
and tab context menus are rebuilt on demand. They have no persistent `QAction`,
so they are neither listed nor bindable in this version.

### Rebinding

The Settings window gains a **Shortcuts** page next to the existing General
page:

- A filter field above the list matches command titles and group names.
- Commands are grouped by menu area: Application, File, Edit, View, Go, Window,
  and Page Scrolling. The Page Scrolling group explains that its keys apply
  only while the page has focus.
- Each row shows the command title, a `QKeySequenceEdit`, and a Reset button.
  The editor's tooltip shows the default and any aliases, for example
  `Default: Cmd+F`.
- Clicking the editor and pressing a combination records it. The editor is
  limited to one chord.
- Clear is available from the shortcut field's context menu and by pressing
  Backspace/Delete while recording; an empty capture does not commit by itself.
- Reset restores the command's platform default and aliases. Reset All asks for
  confirmation and clears every override.
- A command that has no default shows "Unassigned" until the reader records a
  sequence.
- A status line above the footer reports the result of the last edit:
  confirmation, an unknown command warning loaded from the settings file, or a
  conflict/reserved-key error naming the other command.
- General preferences continue to save immediately, and the existing
  `settingsError`/Retry row remains the place for write failures.

The shortcuts page has its own scroll area and does not resize the Settings
window to the height of all commands. The window keeps a stable, modest size
when the page is opened.

### Scopes and focus rules

**Application** commands exist in the fallback menu and in every reader menu.
They work when no reader window is open. On macOS the active native menu bar
supplies the key equivalent; on Linux a reader window must be active.

**Window** commands exist in reader menus and toolbars. They fire while the
window is active, within the normal Qt/AppKit shortcut rules. On macOS, native
menu key equivalents also fire while PDFKit owns the first responder, which is
why menu actions keep working when the page has focus.

**Document** commands are not `QAction`s and are not in any menu. The adapter
matches them only while the PDF surface owns keyboard focus:

- macOS: `MacPdfView::routeInput` sees the native key event and checks that the
  first responder is inside the PDF host.
- Linux: the scroll area receives the key event; the view's event filter sees
  it before `QAbstractScrollArea` does.

No document command is handled while the page entry, zoom field, find query,
find bar, Contents filter, or Contents tree has focus. On both platforms the
adapter still reads the table and consumes whitelisted keys; focus is what
selects the path, not a global shortcut registration. This is the reason the
scrolling commands cannot be ordinary window shortcuts: a window-scoped `Down`
shortcut would fire while a text field has focus, and on macOS a bare menu key
equivalent would intercept typing.

### Conflicts and validation

A sequence must identify exactly one behavior. Validation happens in two
places: when an edit is committed and when settings are loaded. The UI result
is advisory; the controller revalidates before accepting an edit.

For window and application commands:

- A sequence must have exactly one chord and must not be empty when set.
- F1–F12 are allowed with any modifiers.
- Other keys must include Control or Meta (Command/Control on macOS, Ctrl or
  Super on Linux). Alt/Option alone is not enough, because AppKit menu key
  equivalents would steal Option+letter and Option+arrow input from text
  fields. Shift alone is never enough.
- Escape, Return, Enter, Tab, and Backtab are reserved with or without
  modifiers.
- Delete/Backspace and the standard text-editing sequences are reserved, with
  the single exception that `edit.copy` may use the platform Copy sequence.
- The new sequence may not equal any effective sequence of another command,
  including that command's aliases while it is at its default, or any fixed
  shortcut.
- On macOS the Settings command keeps its `PreferencesRole`. Manual
  verification must confirm that AppKit displays and dispatches the rebound
  key equivalent; if it does not, Settings stays fixed and the other commands
  remain configurable.

For document commands:

- The base key must be an arrow, Page Up, Page Down, Home, End, Space, or
  F1–F12.
- Any combination of Shift, Control, Alt, and Meta is allowed with those keys.
  Printable characters and editing/navigation keys outside the whitelist are
  rejected.
- The same uniqueness rule applies across all scopes. A document key cannot
  take a menu shortcut, and a menu command cannot take a page key while the
  page command uses it.

Aliases are fixed catalog data and are not edited. They participate in
conflict detection while their command is at its default. Customizing a command
removes its aliases, which can free their sequences for another command.

Examples:

- With Zoom In at its default, `Ctrl+=` is unavailable because it is Zoom In's
  alias. After Zoom In is rebound to `Ctrl+Alt+Plus`, `Ctrl+=` becomes free.
- Clearing Find frees `Ctrl+F`. Another command may then use it; the Find menu
  item still works and opens the find bar.
- Assigning `Ctrl+Alt+F` (Filter Contents) to Find Next while Filter Contents
  still owns it is rejected and names "Filter Contents".
- Swapping two bindings works in three steps (move one to a temporary free key,
  move the second, then move the first), or directly when both overrides are
  applied together by loading settings. This is an intentional consequence of
  validating against effective bindings rather than reserved defaults.

### Loading and reset behavior

Overrides are applied as a set, not one by one:

1. Start with the platform defaults and their aliases.
2. Replace each overridden command's sequences with its override only; an
   empty override replaces them with nothing. This frees the command's old
   default and aliases for the rest of the resolution.
3. If the resulting effective set has duplicates, reject overrides in catalog
   order, restore the rejected command's default and aliases when they are
   free, and otherwise leave it unbound. Never silently change a command that
   was using its default. Emit one warning per rejected override naming the
   conflicting command.
4. Build the document table from the final effective sequences.

Defaults must be conflict-free; a unit test enforces that invariant. A future
Qt or desktop-theme change that makes two standard keys collide is a defect,
not a supported configuration, but resolution still falls back deterministically
and warns.

An edit is accepted when the provisional effective set (the edited command
replaced by the candidate, with its aliases dropped) is valid. Reset removes
the override; if the sequence equals the default, no override is stored.
Clearing a command with a non-empty default stores the empty string, because
"unbound" must survive a restart and differ from "not customized". Clearing a
command with no default stores nothing.

### Filter Contents

**Filter Contents** is an Edit-menu command after Find Previous:

- Default `Ctrl+Alt+F` on Linux and `Cmd+Option+F` on macOS.
- Enabled whenever the active tab has a loaded document.
- Shows the Contents sidebar if it is hidden.
- Focuses the filter field through `PdfView::focusControl()` so the native
  first responder is handed back correctly on macOS.
- Selects the existing filter text rather than replacing it.
- Does not change the filter, the selection, or the reading position.
- If the PDF has no outline, the sidebar still opens and shows the existing
  empty-state message.

The existing Escape behavior is unchanged: Escape in the filter clears it and
does not close the window; Escape in the find bar closes the find bar.

### Behavior changes

- Linux gains Home/End and Space/Shift+Space page scrolling. Today those keys
  fall through to `QAbstractScrollArea` (or do nothing). The new table makes
  them explicit and matches macOS.
- Linux horizontal line scrolling uses the same 40-pixel step as vertical
  scrolling; the horizontal scrollbar currently has no explicit single step.
- On macOS, Option-modified keys no longer page the document. The current code
  rejects Command and Control but not Option, so Option+Space pages down today.
  Exact modifier matching fixes that.
- Menu ordering in Edit becomes Find…, Find Next, Find Previous, Filter
  Contents, separator, Copy, separator, Settings….
- No default sequence changes. Existing users keep their current keys until
  they edit a command.

## Architecture

### Overview

```
CommandCatalog ──────────────┐
  specs, defaults, aliases   │
                             ▼
AppSettings.keyBindings ──► KeyBindings ──► QAction shortcuts (menus/toolbars)
  overrides (JSON)            │
                              ├──► SettingsWindow / KeyBindingEditor
                              │
                              └──► document table ──► PdfView
                                                        ├─ MacPdfView::routeInput
                                                        └─ LinuxPdfView eventFilter
```

The catalog is the single source of truth for command identity, scope,
platform defaults, aliases, and whether a command is listed in Settings. The
resolved `KeyBindings` value is the only thing the shell and adapters consume.

### Shared key types

Add `src/input/document_keys.{h,cpp}` to the `pdf_adapter` target:

```cpp
enum class DocumentCommand {
    ScrollUp, ScrollDown, ScrollLeft, ScrollRight,
    ScrollPageUp, ScrollPageDown, ScrollTop, ScrollBottom,
};

struct DocumentKeyBinding {
    Qt::Key key;
    Qt::KeyboardModifiers modifiers;
    DocumentCommand command;
};

struct DocumentCommandInfo {
    DocumentCommand command;
    QString id;
    QString title;
    QKeySequence primary;
    QList<QKeySequence> aliases;
};

const QVector<DocumentCommandInfo> &documentCommandInfos();
QVector<DocumentKeyBinding> defaultDocumentBindings();
```

The vector is small (8 entries) and is scanned linearly on each key event. The
types use `Qt::Key` plus modifiers rather than `QKeySequence` for matching so
the adapters do not need to reimplement Qt's sequence matching. The shell
converts effective sequences to this table once per settings change.

`PdfView` gains one non-pure virtual:

```cpp
virtual void setDocumentKeyBindings(const QVector<DocumentKeyBinding> &) {}
```

The default is inert. Both platform views override it.

### Command catalog

Add `src/app/command_catalog.{h,cpp}` to `reader_shell`:

```cpp
enum class CommandScope { Application, Window, Document };

struct CommandSpec {
    QString id;
    QString title;
    QString category;             // "File", "Edit", "Page Scrolling", ...
    CommandScope scope;
    QKeySequence defaultPrimary;
    QList<QKeySequence> aliases;
    std::optional<DocumentCommand> documentCommand;
    bool configurable = true;
};

const QVector<CommandSpec> &commandSpecs();
const CommandSpec *commandSpec(const QString &id);
QKeySequence defaultSettingsShortcut();
```

- The vector is built lazily on first use. It must not be constructed during
  static initialization, because Qt standard-key resolution needs the
  application and platform theme.
- Catalog order is the menu order above and is used for deterministic
  resolution when defaults or hand-edited overrides conflict.
- Platform defaults use `QKeySequence(QKeySequence::New)`, `Find`, `Close`,
  etc. The platform-specific exceptions are explicit: Find Next/Previous use
  `F3`/`Shift+F3` on Linux and the standard `Cmd+G`/`Cmd+Shift+G` on macOS.
- The document entries are built from `documentCommandInfos()` so the
  scrolling defaults and the Settings list cannot drift from the adapter
  defaults.
- `defaultSettingsShortcut()` moves the existing
  `ApplicationController::settingsShortcut()` logic into the catalog. The
  controller method remains as a thin wrapper for tests and for the existing
  fallback menu.
- Commands with `configurable == false` are not in the Settings list, but the
  resolver still needs fixed sequences for conflict detection. Quit and Select
  Tab 1–9 are represented here; About and editing keys are handled by the
  reserved-sequence predicate.

`ApplicationController::bindAction(QAction *action, const QString &commandId)`
is the only place that sets a configurable action's shortcut.

### Resolution and validation

Add `src/state/key_bindings.{h,cpp}` to `reader_shell`:

```cpp
enum class BindingCheck { Accepted, Unsupported, Reserved, Conflict };

struct BindingValidation {
    BindingCheck check = BindingCheck::Accepted;
    QString conflictId;
    QString message;
};

class KeyBindings final {
  public:
    static KeyBindings resolve(
        const QMap<QString, QKeySequence> &overrides,
        QStringList &warnings);

    QList<QKeySequence> sequences(const QString &id) const;
    QKeySequence primary(const QString &id) const;
    QKeySequence defaultPrimary(const QString &id) const;
    bool isCustomized(const QString &id) const;
    BindingValidation validate(const QString &id,
                               const QKeySequence &candidate) const;
    QVector<DocumentKeyBinding> documentBindings() const;
};
```

`AppSettings` gains one field at the end, so existing aggregate initializers
continue to compile:

```cpp
// Stored overrides only. A missing key means the platform default; an empty
// sequence means explicitly unbound.
QMap<QString, QKeySequence> keyBindings;
```

`SettingsStore::encode()` always writes the object; `decode()` accepts a
missing object (older files) and rejects a present value that is not an object
or whose values are not strings. Structural invalidity follows the existing
policy: defaults, a warning, writes disabled for the run, file preserved.

Resolution uses portable text only at the storage boundary. In memory,
`QKeySequence` equality is used for conflicts. A value such as
`"Ctrl+K, Ctrl+C"` has two chords and is structurally invalid. Portable values
parse identically on both platforms: `Ctrl` is Command on macOS and `Meta` is
the physical Control key.

Validation messages use `QKeySequence::NativeText` for display and the
conflicting command's catalog title. Examples:

- `"⌘F" is already used by "Find…".`
- `"J" cannot be used for a menu command. Use Command, Control, or a function key.`
- `"⌘F" is reserved for text editing.`
- `"G" cannot be used for page scrolling. Use an arrow, Page Up/Down, Home, End, Space, or a function key.`

### Persistence

`settings-v1.json` gains one additive member:

```json
{
  "schema": 1,
  "reopenSession": true,
  "restoreReadingState": true,
  "zoom": 0,
  "customZoomPercent": 100,
  "pageColors": 0,
  "showContents": true,
  "followReading": true,
  "highlightReading": true,
  "keyBindings": {
    "edit.find": "Ctrl+Alt+J",
    "edit.findNext": "",
    "view.zoomIn": "Ctrl+Alt+Plus",
    "window.nextTab": "Ctrl+Alt+Tab"
  }
}
```

- Only overrides are stored. Defaults are not copied into the file, so a future
  default change applies to users who never customized that command.
- Values use `QKeySequence::PortableText`, not the native display text.
- `""` is the empty string, not JSON null. An empty string explicitly unbinds.
- Unknown IDs and IDs that are not configurable are dropped from the in-memory
  map with a warning. The next successful settings write removes them.
- Overrides equal to the current default are dropped during loading, also with
  no user-visible effect.
- Rejected conflicting overrides are dropped from the in-memory map with a
  warning. Startup does not write the file; the next preference change saves
  the normalized map.
- No schema bump: an older build ignores the unknown member and drops it if it
  writes settings, so a downgrade loses custom bindings and keeps working.
  Bumping to schema 2 would make older builds refuse the entire file and
  disable saving, which is worse.

The `AppSettings::operator==` default comparison covers the new map. The
Settings window's general `update` lambda must start from
`application.settings()` rather than constructing a fresh `AppSettings`, or a
general preference change would erase the bindings. The plan's tests include
that exact regression.

### Controller and shell wiring

`ApplicationController` owns the resolved bindings:

```cpp
void bindAction(QAction *action, const QString &commandId);
BindingValidation setKeyBinding(const QString &id,
                                const QKeySequence &sequence);
void resetKeyBinding(const QString &id);
void resetAllKeyBindings();
const KeyBindings &keyBindings() const;
QStringList keyBindingWarnings() const;
```

- `bindAction` records a `QPointer<QAction>` and applies
  `keyBindings_.sequences(id)` with `QAction::setShortcuts`. The first sequence
  is the primary; the rest are aliases. The menu therefore shows the primary,
  and aliases still work without a second menu row.
- If the sequence list is empty, the action gets an empty shortcut.
- Re-applying never disables an action; enablement stays in `refreshControls`.
- The tracked action list is also pruned of null pointers. This covers
  windows, menus, and the tab bar being destroyed.
- `setKeyBinding` validates against the current effective set, then stores the
  override (or `""`), re-resolves, re-applies every tracked action, updates all
  tabs' document tables, saves, and emits `settingsChanged`.
- `resetKeyBinding` and `resetAllKeyBindings` use the same apply path. Reset all
  is available to the UI; tests call it directly.
- `updateSettings` keeps the existing behavior for general preferences and
  additionally detects a changed `keyBindings` map, re-resolves and re-applies
  it. This makes programmatic updates and the Settings window share one path.
- `startPersistence` re-resolves after reading the file and before any restored
  windows are created, so the default/fallback menu and all restored readers
  start with the stored bindings.
- A settings write failure keeps the new bindings active in memory and shows
  the existing save error/Retry UI. It does not roll the key map back.

`MainWindow` replaces every hardcoded `setShortcut`/`setShortcuts` call for a
configurable command with `application_.bindAction(action, id)`:

- File: New Window, Open, Duplicate Tab, Close Tab, Close Window, Retry,
  Quit (fixed, no binding).
- Edit: Copy, Find, Find Next, Find Previous, Filter Contents, Settings (via
  `addSettingsAction`).
- View: Browse, Select Text, Zoom In, Zoom Out, Actual Size, Fit Width, Fit
  Page, Show Contents, Follow Reading, Invert Colors, the three Page Colors
  actions.
- Go: Back, Forward, Previous Page, Next Page, Go to Page.
- Window: Select Next/Previous Tab. Select Tab 1–9 stay fixed.
- The toolbar reuses the same action instances where it already does, so one
  binding updates both the menu and the toolbar.

`ApplicationController` calls `bindAction` for the fallback menu's New Window,
Open, and Settings actions. `addSettingsAction` returns the created action (or
binds it internally) so both the fallback and every reader Edit menu get the
same command.

A new `filterContents_` member action is added after Find Previous and wired to
`TabController::focusOutlineSearch()`. `refreshControls` enables it whenever a
document is loaded. `focusOutlineSearch` already shows the sidebar, focuses the
filter through the adapter, and selects its text; no new focus path is needed.

New tabs get the current table in their constructor:

```cpp
TabController(DocumentHandle document, DocumentRegistry &registry,
              TabId id = QUuid::createUuid(),
              bool highlightCurrentSection = true,
              QVector<DocumentKeyBinding> bindings = defaultDocumentBindings());
```

`ApplicationController::createTab` passes `keyBindings_.documentBindings()`.
`TabController::setDocumentKeyBindings` stores the table and forwards it to an
already-created view. Direct `TabController` construction in tests keeps using
the default table, so existing adapter tests still exercise arrow scrolling.

### Document key path

The adapter is the right place to execute page commands:

- Focus lives in the native view. Returning the event to the shell would
  require synthesizing a second event and restoring the first responder.
- Scroll amounts, clamping, previews, scroll sessions, and scrollbar updates
  are adapter state.
- The shell must not register plain arrows as window shortcuts.

The table is resolved once per change, not per event. Matching is exact on key
and modifiers after removing `Qt::KeypadModifier` on Linux and the
function/caps/numpad flags on macOS. A key that is in the document whitelist but
is unbound is consumed, so it cannot fall through to a stale default handler.
Other keys are left alone.

### Settings page

Add `src/ui/key_binding_editor.{h,cpp}` and use it from `SettingsWindow`:

- `KeyBindingEditor` renders the catalog rows grouped in a scroll area, filters
  by title/group, and owns the `QKeySequenceEdit` widgets.
- Signals: `bindingEdited(id, sequence)`, `bindingCleared(id)`,
  `resetRequested(id)`, `resetAllRequested()`.
- `SettingsWindow` connects those to `ApplicationController`. On rejection it
  restores the editor's previous sequence and shows the validation message; it
  does not call `updateSettings`.
- `SettingsWindow` refreshes the editors from `ApplicationController` on
  `settingsChanged`, with `QSignalBlocker` and without touching an editor that
  currently has focus.
- General preferences use the existing `AppSettings` copy; the new bindings
  field is preserved.
- The Shortcuts page warnings come from `keyBindingWarnings()`; the existing
  `settingsError` label stays for store read/write failures.

Object names for tests: `shortcutFilter`, `shortcutList` (the scroll content),
`shortcut_<id>` for each editor, `shortcutReset_<id>`, `resetAllShortcuts`,
`shortcutError`, `shortcutWarnings`.

## macOS implementation

### Native document keys

`MacPdfView` gains `QVector<DocumentKeyBinding> keyBindings_`, initialized to
`defaultDocumentBindings()`, and overrides `setDocumentKeyBindings`.

In `routeInput`, replace the hardcoded `event.keyCode` switch in the
`NSEventTypeKeyDown` branch with:

1. Keep the existing ready/geometry/visible/window checks and the
   `previewZoomPending_` finish-first behavior.
2. Keep requiring the first responder to be a descendant of the PDF host.
3. Translate the event to `(Qt::Key, Qt::KeyboardModifiers)` with a helper in
   `pdf_support.h`. The whitelist needs:
   - key codes 123–126 for Left/Right/Down/Up,
   - 116/121 for Page Up/Down,
   - 115/119 for Home/End,
   - 49 for Space,
   - the F1–F12 key codes,
   - the existing `modifiers(NSEventModifierFlags)` mapping (Command →
     `ControlModifier`, Control → `MetaModifier`, Option → `AltModifier`).
   The Function (Fn), caps-lock, and numeric-pad flags stay ignored.
4. Scan `keyBindings_` for an exact key+modifier match. On a match, execute the
   command with the existing constants (`40`, `viewport().height * .9`) and the
   existing `beginInput()`, `setLogicalOffset(geometry_->clamp(...))`, and
   `overlayMoved()` calls, then return true.
5. If nothing matches, return false. Do not reject Command/Control early
   anymore: matching happens first, and unmatched modified events still reach
   AppKit and PDFKit.

The removal of the early Command/Control rejection is required so a user can
bind a page command to `Cmd+Down`, but it must not consume `Cmd+C`, `Cmd+F`, or
other menu events that do not exactly match a document binding.

The existing `ReadOnlyPDFView`/local-monitor plumbing and the
`NSEventMaskKeyDown` monitor stay unchanged. Key repeat continues to produce
one scroll execution per repeated event. Space/Shift+Space map to the page
commands through the table rather than through a special case.

### Native menu shortcuts

Menu actions are updated through `QAction::setShortcuts` by the controller, so
`NSMenuItem` key equivalents follow automatically. The existing responder
handoff in `pdf_view.mm` remains the mechanism that installs the reader's menu
bar while PDFKit holds focus. No adapter change is needed for menu commands.

The native suite must prove that a rebound menu shortcut fires while the page
is the first responder. It must also prove that the default `Cmd+F` still opens
Find after a different command is rebound, since AppKit may cache menu key
equivalents until the next menu update.

### Preferences role

`ApplicationController::addSettingsAction` keeps `PreferencesRole`. The Settings
item may be displayed in the application menu on macOS, and AppKit may apply
its own conventions. Manual verification must cover rebinding Settings while
the fallback menu is active (no reader windows) and while a reader is active.

## Linux implementation

`LinuxPdfView` gains `QVector<DocumentKeyBinding> keyBindings_`, initialized to
`defaultDocumentBindings()`, and overrides `setDocumentKeyBindings`.

The existing event filter already watches `area_` and `area_->viewport()`.
Add a branch for `object == area_ && event->type() == QEvent::KeyPress` before
the viewport branches:

1. Cast to `QKeyEvent`.
2. Normalize modifiers by removing `Qt::KeypadModifier`.
3. If the key is outside the document whitelist, return false and let
   `QAbstractScrollArea` handle it.
4. If the key is in the whitelist, whether or not it matches a binding, return
   true after executing a match. Consuming unbound keys is what prevents Qt's
   built-in arrow/Page scrolling from bypassing the table.
5. Execute:
   - line commands: change the relevant scrollbar by `singleStep()` (set both
     bars' single step to 40 to match the current vertical step),
   - page commands: by `pageStep()`,
   - top/bottom: `setValue(minimum())` / `setValue(maximum())`.
6. Do not block scrollbar signals; the existing value-changed connection
   updates the viewport and emits `stateChanged`, which persists reading state
   and updates the TOC.

Wheel zoom, pinch, middle-drag, selection, and link handling are untouched.
`focusControl` already moves focus to Qt fields, so no document key is seen
while a field has focus. `focusDocument` already focuses `area_`.

## Compatibility and migration

- `settings-v1.json` stays at schema 1. The new member is optional; a file
  without it loads as all defaults.
- Existing installs keep every current default. Normalizing an override that
  equals the default avoids a spurious "customized" state after an upgrade.
- Command IDs are the persistence contract. Renaming one later requires a
  small ID migration in `SettingsStore` or `KeyBindings`; adding new commands
  is safe.
- Portable text is platform-portable for the common Ctrl/Alt/Shift/Meta forms.
  Platform-specific defaults (F3 versus Cmd+G) are not copied into the file
  unless customized.
- Old builds ignore `keyBindings` and may drop it on their next settings
  write. This is accepted; the alternative (schema 2) disables settings saving
  in old builds.
- Session checkpoints are unchanged; bindings are application preferences, not
  per-tab reading state.

## Extensibility seams

- **More commands:** add a `CommandSpec`, bind its `QAction` in `MainWindow`, or
  add a `DocumentCommand` plus an adapter execution arm. The catalog and
  Settings list pick it up automatically.
- **Multi-chord sequences:** the storage format and `KeyBindings::sequences`
  already hold lists; the missing work is a prefix state machine in the two
  adapters and a multi-chord capture widget. The validator's one-chord rule is
  the single switch to relax.
- **Per-platform overrides:** add a platform key to the JSON object and merge
  before normalization. `KeyBindings` is the only consumer.
- **Presets and import/export:** the override map is a complete, small
  representation. A preset is just a map with a name.
- **Command palette / Vim-like modes:** the catalog supplies IDs, titles, and
  scopes. A mode layer would resolve the same IDs to different sequences.
- **Per-window or per-tab bindings:** out of scope, but `KeyBindings` is a value
  object, so a future owner could hold more than one.

## Testing plan

### Shared and offscreen

New `tests/unit/key_bindings_test.cpp`, target `key_bindings`, registered with
offscreen `QT_QPA_PLATFORM`:

- `catalogDefaults`: unique non-empty IDs, titles, scopes; exactly one spec per
  `DocumentCommand`; every document spec matches `documentCommandInfos`;
  defaults and aliases are conflict-free on the current platform; all default
  sequences pass their own validation; fixed Quit/Select Tab sequences are
  reserved.
- `resolveOverrides`: default fallbacks, empty overrides, alias removal,
  override-equals-default normalization, and unknown/non-configurable IDs
  producing warnings.
- `resolveConflicts`: an override taking another command's default is rejected
  with a warning; two conflicting overrides resolve deterministically; a
  direct swap (`A→B_default`, `B→A_default`) is accepted; a rejected override
  falls back to its default when free and is unbound otherwise.
- `validateWindowKeys`: modifier/F-key rules; reserved Escape/Return/Tab;
  reserved editing keys (Copy is the exception); conflict with a default
  sequence, an alias, and a fixed shortcut; empty/unbind is accepted.
- `validateDocumentKeys`: whitelist, modifier combinations, printable
  rejection, exact keypad normalization, and cross-scope conflicts.
- `documentTable`: only bound document commands are emitted; key/modifier
  conversion is correct; aliases are present only at defaults.

Extend `tests/unit/settings_test.cpp`:

- `keyBindingStorage`: round-trip overrides, `""` unbound, portable text,
  missing `keyBindings` (legacy), non-object/null rejection (the existing
  all-keys loop already covers null), unknown IDs, and normalization.
- `shortcutsPage`: open Settings, capture `Ctrl+Alt+J` in `edit.find`, verify
  the reader's Find action and the fallback action are updated, press the new
  sequence on the window, and verify the old one no longer opens Find.
- `bindingConflict`: attempt a duplicate and a reserved edit; verify the error
  names the other command and the action keeps its previous sequence.
- `bindingReset`: Clear and Reset for one command and Reset All via the
  controller; verify overrides and aliases return.
- `bindingSurvivesGeneralEdit`: change a General preference after customizing
  a binding; verify the binding and the saved JSON survive.
- `bindingSaveError`: make the settings path unwritable, change a binding,
  verify it applies in memory and the existing save error/Retry flow appears.
- `menuActions` keeps asserting that both menus' Settings actions use the
  default sequence.

### Linux

Extend `tests/linux/search_shell_test.cpp`:

- `filterContentsShortcut`: hide the sidebar, press `Ctrl+Alt+F`, verify the
  sidebar is visible, the filter has focus and selected text, typing filters
  the tree, and Escape clears it.
- `reboundFindShortcut`: set Find to `Ctrl+Alt+J`, press it, verify the find
  bar opens; verify `Ctrl+F` no longer does. Reset and verify the default
  returns.
- `documentKeysIgnoreTextFields`: focus the page entry, send Down/Page Down,
  and verify the scroll offset is unchanged; focus the document and verify it
  moves. Use the real Qt PDF adapter.

Extend `tests/linux/linux_adapter_test.cpp`:

- `documentKeys`: defaults move 40 px for arrows, a page for Page Up/Down,
  top/bottom for Home/End, and Space/Shift+Space page down/up.
- `customDocumentKeys`: apply a table with `scrollDown` on `F5` and no arrows;
  verify Down does nothing (consumed), F5 scrolls, and horizontal keys clamp.
- `unboundDocumentKeys`: empty table; whitelisted keys are consumed and the
  scroll position does not move.

The Linux tests run offscreen through CTest; they use the existing PDF fixture
and do not add interactive requirements.

### macOS

Extend the interactive adapter suite:

- `adapter_cursor_test.mm::keyboard` (or a new `documentKeys` case): default
  arrows/page/home/end/space behavior via `sendKey`/key codes; custom table
  with `Down` unbound and `F5` bound; verify no fallback scrolling and that
  unmatched `Cmd+C` still copies.
- `adapter_window_test.mm::customMenuShortcutWithNativeFocus`: with the PDF
  first responder, send the rebound Find/Close Tab key through
  `performKeyEquivalent`/`sendKey` and verify the action; verify the old key
  does nothing; verify the native File/Edit menu titles and key equivalents
  update.
- `adapter_window_test.mm::fallbackMenuShortcuts`: rebind Settings with no
  reader window, verify the fallback menu dispatches the new key and not the
  old one.
- `adapter_scrolling_test.mm`: keep the existing key-code 125 test; add a
  case where the view's table is replaced and the old key no longer scrolls.
- Extend `tests/support/adapter_fixture.mm` with a key-code helper if tests
  need F-keys or modifier flags that `sendKey` does not cover. Keep the
  existing `sendKey` call sites working.

Interactive suites remain opt-in with
`-DMYPDFVIEWER_ENABLE_INTERACTIVE_TESTS=ON` and must not be run in a normal
`ctest` pass; they activate windows and steal focus.

### Manual checks

- macOS: rebind Find, Zoom In, Close Tab, and Settings; verify the native menu
  shows the new key equivalent and dispatches it while PDFKit has focus, while
  the find field has focus, and with no reader windows (fallback menu).
- macOS: verify `Cmd+,` still opens Settings after the Preferences role moves
  the item, and that rebinding it does not leave a stale native key equivalent.
- macOS: verify page keys scroll with the page focused and do nothing while the
  page entry/filter has focus; verify typing, copy, paste, and select-all in
  fields are unaffected.
- macOS: verify Option+Space no longer pages, and Fn/Home/End work on a laptop
  keyboard.
- Linux Wayland and X11: verify `Ctrl+Alt+F` reaches the app when the desktop
  does not reserve it, rebindings apply immediately, and Home/End/Space page as
  specified. Note window-manager grabs (workspace switching for
  `Ctrl+Alt+Left/Right`) cannot be detected or fixed by the app.
- Both: two windows open, change a binding in Settings, verify both windows and
  their menus update; close/reopen Settings; restart and verify persistence;
  corrupt `settings-v1.json` and verify the preserve-and-disable warning.
- Accessibility: tab through the Shortcuts page, confirm every editor has an
  accessible name that includes the command title and that the filter and
  Reset All are keyboard reachable.

### Verification commands

```sh
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build build
ctest --test-dir build --output-on-failure
```

Focused shared suites:

```sh
./build/key_bindings_test
./build/settings_test
```

Interactive macOS build:

```sh
cmake -S . -B build-interactive -G Ninja \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DMYPDFVIEWER_ENABLE_INTERACTIVE_TESTS=ON
cmake --build build-interactive
./build-interactive/adapter_test customMenuShortcutWithNativeFocus \
    fallbackMenuShortcuts documentKeys
```

## Documentation updates

- `docs/product/scope.md`: key bindings are configurable within standard
  platform conventions; Vim-style bindings remain out of scope; mention the
  Settings page and the new Contents-filter command.
- `docs/architecture/shell.md`: the command catalog, scopes, conflict rules,
  `bindAction`, Filter Contents, the Shortcuts page, and the updated command
  table. Replace the fixed shortcut table with "default; configurable".
- `docs/architecture/navigation.md`: the Contents filter shortcut, the
  distinction between document-focus scrolling and window commands, and the
  Linux Home/End/Space behavior. Replace "Contents has no Find shortcut" with
  the new command.
- `docs/architecture/persistence.md`: the `keyBindings` object, override-only
  storage, empty-string unbinding, normalization, conflict fallback, unknown
  IDs, and the settings table row for keyboard shortcuts.
- `docs/architecture/overview.md`: `command_catalog`, `key_bindings`, and the
  `document_keys` types in the component map.
- `docs/architecture/macos/adapter.md`: the native key table, the removed
  Command/Control early rejection, exact modifier matching, menu key
  equivalents after rebinding, and the responder-handoff interaction.
- `docs/architecture/linux/adapter.md`: the scroll-area key filter, consumed
  whitelist keys, Home/End/Space, and the 40-pixel horizontal step.
- `docs/guides/testing.md`: `key_bindings`, the expanded `settings` and Linux
  suites, and the new interactive macOS cases.
- `docs/CHANGELOG.md`: a feature entry for configurable shortcuts and Filter
  Contents, including the Linux key behavior change.
- `docs/feature-plans/001-full-text-search.md` stays unchanged as the
  historical plan; the new plan records the supersession.

## Files to add or change

| Area | Files |
| --- | --- |
| New shared types | `src/input/document_keys.h`, `src/input/document_keys.cpp` |
| New catalog | `src/app/command_catalog.h`, `src/app/command_catalog.cpp` |
| New resolution | `src/state/key_bindings.h`, `src/state/key_bindings.cpp` |
| New Settings widget | `src/ui/key_binding_editor.h`, `src/ui/key_binding_editor.cpp` |
| Settings schema | `src/state/app_settings.h`, `src/state/settings_store.cpp` |
| Adapter interface | `src/pdf_view.h` |
| Controller | `src/app/application_controller.h`, `src/app/application_controller.cpp` |
| Reader shell | `src/main_window.h`, `src/main_window.cpp` |
| Tabs | `src/ui/tab_controller.h`, `src/ui/tab_controller.cpp`, `src/ui/tab_outline.cpp` |
| Settings window | `src/ui/settings_window.h`, `src/ui/settings_window.cpp` |
| macOS adapter | `src/platform/macos/view/mac_pdf_view.h`, `pdf_view.mm` or `pdf_view_input.mm`, `pdf_support.h` |
| Linux adapter | `src/platform/linux/pdf_view.cpp` |
| Build | `CMakeLists.txt`, `tests/CMakeLists.txt` |
| Tests | `tests/unit/key_bindings_test.cpp`, `tests/unit/settings_test.cpp`, `tests/linux/search_shell_test.cpp`, `tests/linux/linux_adapter_test.cpp`, `tests/macos/adapter_cursor_test.mm`, `tests/macos/adapter_window_test.mm`, `tests/macos/adapter_scrolling_test.mm`, `tests/support/adapter_fixture.mm` |

`document_keys.cpp` lives in `pdf_adapter` so the platform sources can include
it without depending on `reader_shell`. `command_catalog`, `key_bindings`, and
the editor live in `reader_shell` and depend downward on `pdf_adapter`.

## Implementation phases

1. **Shared key model**
   - `document_keys`, `command_catalog`, `key_bindings`, CMake registration.
   - Unit tests for defaults, resolution, and validation.
   - This phase changes no user-visible behavior.

2. **Persistence and controller**
   - `AppSettings::keyBindings`, `SettingsStore` encode/decode/normalization.
   - `ApplicationController` APIs, `bindAction`, re-apply/save path.
   - `settings_test` storage and programmatic-apply tests.
   - Verify both platform builds and the shared suites.

3. **Shell commands and Settings UI**
   - Replace hardcoded action shortcuts with `bindAction`.
   - Add Filter Contents, tab document-table plumbing, and the Shortcuts page.
   - Offscreen `settings_test` and Linux shell tests.

4. **Linux adapter**
   - Key filter, scroll execution, custom/unbound-table tests.
   - Verify offscreen CTest and the existing adapter behavior.

5. **macOS adapter**
   - Native key translation/matching, custom/unbound-table tests, rebound menu
     key equivalents with PDFKit focused, fallback-menu test.
   - Run the interactive suite on a separate Mac/VM.

6. **Hardening and documentation**
   - Multi-window, restart, corrupt-settings, conflict, and accessibility
     checks.
   - Update the current architecture/product docs and CHANGELOG.
   - Manual Wayland/X11 and macOS visual checks.

## Risks and mitigations

- **Native menu caching after rebinding:** AppKit may not refresh a key
  equivalent until the menu is rebuilt. Setting the shortcut on the existing
  `QAction` updates the native item synchronously in Qt 6, but the test must
  dispatch through `performKeyEquivalent` while PDFKit owns the responder. If a
  stale equivalent appears, resolve it before shipping; do not rely only on
  menu text.
- **Stealing typing:** a menu shortcut with no Command/Control/Option would
  intercept text fields on macOS. The validator rejects bare printable keys and
  Option-only sequences, and document keys require page focus. Tests cover the
  page entry, find query, Contents filter, and Settings filter.
- **Ambiguous shortcuts:** the fallback and reader menus intentionally contain
  duplicate actions for the same command. Qt has handled this for the current
  shortcuts; applying the same resolved sequences everywhere preserves it.
  Tracked actions and exact duplicate checks prevent accidental third copies.
- **Preferences role:** AppKit may impose its own Preferences key equivalent.
  Manual verification is required; if rebinding Settings is unreliable, remove
  only that command from the configurable set.
- **Linux window-manager grabs:** `Ctrl+Alt+Left/Right` and Meta combinations
  may be reserved by the desktop and never delivered. The app cannot detect
  this. The Settings help text and docs should say so and suggest alternative
  chords.
- **Schema compatibility:** older builds drop the unknown member on write. This
  is preferable to making old builds treat the file as unsupported. Document
  the downgrade behavior.
- **Hand-edited conflicts:** a user can create duplicates by editing JSON.
  Resolution is deterministic, warns visibly, and never rewrites at startup;
  the next preference save removes the rejected override.
- **Shortcut editor UX:** `QKeySequenceEdit` is easy to misread and can capture
  a sequence the user did not intend. One chord, explicit Clear/Reset, native
  display text, and immediate action updates keep the result visible. The
  offscreen tests drive focus and commit explicitly.
- **Focus and native events:** handling document keys before the early
  Command/Control rejection must not consume `Cmd+C` or menu events. Matching
  is exact, and tests check copy and typing alongside custom page keys.
- **Performance:** scanning eight bindings per key event is negligible. Catalog
  resolution and action updates run only when settings change, not per
  keystroke. No timer is introduced.
- **Accessibility:** a long list of editors is easy to get lost in. Group
  headings, the filter, accessible names, Reset buttons, and keyboard-only
  operation are part of the page, not an afterthought.

## Out of scope

Vim-style bindings, multi-chord sequences, per-platform profiles, import and
export, per-tab bindings, mouse-binding configuration, command palettes, menu
editing, and configurable Quit/About/Select Tab. The current product statement
that Vim-style bindings are out of scope remains true.
