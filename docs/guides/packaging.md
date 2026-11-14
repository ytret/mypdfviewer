# macOS packaging and release build

Layer: guide. Describes the commands that build the app bundle, the release
script, dependency notices, bundle verification, and outputs.

## Build the app bundle

```sh
# 1. Build the Release binary (Qt 6.8+ on PATH or via CMAKE_PREFIX_PATH).
cmake -S . -B build -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_PREFIX_PATH=/opt/homebrew/opt/qtbase \
  -DMYPDFVIEWER_VERSION=v3 -DMYPDFVIEWER_BUILD_NUMBER=15
cmake --build build --parallel

# 2. Fetch the pinned license/notice sources once (needs network access).
python3 scripts/prepare-notice-sources.py build-notice-sources

# 3. Deploy Qt, collect notices, ad-hoc sign, and verify.
scripts/package-macos.sh build "My PDF Viewer.app" build-notice-sources
```

The result is a standalone `My PDF Viewer.app` that runs on macOS 15+ without Qt
or the development shell installed. The output path must not already exist;
override `MACDEPLOYQT` when `macdeployqt` is not on PATH. The script deploys
Cocoa and its dependencies, removes development-only library IDs and rpaths,
includes the Cocoa platform and macOS style plugins so Qt controls keep their
native appearance, ad-hoc signs, and verifies that every Mach-O dependency
resolves inside the bundle or in macOS. It does not perform release signing or
notarization.

## Toolchain

Use Apple's Command Line Tools, CMake, Python 3, and one Qt 6.8+ installation.
The Nix development shell remains available; never mix Qt installations in a
build directory. The verified candidate used Homebrew Qt 6.12 on Apple Silicon,
macOS 15.7.9. Use a separate build directory per Qt installation.

The release script configures a Release build with
`MYPDFVIEWER_ENABLE_INTERACTIVE_TESTS=ON`, sets the user-visible version, and
passes the build number into the bundle. A new release overrides the defaults:

```sh
MACDEPLOYQT=/opt/homebrew/bin/macdeployqt python3 scripts/release-macos.py \
  --qt-prefix /opt/homebrew/opt/qtbase \
  --notice-sources build-notice-sources \
  --manual '/path/to/ARM manual.pdf' \
  --version v3 --build-number 15 \
  --build-dir build-v3 --output-dir build-release/v3
```

Defaults are `--version v2`, `--build-number 14`, `build-v2/`, and
`build-release/v2/`. The output directory must not exist; an existing one is
never overwritten. After a failed run, keep its logs and rerun with another
`--output-dir`. There is no automatic test retry.

## What the release script does

1. Configure and build Release with tests enabled.
2. Run all CTest groups, including the interactive native suites.
3. Run the large-manual acceptance, reload lifecycle, sharpness, inverted
   white-flash, and sustained-scroll adapter cases with `MYPDFVIEWER_TEST_PDF`
   set to the supplied manual. The source manual's SHA-256 must be unchanged.
4. Deploy Qt libraries and plugins into `My PDF Viewer.app`, collect notices,
   ad-hoc sign the complete bundle, and verify the signature and every Mach-O
   dependency.
5. Launch a relocated copy with an environment containing no Qt/DYLD/Nix settings
   and confirm the loaded Qt comes from that copy.
6. Write the manifest, archive, checksums, and logs.

The script never commits or tags. Builds are reproducible from the documented
inputs and commands, not claimed byte-for-byte deterministic across toolchains or
signing runs. A dirty source tree is recorded explicitly with hashes of the
sources used.

## Dependency notices

```sh
python3 scripts/prepare-notice-sources.py build-notice-sources
```

This downloads pinned upstream Qt, GLib, and FreeType source archives, verifies
their SHA-256 values, and extracts license and attribution texts plus a
copyright/SPDX inventory. Other runtime notices come from installed packages.
Packaging includes recipes/SBOMs supplied by the toolchain and an inventory of
bundled libraries and source archive hashes. Full FreeType license attribution is
included. No manual PDF is distributed.

For a different Qt or dependency toolchain, supply matching source notice trees
at `NOTICE_DIRECTORY/qtbase`, `NOTICE_DIRECTORY/glib`,
`NOTICE_DIRECTORY/freetype`, and so on. Update the pinned source inputs when
upgrading dependencies. Packaging rejects unknown libraries or packages with
missing license texts. For Nix or custom prefixes, list additional original
library directories in `DEPENDENCY_LIBRARY_PATHS` (colon separated) so notice
collection can identify every deployed dependency.

## Packaging an existing build

`scripts/package-macos.sh` accepts any build directory, so an already tested or
debug build can be wrapped without a full release run:

```sh
scripts/package-macos.sh build-native /tmp/My\ PDF\ Viewer.app build-notice-sources
```

The relocated bundle must launch outside the development shell and display a
document. The Nix development shell remains available for development, but the
verified releases used native Homebrew Qt builds.

## Outputs

For `--output-dir build-release/<version>/`:

- `My PDF Viewer.app`: standalone app.
- `MyPDFViewer-<version>-macOS-<arch>.zip`: app archive (architecture follows the
  host).
- `SHA256SUMS`: archive and manifest checksums.
- `manifest.json`: version, source revision/status/file hashes, bundle file
  hashes, host information, and source-manual hashes before and after checks.
- `logs/`: build, test, large-document, sustained-scroll, package, and relocated
  launch evidence.
- `relocated-launch.json`: clean-environment launch and loaded bundle libraries.

## Signing policy

Signing is ad-hoc. Notarization, an installer, and public distribution are
deferred until wanted. The manifest records that user visual acceptance is
pending; automated checks never substitute for it.

## Verification

Packaging checks are part of every release script run: strict signature
verification, complete dependency resolution, notice completeness, and the
relocated clean-environment launch. A packaging failure must be investigated, not
waived. The Linux build is packaged with the distribution's normal CMake install
rules; see the README for `cmake --install`.
