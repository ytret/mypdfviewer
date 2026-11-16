#pragma once

#include "app/application_controller.h"

#include <QObject>

#include <memory>

// Native PDFKit adapter suite. The slots live in the group files
// (adapter_test_<group>.mm); those files include the shared harness before
// this header so the moc-generated translation unit stays AppKit-free.
class AdapterTest : public QObject {
    Q_OBJECT
    // Match production: one controller and one native default menu per process.
    std::unique_ptr<ApplicationController> application_;
  private slots:
    void textSearchAdapter();
    void textSearchShell();

    void middleZoomPixelHandoff();
    void interactiveZoomKeepsCompletedDetail();
    void interactiveZoomReusesRasterWork();
    void pinchZoomPerformance();
    void toolbarZoomComposesBeforeLayout();
    void zoomScaleReusesVisiblePages();
    void interactiveZoomStaysSharp();
    void interactiveZoomAnchorAndEdges();
    void commandWheelZoom_data();
    void commandWheelZoom();

    void scrollingToMiddleZoom_data();
    void scrollingToMiddleZoom();

    void momentumScrollZoom_data();
    void momentumScrollZoom();

    void lowZoomNativeHandoff_data();
    void lowZoomNativeHandoff();

    void selectionHighlightAfterScroll_data();
    void selectionHighlightAfterScroll();
    void selectionHighlightMatchesAcrossRenderingModes_data();
    void selectionHighlightMatchesAcrossRenderingModes();
    void selectTextStartsFromPreview();
    void selectTextDoubleClickFromPreview();
    void selectTextReplacesSelectionInBounds();
    void overlayScrollLifecycle();
    void pageNumberFollowsWheelScroll();
    void darkPageEdges_data();
    void darkPageEdges();

    void siblingPreviewHost();

    void readingSnapshotLatency();

    void init();
    void initTestCase();
    void cleanup();
    void cleanupTestCase();
    void reloadBannerLayout();
    void reloadVetoStopsWithItsSlot();
    void resizeReadingAnchor();
    void scrollClipsToPane();
    void liveResizeFitWidth();
    void liveResizeManualZoom();
    void resizePixelHandoff();
    void liveResizeContentsDivider();
    void tocResizeDoesNotScanTheWholeOutline();
    void liveResizeFitPage();
    void liveResizeAfterScroll_data();
    void liveResizeAfterScroll();
    void zoomedCropsStaySharp();
    void browseCursorOnFirstOpen();
    void browseCursorAfterFill();
    void selectTextCursorAfterScroll_data();
    void selectTextCursorAfterScroll();
    void browseLinkCursor();
    void browseLinkCursorZoomed();
    void browsePanAfterZoom();
    void aboutDialog();
    void nativeMenuActivation();
    void nativeMenuFollowsDocumentFocus();
    void customMenuShortcutWithNativeFocus();
    void fallbackMenuShortcuts();
    void scrollingPixels();
    void fastInvertedScrolling();
    void sustainedScrolling();

    void scrollingBetweenSwipes();

    void preparedScrollPagePixels_data();
    void preparedScrollPagePixels();

    void pdfkitReadiness();
    void pageLabelMetadata();
    void outlineMetadata();
    void nativeDocumentBackingLifetime();

    void highZoomScrollPreviews();

    void scrollingPastPrefetchedPages();

    void scrollingAcrossPageGap();

    void invertedPageTransitions();
    void lateThumbnail_data();
    void lateThumbnail();
    void pageImageBudget();
    void endTextHandoff();
    void viewportEdgeHandoff_data();
    void viewportEdgeHandoff();
    void fractionalZoomTextHandoff_data();
    void fractionalZoomTextHandoff();
    void highZoomTextHandoff();
    void renderingPixels();
    void imageColorSurfaces();
    void documentColorSurfaces();
    void fileLifecycle();
    void reloadTransactions();
    void largeDocumentOpen();
    void largeDocumentAcceptance();
    void largeDocumentLifecycle();
    void keyboard();
    void middleClickOutline();

    void outlineExpansionMenu();
    void largeOutlineExpansion();

    void outlineFollowsReading();
    void toggleOutlineFollowing();
    void outlineHighlightSetting();
    void readingNavigation();
    void fileDropOverPdfPane();
    void applicationShell();

    void failedOpenAndLifecycle();

    void appearancePersistence();
    void settingsReading();
    void settingsMenu();

    void restorationRecovery();

    void foundation();
};
