# My PDF Viewer v2

- Replaces the macOS scroll path with a dedicated scroll surface and preview
  layer. `PDFView` no longer moves while you scroll; prepared page rasters
  move instead, and PDFKit catches up only at a hidden handoff. Page-count
  heuristics and bounds-notification suppression are gone. See
  [SPEC-v2](SPEC-v2.md) and [preview-components](preview-components.md).
- Adds an About window with the version, Git revision, and a dirty-worktree
  marker.
- Adds an application icon.
- Adds middle-button drag zoom and Cmd+wheel zoom.
- Adds Browse and Select Text tools, with a fist cursor for Browse.
- Opens dropped PDFs in a new tab.
- Adds a right-click menu for outline entries and links: open in this tab, a
  new tab, or a new window. Middle click opens a new tab.
- Adds horizontal scrolling to the contents sidebar for deeply nested entries.
- Makes reading-state capture cheap by caching outline expansion paths, so
  scrolling no longer stutters on the first save after a pause.

## Build and verify

See the [README](../../README.md) for local builds. The macOS bundle requires
macOS 15 or later and uses version 2, build 14. To package it, run the release
script with matching dependency notices and a local copy of the ARM manual.

```sh
python3 scripts/release-macos.py \
  --notice-sources build-notice-sources \
  --manual '/path/to/ARM manual.pdf'
```

The script defaults to `build-v2/` for the build and `build-release/v2/` for
the archive, manifest, checksums, and test logs. See the
[macOS packaging guide](../v1/release-candidate.md) for dependencies and notice
preparation.

Acceptance evidence is in [acceptance.md](acceptance.md), including the
sustained-scroll measurements, the closed physical-input checks, and the
readiness measurements in [readiness.md](readiness.md).
