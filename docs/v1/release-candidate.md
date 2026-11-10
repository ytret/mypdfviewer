# macOS v1 release candidate

The candidate is **v1-rc1**, for personal user testing on macOS 15 or later.
Release names are v1, v2, v3, etc.; a bug-fix release may be v1.1. Apple's numeric
bundle metadata uses 1.0 for this candidate; the application version and archive
use v1-rc1. No v1 tag is created by the release workflow. Final rendering
comparison with Preview and user acceptance precede that tag.

## Build and package

Use Apple's Command Line Tools, CMake, Python 3, and a single Qt 6.8+ toolchain.
The Nix development shell remains available; do not mix Qt installations in a
build directory. The following commands reproduce the Homebrew Qt 6.12.0
candidate, including its transitive libraries' notices:

```sh
python3 scripts/prepare-notice-sources.py build-notice-sources
MACDEPLOYQT=/opt/homebrew/bin/macdeployqt python3 scripts/release-macos.py \
  --qt-prefix /opt/homebrew/opt/qtbase \
  --notice-sources build-notice-sources \
  --manual 'build-native/Arm A-profile - Architecture Reference Manual - M.a.a - DDI0487.pdf'
```

The notice preparation downloads matching upstream Qt 6.12.0, GLib 2.90.1 and
FreeType 2.15.0 source archives and verifies their pinned SHA-256 values. It
extracts license/attribution texts and a copyright/SPDX inventory. Other runtime
notices come from installed packages. Packaging includes recipes/SBOMs supplied
by the toolchain, an inventory of bundled libraries and source archive hashes.
Full FreeType license attribution is included. No manual PDF is distributed.

For a different Qt/dependency toolchain, supply matching source notice trees at
`NOTICE_DIRECTORY/qtbase`, `NOTICE_DIRECTORY/glib`, `NOTICE_DIRECTORY/freetype`,
etc. Update the pinned source inputs when upgrading dependencies. Packaging
rejects unknown libraries or packages with missing license texts. For Nix or
custom prefixes, list additional original library directories in
`DEPENDENCY_LIBRARY_PATHS` (colon separated) so notice collection can identify
every deployed dependency. The candidate verified here uses Homebrew, not a
new Nix build. Signing is ad-hoc; notarization and an installer remain deferred.

The release command configures a Release build in `build-rc`, runs all seven
CTest groups plus the opt-in large-manual acceptance and reload tests, then
deploys Qt libraries/plugins. It verifies bundle dependencies, includes notices,
signs the complete bundle and verifies the signature. It launches a relocated
copy outside the build tree with an environment containing no Qt/DYLD/Nix
settings and checks that the actual loaded Qt comes from that copy.

Outputs in `build-release/v1-rc1/`:

- `My PDF Viewer.app`: standalone app for testing.
- `MyPDFViewer-v1-rc1-macOS-arm64.zip`: app archive (architecture follows host).
- `SHA256SUMS`: archive and manifest checksums.
- `manifest.json`: version, source revision/status/file hashes, bundle file
  hashes, host information and source-manual hashes before and after checks.
- `logs/`, `relocated-launch.json`: build, tests, deployment and launch evidence.
- `TESTING.md`: this testing guide.

An existing output directory is never overwritten. After a failed run, retain
its logs and rerun with another `--output-dir`. There is no automatic test retry;
investigate failures before producing a candidate. A dirty source tree is
recorded explicitly, with hashes of the sources used. The script does not commit
or tag. Builds are reproducible from the documented inputs and commands, not
claimed byte-for-byte deterministic across toolchains or signing runs.

For packaging an already tested build:

```sh
scripts/package-macos.sh build-rc '/tmp/My PDF Viewer.app' build-notice-sources
```

## Acceptance evidence and final user checks

| Design acceptance check | Automated coverage | Final user check |
| --- | --- | --- |
| 1. Standalone macOS 15 launch | Deployment verifier, strict signature check, relocated clean-environment launch and loaded-library inspection | Launch delivered app on your Mac |
| 2. Native rendering | Real PDFKit view retained; no raster renderer introduced | Compare the same pages and physical size with Preview |
| 3. Windows, existing-tab focus, duplicates | `application_shell`, adapter tests; independent views of the large ARM manual | Arrange windows across your displays |
| 4. Large TOC | `largeDocumentAcceptance`: nested ancestors, live filter, keyboard activation/history; timings logged | Read and filter representative long sections |
| 5. Links, Cmd-click, Back/Forward | `reading_navigation`, `application_shell`: real native link events and independent destinations | Follow cross-references in your normal documents |
| 6. Page labels, scrolling, zoom | Fixture label/rotated-crop checks; large-manual labels, physical jumps, fit and resize checks | Try trackpad scrolling and resize stops |
| 7. Theme and overrides | `appearance_persistence`: effective native filters, dark chrome, overrides and restart | Toggle macOS appearance while reading |
| 8. Restore and missing-file recovery | State and restoration tests: multiple windows, lazy tabs, resume, Locate/Retry/Close, corrupt/future state | Quit/reopen with your usual session |
| 9. In-place/replacement reload | `file_lifecycle`, `largeDocumentLifecycle`: temporary copies, invalid update retention, recovery, all-view state | Try your document generator's replacement workflow on a copy |
| 10. Source PDF unchanged | SHA-256 assertions through navigation, inversion, reload and persistence tests; manual before/after recorded | Keep originals intact; use copies for update tests |

For user testing, extract the ZIP, move the app to any convenient folder and open
it. Qt and Nix do not need to be installed. This personal candidate is not
notarized. Do not call it accepted v1 until the final visual and workflow checks
above are complete. Report the candidate version, document/page, exact steps,
and a screenshot for any defect.

To test with separate reading state, leaving your current session alone:

```sh
'/path/to/My PDF Viewer.app/Contents/MacOS/mypdfviewer' \
  --state-dir /tmp/mypdfviewer-v1-testing '/path/to/manual.pdf'
```

The source PDF is always read-only. The large lifecycle test copies it to a
temporary directory before exercising external rewrites. The clean-environment
launch uses temporary application state, terminates its own test process after
inspection and removes its relocated copy. It proves startup and runtime
dependency independence; it does not substitute for the user's visual review.
