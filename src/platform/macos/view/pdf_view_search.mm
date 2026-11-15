#include "mac_pdf_view.h"

#include "pdf_search.h"
#include "pdf_support.h"
#include "read_only_pdf_view.h"

#include <QPointer>

#include <algorithm>
#include <cmath>

namespace {
// Transform a PDF point to a rotated, top-left crop-box fraction. This mirrors
// the destination conversion in pdf_view.mm so search reveal and outline
// navigation describe the same position.
QPointF searchNormalizedPoint(NSRect box, NSInteger rotation, NSPoint point) {
    double x = (point.x - NSMinX(box)) / box.size.width;
    double y = (point.y - NSMinY(box)) / box.size.height;

    switch ((rotation % 360 + 360) % 360) {
    case 90:
        return {y, x};
    case 180:
        return {1 - x, y};
    case 270:
        return {1 - y, 1 - x};
    default:
        return {x, 1 - y};
    }
}
} // namespace

void MacPdfView::startSearch(const SearchRequest &request) {
    assertGuiThread();

    cancelSearch();
    clearSearchState();

    if (!view_ || !view_.document || request.pattern.isEmpty() ||
        request.maxResults <= 0) {
        emit searchFinished(false);

        return;
    }

    PdfTextSearch *driver =
        [[PdfTextSearch alloc] initWithDocument:view_.document request:request];
    QPointer<MacPdfView> guard(this);
    driver.resultsAdded =
        ^(QVector<SearchResult> results, NSArray<PDFSelection *> *selections) {
          if (!guard) return;
          guard->addSearchResults(results, selections);
        };
    driver.finished = ^(bool truncated) {
      if (!guard) return;
      guard->searchHighlightTimer_.stop();
      guard->searchHighlightsDirty_ = false;
      // Flush any coalesced rectangles before reporting completion so the
      // final status and the last highlights agree.
      guard->syncSearchHighlights();
      emit guard->searchFinished(truncated);
    };
    searchDriver_ = driver;
    [driver start];
}

void MacPdfView::cancelSearch() {
    [searchDriver_ cancel];
    // The driver has no timer left once cancelled, so dropping the last
    // reference here cannot race a callback on the main thread.
    searchDriver_ = nil;
    searchHighlightTimer_.stop();
    searchHighlightsDirty_ = false;
}

void MacPdfView::setCurrentSearchResult(SearchResultId id, bool reveal) {
    assertGuiThread();

    currentSearchResult_ = id;
    syncSearchHighlights();
    if (reveal) revealSearchResult(id);
}

void MacPdfView::clearSearch() {
    assertGuiThread();

    cancelSearch();
    clearSearchState();
}

void MacPdfView::clearSearchState() {
    searchSelections_ = [NSMutableArray new];
    searchSelectionsById_ = [NSMutableDictionary new];
    currentSearchResult_ = 0;
    searchHighlightTimer_.stop();
    searchHighlightsDirty_ = false;
    searchHighlightCount_ = 0;
    if (view_) [view_ setSearchHighlights:@[] current:nil];
    if (preview_)
        [preview_ updateSearchHighlightsFromView:view_
                                      selections:@[]
                                         current:nil];
}

void MacPdfView::addSearchResults(const QVector<SearchResult> &results,
                                  NSArray<PDFSelection *> *selections) {
    if (!searchSelections_) searchSelections_ = [NSMutableArray new];
    if (!searchSelectionsById_)
        searchSelectionsById_ = [NSMutableDictionary new];
    for (int i = 0; i < results.size(); ++i) {
        PDFSelection *selection =
            NSUInteger(i) < selections.count ? selections[i] : nil;
        if (!selection) continue;
        [searchSelections_ addObject:selection];
        searchSelectionsById_[@(results[i].id)] = selection;
    }
    // Highlights must be in place before the shell auto-jumps to the first
    // result, so the reveal lands on a painted match. Later batches within
    // the coalescing window are flushed by the timer.
    if (searchHighlightTimer_.isActive()) {
        searchHighlightsDirty_ = true;
    } else {
        syncSearchHighlights();
        searchHighlightTimer_.start();
    }
    emit searchResultsAdded(results);
}

void MacPdfView::syncSearchHighlights() {
    if (!view_) return;

    PDFSelection *current = currentSearchResult_
                                ? searchSelectionsById_[@(currentSearchResult_)]
                                : nil;
    NSArray<PDFSelection *> *selections =
        searchSelections_ ? searchSelections_ : @[];
    if (selections.count != searchHighlightCount_) {
        searchHighlightCount_ = selections.count;
        [view_ setSearchHighlights:selections current:current];
        if (preview_)
            [preview_ updateSearchHighlightsFromView:view_
                                          selections:selections
                                             current:current];
    } else {
        [view_ setCurrentSearchHighlight:current];
        if (preview_) [preview_ setCurrentSearchHighlight:current];
    }
}

void MacPdfView::revealSearchResult(SearchResultId id) {
    if (!view_ || !view_.document) return;

    PDFSelection *selection = searchSelectionsById_[@(id)];
    if (!selection) return;
    PDFPage *page = selection.pages.firstObject;
    if (!page) return;

    const NSUInteger index = [view_.document indexForPage:page];
    if (index == NSNotFound) return;
    const NSRect box = [page boundsForBox:view_.displayBox];
    const NSRect bounds = [selection boundsForPage:page];
    if (NSIsEmptyRect(box) || NSIsEmptyRect(bounds)) return;

    // Reveal the first bounding rectangle near the viewport's top-left with a
    // small margin, matching the Linux adapter. The shell records the history
    // departure before asking for this, so the adapter never touches history.
    const QPointF point = searchNormalizedPoint(
        box, page.rotation, NSMakePoint(NSMinX(bounds), NSMaxY(bounds)));
    const double margin = 12;
    ViewState state = captureState();
    state.anchor = {int(index),
                    {std::max(0.0, point.x() - margin / box.size.width),
                     std::max(0.0, point.y() - margin / box.size.height)}};
    restoreState(state);
}
