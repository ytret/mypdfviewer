# Large PDF opening on macOS

The 16,825-page, 155 MiB Arm A-profile Architecture Reference Manual
(M.a.a, DDI0487) in `build/` was used for the opening benchmark on
2026-11-13. The build used RelWithDebInfo, Qt 6.11.2, and macOS 15.7.9
on Apple silicon.

Fresh test processes with the file already in the OS cache measured about
8.4–9.5 seconds from `openFile()` through adapter readiness before the
change, and about 1.9–2.0 seconds afterward. This measures document opening
inside an initialized application; it does not measure cold disk reads,
process startup, or presentation of every native rendering tile.

Saved Contents expansion also affects opening time. A later investigation
reproduced about 6.7 seconds to readiness with the manual's saved sidebar
state (111 expanded entries), even though metadata preparation still took
about 0.8 seconds. Restoring expansion repeatedly measured visible titles
through the `ResizeToContents` header. Holding the column width fixed during
the batch reduced sidebar restoration from about 5 seconds to 4 milliseconds,
and opening with that reading state reached readiness in about 1.9 seconds.
The offscreen `outline_restoration` regression test bounds title measurements
across many sibling branches and verifies expansion and final column sizing.

The previous metadata preparation instantiated every PDFKit page to read its
label, then resolved thousands of outline destinations through PDFKit's
growing page cache. Sampling showed repeated page-cache scans and ordered-set
construction in `PDFDestination.page` and `PDFDocument.pageAtIndex:`.

The macOS adapter now:

- Expands flat page-label ranges from the Core Graphics catalog without
  constructing PDFKit pages. Nested, malformed, or unsupported label trees
  retain PDFKit's original behavior.
- Indexes page dictionaries once and searches the destination name tree only
  for names used by the outline. This manual has 343,723 named destinations;
  eagerly loading them alone took over two seconds.
- Keeps PDFKit's outline hierarchy, titles, points, and zoom values, while
  using known page numbers to avoid its repeated page-cache searches.
  Unresolved or mismatched entries use the original PDFKit lookup.
- Shares the immutable QByteArray backing storage with each independent
  native document instead of copying the entire PDF into each NSData.

Run the optional benchmark and complete metadata comparison with:

```sh
nix develop path:. -c env \
  MYPDFVIEWER_TEST_PDF='build/Arm A-profile - Architecture Reference Manual - M.a.a - DDI0487.pdf' \
  ./build/adapter_test largeDocumentOpen
```

The test reports opening time before comparing every page label and outline
destination against PDFKit's original lookup path. The regular
`reading_navigation` CTest group also covers label styles, prefixes,
numbering restarts, fallback trees, rotated/cropped outline targets, and
backing-storage lifetime after the caller changes and destroys its byte array.

Validation: all 10 standard CTest groups passed, as did the final focused
metadata/lifetime tests and complete manual metadata comparison (1,858 ms
open/ready). The separate opt-in `largeDocumentAcceptance` test failed its
fit-width resize assertion both before and after this change; its opening and
TOC checks succeeded. Linux checks were not run for these macOS-only changes.
