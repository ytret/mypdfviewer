# v1.1 bugfix release plan

Status: rc2 rendering follow-up is implemented after developer feedback on rc1.
The stronger pixel checks pass for native tiles and temporary images at all
four page rotations and 100/135/180% zoom. Bugs 2 and 6 still require developer
visual acceptance. Deliver rc2 only after its complete release workflow passes.
See [verification notes](verification.md) for findings, regression evidence, and
remaining checks, and the [release guide](release-candidate.md) for delivery.
The sections below retain the agreed investigation and acceptance plan.

## Scope

Implement [SPEC-v1.1.md](SPEC-v1.1.md): fix all six issues in
[BUGS-IN-v1.md](../v1/BUGS-IN-v1.md). The developer decides whether a proposed
change is a bugfix or a feature. The order in the bug list is not a priority
ranking.

Keep the existing macOS 15+ target, Qt shell, native PDFKit renderer, read-only
behavior, and session compatibility. Features listed in
[FEATURES-v2.md](../v2/FEATURES-v2.md) remain outside this release. No new settings
or controls are proposed by this plan.

## 1. Establish reproduction cases

Before changing behavior, record the app revision/build, macOS and Qt versions,
PDF/page, appearance mode, zoom mode, display, and exact steps for each bug.
Use the current packaged app as well as a development build when investigating
differences in launch, menus, rendering, or display scaling.

For intermittent or visual bugs, capture screenshots or a short recording where
useful. Keep observations separate from suspected causes. Passing existing tests
does not establish that a reported visual bug is fixed.

Developer-reported display setup:

- External: 27-inch 4K monitor, macOS “Looks like” 2304 × 1296.
- Built-in: 15-inch MacBook Air M4, macOS “Looks like” 1440 × 932.
- UI text is definitely smaller than system UI text on the built-in display,
  so bug 5 is not confined to the external monitor.
- Scrolling text appears blurry in both Normal and Inverted modes (bug 2).
- Inverted mode has blurry, overly bold text even apart from the transient
  scrolling issue (bug 6), making the scrolling blur look worse in that mode.

The mode coverage of bug 2 is confirmed. Investigate it separately from the
persistent inverted-mode quality defect; a shared cause is possible but not
established.

## 2. Fix and verify each bug

### Bug 1: reload error occupies half the window

Inspect the reload banner layout in `src/ui/tab_controller.cpp`.
`reloadStatus_` and the document splitter are currently added to the same
vertical layout without explicit stretch allocation. This is a layout hypothesis,
not a confirmed cause.

Keep the previous PDF visible and usable while displaying the failure with the
existing Retry and Locate actions. Give the document the remaining space and
keep the message area sized to its content. Check wrapping at the minimum
supported window size and with long paths/messages.

Acceptance: a short reload error produces a compact banner rather than occupying
half the window; its text and actions remain usable. Failed reloads retain the
previous document and reading state, and successful recovery clears the banner.
Verify the geometry in the existing lifecycle test where practical, plus a
visual check at small and ordinary window sizes.

### Bug 2: transient bold/blurry text during scrolling

Investigate `src/platform/macos/pdf_view.mm`, including native view embedding,
display changes, and layer/filter handling. `scheduleUpdate()` reapplies the
document filter on updates including scrolling; determine whether that affects
rendering before changing it. Because the blur occurs in both modes, investigate
the shared rendering/update path as well as inversion-specific processing. Test
Normal mode from a fresh launch and after toggling inversion to distinguish
shared behavior from any retained filter/layer state. No cause is confirmed.

Compare the same PDF and physical page size with Preview. Exercise slow and fast
scrolling, freshly revealed pages and revisited pages, explicit zoom and fit
width, Normal and Inverted modes, and the affected displays. Check whether
moving between displays changes the result.

Acceptance: scrolling no longer exhibits the reported transient bold/blurred
phase in either mode. Use Preview as the Normal-mode visual baseline and verify
Inverted mode separately, including bug 6's persistent excess weight. Preserve
native text selection/copying and page inversion.
Visual acceptance is required: filter-count assertions or settled screenshots
alone cannot verify transient rendering quality.

### Bug 3: fit-width resize moves the reading position downward

Inspect anchor capture and restoration around geometry updates in
`src/platform/macos/pdf_view.mm`. Currently the queued geometry handler can
capture state after the native view has already changed geometry. Establish
whether this loses the original reading anchor before selecting a fix.

Proposed position contract: preserve the page and PDF location at the top of the
viewport while recalculating fit width, allowing unavoidable clamping at document
boundaries. Preserve that anchor across all intermediate layout callbacks, not
only the final resize event.

Acceptance: repeatedly widen and narrow the window at a mid-page position with
no cumulative downward drift. Cover continuous resizing, settled intermediate
widths, page boundaries, mixed/rotated page sizes, and sidebar width changes.
Fit width remains active and the page still fits. Check that manual zoom and fit
page continue to work.

Extend `tests/adapter_test.mm` to assert the reading anchor as well as the fit
mode and document width. Existing resize tests check the latter two properties
but do not establish anchor stability throughout the resize sequence. Use a
small documented positional tolerance for native coordinate rounding.

### Bug 4: application menu items intermittently disappear

Investigate menu ownership and active-window selection in `src/main_window.cpp`,
`src/app/application_controller.cpp`, and the native embedding/focus boundary in
`src/platform/macos/pdf_view.mm`. Do not assume this is merely a missing Qt focus
event; record the native key/main window and installed menu when it occurs.

Exercise cold launch, restored sessions, opening from Finder, switching apps,
switching windows/tabs, closing the active window, closing all windows, Dock
reopen, and focus in the PDF, TOC, and toolbar. Record which transition actually
reproduces the failure and repeat that transition after the fix.

Acceptance: menus appear whenever the app is active without clicking a tab to
repair them. Actions target the active document/window; document actions have
appropriate enabled states when no document is available. Verify native menu
contents and action routing where feasible; checking that QActions exist is
insufficient. Include repeated manual activation cycles for the intermittent case.

### Bug 5: UI text is smaller than system UI text

Inspect Qt's effective application/widget fonts, logical geometry, screen scale,
and transitions between displays. The reviewed shell code does not explicitly
set a small font, so do not assume a hard-coded font size is the cause.

Compare the toolbar, tabs, TOC, search/page fields, status text, and error text
with equivalent macOS controls on both reported display configurations. Start
with the built-in display, where the developer confirms the size mismatch,
then check the external display and transitions between them. Distinguish an
app font-size defect from display configuration and from PDF page zoom.

Acceptance: text uses readable, appropriate macOS control sizes on both reported
setups, with the developer confirming that the reported mismatch is resolved.
Moving a window between displays retains appropriate sizing and sharpness,
with no clipped controls at minimum window size. Fix the font or scaling
behavior supported by reproduction evidence; any broader typography adjustment
needs a developer decision under the spec.

### Bug 6: persistent blurry, overly bold text in Inverted mode

Investigate the display-time inversion path in
`src/platform/macos/pdf_view.mm`, especially `updateDocumentFilter()` and its
layer-backed `CIColorInvert` filter on the native document view. This is the
current implementation, not proof that inversion necessarily has this limitation.

Compare the same page at the same zoom and reading position in Normal and
Inverted modes on both reported displays. Check settled text as well as scrolling,
several zoom factors, and repeated appearance toggles. Separate persistent blur
from the transient effect in bug 2 and account for the changed foreground/background
contrast when evaluating apparent text weight.

Acceptance: settled inverted text is sharp and no longer has the reported
excessive weight, with developer visual acceptance on both display setups.
Preserve inversion of images and diagrams, Follow System behavior, per-tab
overrides, and native selection/copying. Check that a rendering change does not
regress Normal mode, scrolling, reload, or reading-position preservation.

If investigation establishes a platform constraint, record the reproduction,
evidence, and alternatives for a developer decision. Do not classify the report
as an accepted limitation, remove inversion, or replace the native PDF renderer
without that decision.

## 3. Integration and release validation

Start reproduction of bugs 2, 4, 5, and 6 early because their causes and required
hardware conditions are uncertain. Investigate bugs 2 and 6 together while
tracking their acceptance separately. The compact banner and resize regression
can proceed once their reproduction cases are established. Recheck rendering
and position preservation together after native adapter changes.

For each fix, record the reproduction, root cause, change, and verification.
Add focused regression coverage for behavior tests can meaningfully observe;
retain explicit manual checks for visual quality and physical display sizing.

Run the existing seven CTest groups and the opt-in large-manual acceptance and
lifecycle checks through the release workflow. Include reload/rollback,
independent duplicate tabs, navigation, inversion, persistence, and source-PDF
hash checks. Confirm that an existing v1 session restores correctly.

Prepare v1.1 version metadata consistently in `CMakeLists.txt`, the bundle, and
`scripts/release-macos.py` defaults/output paths. Follow the existing packaging,
notice collection, signature, and relocated-launch checks described in
[release-candidate.md](../v1/release-candidate.md). Document the v1.1 build and
six bugfixes, and update relevant README links to the moved v1 documentation.

The release is ready when all six bugs have acceptance evidence, automated
checks pass, and the developer accepts the visual/menu/display checks using the
packaged candidate. A bug without a reproduction or verified result stays open;
it is not silently deferred or treated as fixed by a speculative change.
