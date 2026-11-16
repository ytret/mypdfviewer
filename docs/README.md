# Documentation

Documentation is layered. Each layer assumes the ones above it: product
decisions justify the architecture, the architecture explains the platform
notes, and the guides use all of them.

| Layer | Answers | Location |
| --- | --- | --- |
| Index and history | What exists, what changed, where to start | this file, [CHANGELOG.md](CHANGELOG.md) |
| Product | What the app is, what it will not do, which decisions are settled | [product/](product/scope.md) |
| Shared architecture | How the portable shell and its services fit together | [architecture/](architecture/overview.md) |
| Platform | How macOS/PDFKit and Linux/Qt PDF implement the adapter, rendering, and scroll behavior | [architecture/macos/](architecture/macos/adapter.md), [architecture/linux/](architecture/linux/adapter.md) |
| Guides | How to build, test, and package the app | [guides/packaging.md](guides/packaging.md) |

## Map

| Document | Contents |
| --- | --- |
| [CHANGELOG.md](CHANGELOG.md) | Brief release history with links to the docs that describe current behavior. |
| [product/scope.md](product/scope.md) | Purpose, platforms, feature scope, settled design decisions, and out-of-scope work. |
| [architecture/overview.md](architecture/overview.md) | Component map, data model, adapter boundary, and where each subsystem lives. |
| [architecture/shell.md](architecture/shell.md) | Windows, tabs, commands, menus, document focus, and settings entry points. |
| [architecture/navigation.md](architecture/navigation.md) | Contents filtering, full-text search, page entry, links, history, zoom modes, and reading-position following. |
| [architecture/persistence.md](architecture/persistence.md) | Appearance modes, session checkpoints, resume records, settings, and restoration. |
| [architecture/file-lifecycle.md](architecture/file-lifecycle.md) | File identity, watching, reload transactions, retries, and missing files. |
| [architecture/macos/adapter.md](architecture/macos/adapter.md) | PDFKit document/view split, revisions, native state capture, focus, and transfer. |
| [architecture/macos/scrolling.md](architecture/macos/scrolling.md) | Overlay scroll surface, preview layer, synchronization, readiness, rasters, and budgets. |
| [architecture/macos/rendering.md](architecture/macos/rendering.md) | Inversion, paper color, selection highlight, zoom previews, and pixel verification. |
| [architecture/macos/zoom-layout.md](architecture/macos/zoom-layout.md) | PDFKit scale-change annotation scans, the visible-page cache, measurements, and the decision behind the remaining layout floor. |
| [architecture/macos/color-management.md](architecture/macos/color-management.md) | How PDFKit's tiles and the preview rasters resolve page colors, which image content disagrees on wide-gamut displays, and the in-memory rewrite that aligns them. |
| [architecture/macos/opening.md](architecture/macos/opening.md) | Large-document metadata extraction and opening performance. |
| [architecture/linux/adapter.md](architecture/linux/adapter.md) | Qt PDF adapter, Linux rendering, limits, and the large-document opening and resize benchmarks. |
| [guides/testing.md](guides/testing.md) | Test suites, the interactive macOS build, display selection, and interruption caveats. |
| [guides/packaging.md](guides/packaging.md) | Commands and the build script that produce the macOS app bundle, dependency notices, and verification. |

## Conventions

- Documents describe the current code. When behavior changes, update the topic
  document in place instead of adding a version-specific note.
- There are no version directories or version-named documents. Release history
  lives only in [CHANGELOG.md](CHANGELOG.md); it stays brief and links into the
  topic documents.
- Platform-specific behavior belongs under `architecture/<platform>/`. Shared
  behavior belongs in the architecture documents.
- Subsystem and platform documents end with a verification section: the
  automated checks that cover them and the manual checks they still need.
  Evidence such as measurements and capture results is kept there, next to the
  design it supports.
- Earlier per-release designs, plans, and acceptance records are preserved in
  git history; the current documents carry forward what still describes the
  application.
