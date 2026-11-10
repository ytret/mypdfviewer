# Reading and navigation (SPEC-v1 §10.3)

Each document record owns one immutable `OutlineModel` per loaded revision. It
indexes the revision's tree without copying PDF data. Each tab owns its own
`OutlineFilter`, tree selection, expansion, search text, sidebar width/visibility,
and `NavigationHistory`. Closing a tab disconnects its native callbacks and
cancels queued UI work.

The filter matches literal, case-insensitive title substrings and retains matching
nodes and their ancestors. Unrelated children are excluded, including children of
a matching parent. Filtering expands results and never navigates by itself.
Clearing the filter restores the unfiltered expansion. When unfiltered, native
position events select the latest preceding outline destination without expanding
or scrolling the tree. Filtered selection stays under the user's control.
Distinct messages identify a PDF without an outline and a filter without matches.

The document revision builds a label-to-pages lookup once. Page entry first
matches an exact label, then falls back to an ordinary decimal physical number.
`#N` always means physical page N. Duplicate labels are rejected with a request to
use `#N`; malformed and out-of-range requests leave the view unchanged. The field
displays the current label alongside `(physical / total)`. Native notifications
never replace text while the field is being edited. Invalid entry feedback stays
in the status bar until the next edit or tab selection.

Internal links, TOC activation, and page entry pass through `TabController`.
Successful jumps record the actual departure, including the within-page anchor
and zoom. Scrolling and zooming alone do not push entries. Back/Forward capture
the actual position being left, and a new jump clears Forward. History navigation
preserves the tab's current appearance override. PDFKit's native Back/Forward
operations are suppressed so there is only one history owner.

Cmd-click is intercepted before PDFKit sees an internal link. The independent
destination tab inherits appearance and zoom unless the destination supplies
explicit zoom; the source position and history are untouched. Duplicate tabs start
with empty histories. Transfers preserve history and sidebar state while recreating
the native view. History remains in memory only. HTTP(S) link actions open through
NSWorkspace in the default browser; remote-file and other action types stay disabled.

Fit Width and Fit Page remain persistent adapter modes across viewport resizing,
sidebar changes, and tab transfers. Manual zoom retains the reading anchor where
possible; native zoom changes switch the state to Manual. Continuous vertical
PDFKit rendering, text selection/copy, crop boxes, and display-time inversion are
retained. A native focus handoff returns first-responder ownership to Qt for TOC
keyboard navigation, while clicking or selecting a document returns it to PDFKit.

| Command | Shortcut / interaction |
| --- | --- |
| Find in Contents | Cmd+F; reveals the sidebar |
| Select TOC results | Up/Down; from search, transfers focus to results |
| Activate TOC selection | Enter; clicking an entry also navigates |
| Clear TOC filter | Escape in search/results |
| Show/hide Contents | Cmd+Shift+L or View menu |
| Go to Page | Cmd+L; enter a label or #N, then Enter |
| Previous / Next physical page | Go menu or toolbar |
| Back / Forward | Cmd+Option+Left / Right, Go menu, or toolbar |
| Fit Width / Fit Page | View menu or toolbar |
| Manual zoom | Percentage field, Cmd++ / Cmd+-, Cmd+0 for 100% |

The history shortcuts avoid an AppKit punctuation-key conflict with the existing
Cmd+Shift+[ / ] tab-selection shortcuts.

## Verification

Build and run all checks in a graphical macOS session:

```sh
cmake -S . -B build-native -DBUILD_TESTING=ON
cmake --build build-native
ctest --test-dir build-native --output-on-failure
```

`navigation_logic` checks exact/ambiguous label precedence, invalid input,
recursive literal filtering, ancestor context, empty outlines, current-section
selection, and history branching/within-page restoration. Qt's model tester
checks source and proxy model invariants.

`reading_navigation` uses temporary PDFs with labels, nested/empty outlines,
rotated crop boxes, and internal destinations. It checks actual native link and
history shortcuts, TOC search/Enter/Escape and native arrow events, label/physical
entry, invalid-entry retention, fit modes across resizes, native zoom, independent
duplicate history, history/sidebar transfer, appearance preservation, and unchanged
source hashes. The existing adapter and application-shell tests remain enabled.

The supplied 447-page ARM manual is used for live filtering, ancestor-context,
keyboard navigation, page labels, and Back/Forward checks. The standalone bundle
is deployed with `scripts/package-macos.sh`; dependency and strict signature
checks validate the packaged artifact. Packaging includes both the Cocoa platform
and macOS style plugins, keeping native Qt control appearance in the standalone
app. Session persistence and system appearance are implemented in
[step 4](appearance-persistence.md); coordinated file reload remains step 5.

Verified on macOS 15.7.9 / Apple Silicon with Qt 6.12.0: all four CTest groups
passed. The final standalone app is `build-native/reading-navigation/mypdfviewer.app`.
All 28 Mach-O files have only bundle-local/system dependencies; strict signature
verification passed. In that bundle, filtering the ARM outline for “debug” and
using Down/Enter reached D1.8 at physical page 69 (label 7147). Back restored page
1. A physical `#38` jump displayed label 7116 in the development build. The final
bundle's macOS controls and native PDF rendering were inspected together.
