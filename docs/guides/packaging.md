# macOS packaging

Layer: guide. Describes the commands that build the app bundle, the build
script, dependency notices, and verification.

## Build the app bundle

```sh
# Fetch the pinned license/notice sources once (needs network access).
python3 scripts/prepare-notice-sources.py build-notice-sources

# Build the Release binary from the current worktree and package it.
python3 scripts/build-macos-app.py --qt-prefix /opt/homebrew/opt/qtbase
```

The result is `build-macos/My PDF Viewer.app`: a standalone bundle that runs on
macOS 15+ without Qt or the development shell installed. The script configures a
Release build with `BUILD_TESTING=OFF`, sets the user-visible version and bundle
build number (defaults `v3` and `15`), then packages the bundle. It runs no
tests, launches nothing, and never commits or tags Git. An existing bundle at the
output path is replaced. Override `--build-dir`, `--output`, `--version`,
`--build-number`, or `--notice-sources` as needed, and `MACDEPLOYQT` when
`macdeployqt` is not on PATH.

## Manual steps

The script runs these commands; run them directly when a step needs inspecting:

```sh
cmake -S . -B build-macos -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_TESTING=OFF \
  -DCMAKE_PREFIX_PATH=/opt/homebrew/opt/qtbase \
  -DMYPDFVIEWER_VERSION=v3 -DMYPDFVIEWER_BUILD_NUMBER=15
cmake --build build-macos --parallel
scripts/package-macos-app.sh build-macos "My PDF Viewer.app" build-notice-sources
```

`scripts/package-macos-app.sh` deploys Cocoa and its dependencies, removes
development-only library IDs and rpaths, includes the Cocoa platform and macOS
style plugins so Qt controls keep their native appearance, collects notices,
ad-hoc signs the bundle, and verifies that every Mach-O dependency resolves
inside the bundle or in macOS. Its output path must not already exist. It does
not perform release signing or notarization.

## Toolchain

Use Apple's Command Line Tools, CMake, Python 3, and one Qt 6.4.2+ installation.
The Nix development shell remains available; never mix Qt installations in a
build directory. The verified candidate used Homebrew Qt 6.12 on Apple Silicon,
macOS 15.7.9. Use a separate build directory per Qt installation.

## Packaging an existing build

`scripts/package-macos-app.sh` accepts any build directory, so an existing or
debug build can be wrapped without a rebuild:

```sh
scripts/package-macos-app.sh build-native /tmp/My\ PDF\ Viewer.app build-notice-sources
```

The relocated bundle must launch outside the development shell and display a
document. The Nix development shell remains available for development, but the
verified bundles used native Homebrew Qt builds.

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

## Signing policy

Signing is ad-hoc. Notarization, an installer, and public distribution are
deferred until wanted.

## Verification

Every packaging run verifies the signature strictly, resolves every Mach-O
dependency inside the bundle or in macOS, and checks notice completeness. A
packaging failure must be investigated, not waived.

Packaging does not prove the app runs. Confirm manually that the bundle starts
outside the development shell and displays a document; `scripts/smoke-macos.py`
automates the launch part with a clean environment and an isolated state
directory:

```sh
python3 scripts/smoke-macos.py "build-macos/My PDF Viewer.app" \
  --manual '/path/to/manual.pdf' --report /tmp/relocated-launch.json
```

Tests live in [testing](testing.md) and are never part of packaging. The Linux
build is packaged with the distribution's normal CMake install rules; see the
README for `cmake --install`.
