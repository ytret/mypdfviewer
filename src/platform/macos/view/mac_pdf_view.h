#pragma once

#include "documents/pdf_document.h"
#include "pdf_pane_host.h"
#include "pdf_readiness.h"
#include "pdf_view.h"
#include "platform/macos/rendering/page_raster_source.h"
#include "platform/macos/rendering/preview_host.h"
#include "platform/macos/rendering/resize_preview.h"
#include "read_only_pdf_view.h"
#include "scroll_session.h"

#include <QElapsedTimer>
#include <QTimer>
#include <QWidget>

#include <cstdint>
#include <memory>
#include <optional>

#import <AppKit/AppKit.h>
#import <PDFKit/PDFKit.h>

// macOS adapter: a frozen PDFKit view, an AppKit overlay that owns input, and
// a sibling surface that shows device-resolution rasters while the native
// layout catches up. Implemented across pdf_view.mm (lifecycle and state),
// pdf_view_input.mm (events and gestures) and pdf_view_preview.mm (the sync
// pipeline).
@class ZoomFrameClock;
@class PdfTextSearch;

class MacPdfView final : public PdfView {
  public:
    MacPdfView();
    ~MacPdfView() override;

  private:
    void installNativeView();
    void removeNativeView();

  public:
    bool attachRevision(PdfRevision revision, QString &error) override;
    PdfRevision revision() const override;
    bool isReady() const override;
    ViewState captureState() const override;
    void restoreState(const ViewState &state) override;
    bool navigate(const Destination &destination) override;
    void setZoom(ZoomState zoom) override;
    void setAppearanceMode(AppearanceMode mode) override;
    void setInverted(bool inverted) override;
    void setPointerTool(PointerTool tool) override;
    void
    setDocumentKeyBindings(const QVector<DocumentKeyBinding> &keys) override;
    void setPaneResizeActive(bool active) override;

    void copySelection() override;
    void focusDocument() override;

    void focusControl(QWidget *control) override;

    // Full-text search over PDFKit page text. Matching, the result cap, and
    // highlights are owned here; the shell owns the query and navigation.
    bool supportsTextSearch() const override { return true; }
    void startSearch(const SearchRequest &request) override;
    void cancelSearch() override;
    void setCurrentSearchResult(SearchResultId id, bool reveal) override;
    void clearSearch() override;

  protected:
    void showEvent(QShowEvent *event) override;
    void hideEvent(QHideEvent *event) override;

  private:
    // A settle tick that lands before the deadline retries shortly; input
    // during the retry restarts the timer at the full settle delay anyway.
    static constexpr int settleRetryDelay = 8;
    // A press whose release never arrives (AppKit can swallow a queued pair
    // inside a nested tracking loop) still owes the reader a handoff. Longer
    // than any plausible click and shorter than a stuck preview.
    static constexpr int deferredClickDelay = 400;
    static constexpr int deferredClickAttempts = 5;
    enum class ZoomInput { Wheel, Drag, Pinch };

    struct GestureZoom {
        PDFPage *__strong page;
        NSPoint pagePoint;
        NSPoint windowPoint;
        double target;
        double displayed;
        ZoomInput input;
    };

    void queueGestureZoom(double multiplier, NSPoint windowPoint,
                          ZoomInput input);

    void drawZoomFrame();

    void clearGestureZoom();

    void finishGestureZoom();

    void ensureZoomFrameClock();

    // Composes a zoom jump as an interactive preview before PDFKit lays out.
    // Returns false when the request has to go through a full restore.
    bool previewZoom(ZoomState zoom);

    bool cursorOverPdf(NSPoint point) const;

    bool handlePinch(NSEvent *event);

    bool handleZoomEvent(NSEvent *event);

    void updateChrome();
    void updateDocumentAppearance();
    void clearSearchState();
    void addSearchResults(const QVector<SearchResult> &results,
                          NSArray<PDFSelection *> *selections);
    void syncSearchHighlights();
    void revealSearchResult(SearchResultId id);

    void observe(NSString *name, id object, bool geometry);
    double now() const;
    preview::Size viewport() const;
    double nativeFactor() const;
    preview::Point documentPadding() const;
    NSSize contentSize() const;
    preview::Point nativeOffset() const;
    void observeClip();
    void refreshPreview();
    void beginInput();
    void overlayMoved();
    void setLogicalOffset(preview::Point p);
    void rebuildSurface();
    void moveNative(preview::Point p, bool retry);
    // True while PDFKit still shows the document, scale, and clip origin the
    // current sync targeted.
    bool nativeTargetHeld() const;
    bool nativeReady();

    // A Select Text press reaches PDFView while previews cover it, so the
    // selection starts with the press that follows a scroll. PDFKit hit-tests
    // its own layout, so the native viewport is moved onto the visible content
    // first; the preview stays above it and mirrors the selection until the
    // handoff that follows the gesture.
    bool beginSelectionFromPreview();
    void finishSelectionFromPreview();

    void completeSync(bool ok);
    void finishHandoff();
    void finishNativeHandoff();
    void cancelHandoff();
    // Reader requests (clicks, navigation, zoom, resize) own the handoff.
    // Layout notifications from PDFKit must never start one: the preview
    // already shows the current offset, and ending it would replace the sharp
    // surface the reader is looking at.
    enum class DemandCause { Reader, Layout };
    void demandSync(DemandCause cause = DemandCause::Reader);
    bool routeInput(NSEvent *event);
    void updateNativeAppearance();
    void scheduleUpdate(bool geometry);
    void apply(ViewState state, bool navigate, NSRect composed = NSZeroRect);
    QWidget *container_;
    PdfPaneHost *__strong host_;
    ReadOnlyPDFView *__strong view_;
    NSMutableArray *__strong observers_;
    id __strong zoomEventMonitor_;
    std::optional<double> middleDragY_;
    NSPoint middleDragStart_ = NSZeroPoint;
    std::optional<GestureZoom> gestureZoom_;
    // Set while a jump's composed frame waits for the display.
    bool previewZoomPending_ = false;
    ResizePreview *__strong zoomPreview_;
    ZoomFrameClock *__strong zoomFrame_;
    QTimer zoomIdle_;
    OverlayScrollView *__strong overlay_;
    PreviewHost *__strong preview_;
    PdfReadinessProbe *__strong probe_;
    PDFDocument *__weak expectedDocument_;
    NSPoint expectedOrigin_ = NSZeroPoint, queuedPointer_ = NSZeroPoint;
    double expectedScale_ = 1;
    std::unique_ptr<preview::Geometry> geometry_;
    preview::ScrollSession session_;
    std::unique_ptr<preview::SyncController> sync_;
    std::uint64_t layoutGeneration_ = 0;
    QElapsedTimer clock_;
    QTimer syncTimer_, scrollIdle_, clickWatch_, searchHighlightTimer_;
    int alignmentAttempts_ = 0, clickWatchAttempts_ = 0;
    NSUInteger handoffPageIndex_ = 0;
    NSRect handoffExpected_ = NSZeroRect;
    bool handoffHasTarget_ = false;
    NSEvent *__strong queuedClick_, *__strong queuedRelease_,
        *__strong watchedClick_;
    bool rasterFailure_ = false, pendingDemand_ = false,
         replayingClick_ = false, updatingOverlay_ = false,
         towardFirst_ = false, navigateApplied_ = false,
         selectionFromPreview_ = false, handoffPending_ = false;
    NSView *__weak chromeDocument_;
    NSSize viewportSize_ = NSZeroSize;
    PdfRevision revision_;
    std::optional<ViewState> pending_;
    std::optional<ViewState> resizeState_;
    std::optional<Anchor> appliedAnchor_;
    Anchor requestedAnchor_;
    ZoomState zoom_;
    QVector<DocumentKeyBinding> documentKeys_ = defaultDocumentBindings();
    AppearanceMode appearance_ = AppearanceMode::FollowSystem;
    bool ready_ = false, scheduled_ = false, geometryDirty_ = false,
         applying_ = false;
    bool inverted_ = false, nativeInverted_ = false, chromeDark_ = false;
    PdfTextSearch *__strong searchDriver_;
    NSMutableArray<PDFSelection *> *__strong searchSelections_;
    NSMutableDictionary<NSNumber *, PDFSelection *> *__strong
        searchSelectionsById_;
    SearchResultId currentSearchResult_ = 0;
    NSUInteger searchHighlightCount_ = 0;
    bool searchHighlightsDirty_ = false;
};
