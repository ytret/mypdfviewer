# PDFKit handoff readiness validation

Resolution of [SPEC-v2](SPEC-v2.md) section 15 step 1 and section 17 open
question 2: which PDFKit signal reliably identifies drawable pages at a demand
sync, in cold and cached handoffs. The measurement lives in
`tests/macos/adapter_documents_test.mm` (`pdfkitReadiness`) and
`src/platform/macos/pdf_readiness.{h,mm}`.

## What was measured

A demand sync writes `PDFView`'s clip origin while the preview covers the
viewport, then waits until PDFView is drawable before hiding the preview. Four
candidate signals were evaluated at the same time as the presented frames:

| Signal | Definition |
| --- | --- |
| `pageContents` | Every page intersecting the viewport has a PDFKit page layer whose subtree holds image contents (tiles or a temporary page image). One-shot read, no observers. |
| `tileDrawn` | Every viewport page was drawn through the `-drawPage:toContext:` override since the clip origin was written. |
| `visiblePages` | `PDFView.visiblePages` reports every page that geometrically intersects the viewport. |
| `drawablePages` | Every viewport page has retained image contents or completed a tile draw since the current attempt began. |

The oracle is not the signal itself but the window server: a ScreenCaptureKit
stream records the frames the display actually presents, and every viewport page
region must match the page's own background color, sampled from the reference
`PDFPage drawWithBox:` rendering that the preview raster pipeline also uses.
That distinguishes three cases a band or brightness test cannot: page drawn,
page blank/paper, and stale content from the previous position.

A static window produces no frames, so the harness toggles a 2x2 off-page square
to force recomposition. The square sits outside every page region.

## Conditions

- 200-page synthetic document, one distinct background color per page, no crop
  boxes or rotation. It is deliberately below the 4000-page gate so the legacy
  page-layer instrumentation (`NativePageLayers`) stays inert and the numbers
  describe PDFKit alone.
- Window 900x760, manual zoom 1.0 for the single-page cases, 0.55 for the
  two-page case. Two-page case places page 100 at 25% down the viewport.
- Cold jump: page 150, never displayed at that zoom or viewport.
- Cached return: page 150 shown, page 40 shown, then page 150 again.
- macOS 15.7.9, arm64, Qt 6.11.2, frames arriving at roughly 60 Hz.

## Results

The original three-signal experiment used five consecutive runs. Times are
milliseconds after the clip origin was written.

| Scenario | First complete frame | `pageContents` | `tileDrawn` | `visiblePages` |
| --- | --- | --- | --- | --- |
| cold jump | 9.2 - 20.0 | 4.2 - 4.7 | 7.5 - 7.7 | 4.3 - 4.8 |
| cached return | 4.8 - 21.2 | 11.6 - 13.7 | 10.7 - 13.8 | 3.7 - 4.2 |
| two-page viewport | 19.7 - 24.8 | 7.7 - 14.0 | 9.4 - 18.5 | 7.7 - 14.1 |

No signal produced a frame that was still incomplete once it had fired, in any
run. The 250 ms readiness wait from spec section 9 is therefore 10-60x the
observed requirement on this hardware.

Observations that decide between the signals:

- `pageContents` is the latest firing of the three. On cached returns it fired
  9-12 ms after the first frame was already complete, so it is conservative:
  it delays the reveal slightly, and no frame was ever revealed early.
- `visiblePages` fires first, but it is geometric. It states that PDFKit lists
  a page as visible, not that the page has a drawable representation. Its clean
  record here is bounded by the 16.7 ms capture granularity, so it is not
  evidence of drawability.
- `tileDrawn` fired in every run, including cached returns, because PDFKit
  recreates page views when they return to the viewport. It cannot be relied on
  in the negative direction: a page that PDFKit keeps drawn produces no callback
  at all, so the check would burn the whole timeout and then report failure for
  a view that is already correct.

## Resolution

Use `drawablePages` as the handoff readiness signal. Subsequent adapter runs
exposed a false negative in `pageContents`: after low-zoom handoffs, PDFKit
completed tile draws for the visible pages while their layer `contents` remained
nil. Reapplying the same clip origin did not change that evidence, so both
attempts timed out despite the completed draws.

The combined signal checks each page separately, accepting either retained
contents (including cached pages with no new draw callback) or a completed draw
since the current attempt began:

1. Reset draw evidence, then write the target clip origin. Preserve that evidence
   on the single retry of the same target; PDFKit may finish a draw between the
   timeout and the retry callback.
2. Once per run-loop turn, require that every page intersecting the viewport has
   a PDFKit page layer whose subtree holds image contents, or completed a tile
   draw since the probe reset.
3. Verify the evidence still belongs to the active attempt, generation, document
   revision, layout, and target clip origin, then add one run-loop turn and hide
   the preview. This is the readiness check described in spec section 9.
4. Keep the 250 ms per-attempt timeout and the single retry unchanged.

Reading PDFKit's page layers once per attempt is not the behaviour section 16
removes; that is the KVO watch on `contents`/`sublayers` that reacts to every
tile change. The probe installs no observers.

The probe is shared per PDFView so diagnostic callers cannot replace the
production draw callback. The frame-capture test checks `drawablePages` against
the same 250 ms budget and presented-frame oracle. It also verifies that
offscreen pages, incomplete visible-page evidence, and draws preceding a reset
cannot satisfy the combined signal without retained contents.

## Limits of this evidence

- Capture granularity is one frame (~16.7 ms). A blank frame presented and
  replaced inside one display interval cannot be observed, by this harness or by
  a person.
- The large manuals are not covered yet. On documents above the 4000-page gate
  the legacy `NativePageLayers` code injects its own raster into PDFKit's page
  layers, which would satisfy `pageContents` before PDFKit is ready. That code is
  deleted in section 15 step 3, so re-run this test on the ARM manual after the
  cutover and before packaging.
- Inverted appearance, selection, and highlighted find results are not covered.
  The signal reads layer contents, which inversion does not change, but the
  human-facing check in section 14 still applies.
- One machine and one display configuration.

## Running it

```
./build/adapter_test pdfkitReadiness
```

The test prints one line per scenario:

```
handoff cold jump pages=1 frames=29/44 convergence=9.2ms share=0.91
fires[pageContents=4.3ms tileDrawn=7.5ms visiblePages=4.3ms]
falsePositives[pageContents=0 tileDrawn=0 visiblePages=0]
```

`frames` is frames after the move / frames captured. `share` is the lowest
page-background match among the shortest any viewport page achieved once drawn;
a blank page scores near 0, a stale frame scores low, a drawn page above 0.9.
`falsePositives` counts presented frames that were still incomplete at least half
a frame interval after that signal fired.

The test fails when a scenario reaches no complete frame inside 250 ms, when the
resolved signal does not fire inside the same budget, or when a frame is still
incomplete after it fires.
