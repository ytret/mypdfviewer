# macOS large-document opening

Layer: platform (macOS/PDFKit). Covers metadata extraction and opening
performance for very large manuals. Shared loading and reload behavior is in
[file lifecycle](../../architecture/file-lifecycle.md).

## Measured behavior

The 16,825-page, 155 MiB Arm A-profile Architecture Reference Manual (M.a.a,
DDI0487) is the reference large document. Fresh test processes with the file
already in the OS cache measured about 8.4–9.5 s from `openFile()` to adapter
readiness before the metadata work, and about 1.9–2.0 s afterwards. This measures
document opening inside an initialized application; it does not measure cold
disk reads, process startup, or presentation of every native rendering tile.

Saved Contents expansion also affects opening time. An earlier build reproduced
about 6.7 s to readiness with the manual's saved sidebar state (111 expanded
entries) even though metadata preparation took about 0.8 s. Restoring expansion
repeatedly measured visible titles through the `ResizeToContents` header.
Holding the column width fixed during the batch reduced sidebar restoration from
about 5 s to 4 ms, and opening with that reading state reached readiness in about
1.9 s. Expansion paths are also cached for checkpoints.

## Metadata extraction

The adapter no longer instantiates every PDFKit page to read its label or
resolves thousands of outline destinations through a growing PDFKit page cache.
Sampling showed repeated page-cache scans and ordered-set construction in
`PDFDestination.page` and `PDFDocument.pageAtIndex:`.

Current behavior (`document/page_labels.mm`, `document/outline_index.mm`):

- Expands flat page-label ranges from the Core Graphics catalog without
  constructing PDFKit pages. Nested, malformed, or unsupported label trees keep
  PDFKit's original behavior.
- Indexes page dictionaries once and searches the destination name tree only for
  the names the outline uses. This manual has 343,723 named destinations;
  eagerly loading them alone took over two seconds.
- Keeps PDFKit's outline hierarchy, titles, points, and zoom values while using
  known page numbers to avoid repeated page-cache searches. Unresolved or
  mismatched entries use the original PDFKit lookup.
- Shares the immutable byte storage with each independent native document
  instead of copying the entire PDF into each `NSData`.

## Verification

```sh
cmake -S . -B build-native -DBUILD_TESTING=ON
cmake --build build-native
MYPDFVIEWER_TEST_PDF='build/Arm A-profile - Architecture Reference Manual - M.a.a - DDI0487.pdf' \
  ./build-native/adapter_test largeDocumentOpen
```

`largeDocumentOpen` reports opening time and compares every page label and
outline destination against PDFKit's original lookup path. It is opt-in because
it needs a local copy of the manual.

`reading_navigation` also covers label styles, prefixes, numbering restarts,
fallback trees, rotated/cropped outline targets, and backing-storage lifetime
after the caller changes and destroys its byte array. `outline_restoration`
bounds title measurement and column sizing for large sibling branches, and
`readingSnapshotLatency` checks checkpoint cost with a large saved expansion.

Recorded at the time of the measurement above: all ten standard CTest groups
passed, including the focused metadata and lifetime tests, and the complete
metadata comparison finished at 1,858 ms to open/ready on a warm cache. The
separate opt-in `largeDocumentAcceptance` run failed its fit-width resize
assertion before and after that change while its opening and TOC checks passed;
the fit-width path has since been reworked and is covered by
`resizeReadingAnchor` and `liveResizeFitWidth`.
