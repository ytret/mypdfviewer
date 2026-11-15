// The find bar: creating it lazily, routing the Cmd+F and F3 shortcuts, and
// mirroring the search session's state into its controls. The session itself
// and the result model live in navigation/search_session.*.
#include "find_bar.h"
#include "navigation/search_session.h"
#include "pdf_view.h"
#include "tab_controller.h"

#include <QApplication>
#include <QLabel>
#include <QLineEdit>
#include <QPushButton>
#include <QScrollBar>
#include <QShortcut>
#include <QShowEvent>
#include <QTimer>
#include <QVBoxLayout>

bool TabController::supportsTextSearch() const {
    return view_ && view_->supportsTextSearch();
}

bool TabController::findVisible() const {
    return findBar_ && findBar_->isVisible();
}

void TabController::ensureFindBar() {
    if (findBar_) return;

    findBar_ = new FindBar(this);
    findBar_->hide();
    readerLayout_->insertWidget(0, findBar_);
    connect(findBar_, &FindBar::queryChanged, this, [this] {
        findTimer_.stop();
        findRestartPending_ = false;
        if (view_) view_->clearSearch();
        findSession_->clear();
        if (!findBar_->query().isEmpty()) {
            findRestartPending_ = true;
            findTimer_.start();
        }
        updateFindUi();
        emit changed();
    });
    connect(findBar_, &FindBar::matchCaseChanged, this, [this] {
        if (findBar_->query().isEmpty()) return;

        findTimer_.stop();
        findRestartPending_ = false;
        if (view_) view_->clearSearch();
        findSession_->clear();
        findRestartPending_ = true;
        findTimer_.start();
        updateFindUi();
        emit changed();
    });
    connect(findBar_, &FindBar::nextRequested, this, [this] {
        if (findRestartPending_)
            startFindSearch();
        else
            findNext();
    });
    connect(findBar_, &FindBar::previousRequested, this, [this] {
        if (findRestartPending_)
            startFindSearch();
        else
            findPrevious();
    });
    connect(findBar_, &FindBar::closeRequested, this,
            &TabController::closeFind);
}

void TabController::showFind() {
    if (!supportsTextSearch() || !isLoaded()) return;

    ensureFindBar();
    const bool wasHidden = !findBar_->isVisible();
    if (wasHidden) {
        findOriginPage_ = captureState().anchor.page;
        findRevealed_ = false;
        findBar_->show();
        if (!findBar_->query().isEmpty()) startFindSearch();
    }
    if (findEscape_) findEscape_->setEnabled(true);

    findBar_->focusQuery();
    // The page owns the first responder while PDFKit is visible. Returning it
    // to the Qt window lets the query field receive typing on macOS.
    if (view_) view_->focusControl(findBar_->queryWidget());
    updateFindUi();
    emit changed();
}

void TabController::closeFind() {
    if (!findBar_) return;

    resetFindState();
    findBar_->hide();
    if (findEscape_) findEscape_->setEnabled(false);
    findRevealed_ = false;
    if (isLoaded())
        view_->focusDocument();
    else
        setFocus();
    updateFindUi();
    emit changed();
}

void TabController::findNext() {
    if (!canFindNext()) return;

    findSession_->next();
}

void TabController::findPrevious() {
    if (!canFindPrevious()) return;

    findSession_->previous();
}

bool TabController::canFindNext() const {
    return supportsTextSearch() && findVisible() && !findRestartPending_ &&
           findBar_ && !findBar_->query().isEmpty() && findSession_->canNext();
}

bool TabController::canFindPrevious() const {
    return supportsTextSearch() && findVisible() && !findRestartPending_ &&
           findBar_ && !findBar_->query().isEmpty() &&
           findSession_->canPrevious();
}

void TabController::resetFindState() {
    findTimer_.stop();
    findRestartPending_ = false;
    if (findSession_) findSession_->clear();
    if (view_ && view_->supportsTextSearch()) view_->clearSearch();
    updateFindUi();
}

void TabController::startFindSearch() {
    findTimer_.stop();
    findRestartPending_ = false;
    if (!findBar_ || findBar_->query().isEmpty() || !supportsTextSearch() ||
        !isLoaded())
        return;

    SearchRequest request;
    request.pattern = findBar_->query();
    request.matchCase = findBar_->matchCase();
    request.originPage = findOriginPage_;
    request.maxResults = 1000;
    findSession_->start(request);
    view_->startSearch(request);
    updateFindUi();
    emit changed();
}

void TabController::updateFindUi() {
    if (!findBar_) return;

    findBar_->setStatus(findSession_->statusText());
    const bool enabled = canFindNext();
    findBar_->setNavigationEnabled(enabled, enabled);
}

void TabController::showSearchResult(SearchResultId id, bool reveal) {
    if (!view_ || !id) return;

    if (reveal && !findRevealed_) {
        history_.record(captureState());
        findRevealed_ = true;
    }
    view_->setCurrentSearchResult(id, reveal);
    updateFindUi();
    emit changed();
}

void TabController::showEvent(QShowEvent *event) {
    QWidget::showEvent(event);
    updateFindUi();
}
