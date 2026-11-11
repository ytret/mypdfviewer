# My PDF Viewer v1.2

- Adds Arch Linux support through Qt PDF. The Linux viewer shares tabs,
  reading state, navigation, and reload behavior with macOS. Fit Width
  resizing also received a Linux performance improvement.
- Fixes distorted temporary page thumbnails on macOS.
- Improves scrolling in large PDFs on macOS. The viewer prepares pages in the
  background and can continue moving while an uncached page renders. Blank
  paper follows the current page color mode.

## Build and verify

See the [README](../../README.md) for local builds on both platforms. The
macOS bundle requires macOS 15 or later and uses version 1.2, build 13.
To package it, run the existing release script with matching dependency
notices and a local copy of the ARM manual.

```sh
python3 scripts/release-macos.py \
  --notice-sources build-notice-sources \
  --manual '/path/to/ARM manual.pdf'
```

The script defaults to `build-v1.2/` for the build and
`build-release/v1.2/` for the archive, manifest, checksums, and test logs.
See the [macOS packaging guide](../v1/release-candidate.md) for dependencies
and notice preparation.

Automated 60 Hz replays on macOS covered fast scrolling in both color modes,
including jumps beyond the prepared pages. A physical trackpad pass on the
latest build is pending. See the [scrolling verification notes](../v1.1/verification.md#local-60-hz-scrolling-follow-up)
for the measured results and the [Linux notes](../linux.md) for platform
behavior and limitations.
