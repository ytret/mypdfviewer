#include "find_bar.h"
#include "navigation/outline_model.h"
#include "navigation/search_session.h"
#include "outline_tree.h"
#include "pdf_file_dialog.h"
#include "pdf_view.h"
#include "tab_controller.h"
#include <QApplication>
#include <QCheckBox>
#include <QFileInfo>
#include <QHBoxLayout>
#include <QHeaderView>
#include <QItemSelectionModel>
#include <QJsonArray>
#include <QJsonDocument>
#include <QKeyEvent>
#include <QLabel>
#include <QLineEdit>
#include <QMouseEvent>
#include <QPushButton>
#include <QScrollBar>
#include <QShortcut>
#include <QShowEvent>
#include <QSplitter>
#include <QStackedLayout>
#include <QStyleHints>
#include <QTimer>
#include <QTreeView>
#include <QVBoxLayout>
#include <algorithm>
#include <tuple>

TabController::TabController(DocumentHandle document,
                             DocumentRegistry &registry, TabId id,
                             bool highlightCurrentSection)
    : id_(id), document_(std::move(document)), registry_(registry),
      highlightCurrentSection_(highlightCurrentSection) {
    findSession_ = new SearchSession(this);
    findTimer_.setSingleShot(true);
    findTimer_.setInterval(200);
    connect(&findTimer_, &QTimer::timeout, this,
            &TabController::startFindSearch);
    connect(findSession_, &SearchSession::changed, this, [this] {
        updateFindUi();
        emit changed();
    });
    connect(findSession_, &SearchSession::currentChanged, this,
            &TabController::showSearchResult);

    auto *outer = new QVBoxLayout(this);
    outer->setContentsMargins(0, 0, 0, 0);

    reloadStatus_ = new QWidget(this);
    reloadStatus_->setSizePolicy(QSizePolicy::Preferred, QSizePolicy::Maximum);
    auto *statusLayout = new QHBoxLayout(reloadStatus_);
    reloadMessage_ = new QLabel(reloadStatus_);
    reloadMessage_->setTextFormat(Qt::PlainText);
    reloadMessage_->setWordWrap(true);
    statusLayout->addWidget(reloadMessage_, 1);
    auto *reloadRetry = new QPushButton("Retry", reloadStatus_);
    auto *reloadLocate = new QPushButton("Locate…", reloadStatus_);
    statusLayout->addWidget(reloadRetry);
    statusLayout->addWidget(reloadLocate);
    connect(reloadRetry, &QPushButton::clicked, this, &TabController::retry);
    connect(reloadLocate, &QPushButton::clicked, this, &TabController::locate);
    outer->addWidget(reloadStatus_);
    reloadStatus_->hide();

    splitter_ = new QSplitter(this);
    outer->addWidget(splitter_, 1);
    sidebar_ = new QWidget(splitter_);
    sidebar_->setMinimumWidth(160);
    auto *sidebarLayout = new QVBoxLayout(sidebar_);
    auto *heading = new QLabel("Contents", sidebar_);
    auto *headingLayout = new QHBoxLayout;
    headingLayout->addWidget(heading);
    headingLayout->addStretch();
    followReading_ = new QCheckBox("Follow reading", sidebar_);
    followReading_->setChecked(true);
    followReading_->setToolTip(
        "Automatically reveal and scroll to the current section while reading");
    headingLayout->addWidget(followReading_);
    sidebarLayout->addLayout(headingLayout);

    search_ = new QLineEdit(sidebar_);
    search_->setPlaceholderText("Filter contents");
    search_->setAccessibleName("Search table of contents");
    search_->setClearButtonEnabled(true);
    sidebarLayout->addWidget(search_);

    tree_ = createOutlineTree(sidebar_);
    tree_->setHeaderHidden(true);
    tree_->setHorizontalScrollMode(QAbstractItemView::ScrollPerPixel);
    tree_->setEditTriggers(QAbstractItemView::NoEditTriggers);
    tree_->setUniformRowHeights(true);
    tree_->setAccessibleName("Table of contents");
    filter_ = new OutlineFilter(this);
    tree_->setModel(filter_);
    tree_->header()->setStretchLastSection(false);
    tree_->header()->setSectionResizeMode(QHeaderView::ResizeToContents);
    // Include expanded rows below the viewport in the scroll range.
    tree_->header()->setResizeContentsPrecision(-1);

    auto *outlineArea = new QWidget(sidebar_);
    auto *outlineLayout = new QStackedLayout(outlineArea);
    outlineLayout->setContentsMargins(0, 0, 0, 0);
    outlineLayout->addWidget(tree_);
    sidebarLayout->addWidget(outlineArea, 1);
    outlineEmpty_ = new QLabel(sidebar_);
    outlineEmpty_->setWordWrap(true);
    outlineEmpty_->setAlignment(Qt::AlignLeft | Qt::AlignTop);
    outlineLayout->addWidget(outlineEmpty_);

    search_->installEventFilter(this);
    tree_->installEventFilter(this);
    tree_->viewport()->installEventFilter(this);
    filterTimer_.setSingleShot(true);
    filterTimer_.setInterval(150);
    connect(&filterTimer_, &QTimer::timeout, this,
            [this] { filterOutline(search_->text()); });
    connect(search_, &QLineEdit::textEdited, this, [this] {
        filterEditPending_ = true;
        filterTimer_.start();
    });
    connect(search_, &QLineEdit::textChanged, this,
            [this](const QString &text) {
                // QLineEdit reports a user edit through textEdited immediately
                // before textChanged. The timer already owns that update. Other
                // changes (restoring a tab, the clear button, Escape) are
                // one-off and apply without delay.
                if (filterEditPending_) {
                    filterEditPending_ = false;
                    return;
                }
                filterOutline(text);
            });
    connect(tree_, &QTreeView::clicked, this, [this] { activateOutline(); });
    connect(followReading_, &QCheckBox::toggled, this, [this](bool follow) {
        if (follow) updateOutline(true);
        emit changed();
    });

    auto *reader = new QWidget(splitter_);
    splitter_->handle(1)->installEventFilter(this);
    splitter_->setStretchFactor(1, 1);
    splitter_->setSizes({260, 840});

    readerLayout_ = new QVBoxLayout(reader);
    readerLayout_->setContentsMargins(0, 0, 0, 0);
    readerLayout_->setSpacing(0);
    auto *readerStack = new QWidget(reader);
    readerLayout_->addWidget(readerStack, 1);
    layout_ = new QStackedLayout(readerStack);
    layout_->setContentsMargins(0, 0, 0, 0);
    failure_ = new QWidget(this);
    auto *failureLayout = new QVBoxLayout(failure_);
    failureLayout->addStretch();
    error_ = new QLabel(failure_);
    error_->setTextFormat(Qt::PlainText);
    error_->setWordWrap(true);
    error_->setAlignment(Qt::AlignCenter);
    error_->setTextInteractionFlags(Qt::TextSelectableByMouse);
    failureLayout->addWidget(error_);

    auto *retry = new QPushButton("Retry", failure_);
    retry->setMaximumWidth(160);
    failureLayout->addWidget(retry, 0, Qt::AlignHCenter);
    auto *locate = new QPushButton("Locate…", failure_);
    locate->setMaximumWidth(160);
    failureLayout->addWidget(locate, 0, Qt::AlignHCenter);
    connect(locate, &QPushButton::clicked, this, &TabController::locate);

    auto *close = new QPushButton("Close Tab", failure_);
    close->setMaximumWidth(160);
    failureLayout->addWidget(close, 0, Qt::AlignHCenter);
    connect(close, &QPushButton::clicked, this, &TabController::closeRequested);
    failureLayout->addStretch();
    layout_->addWidget(failure_);

    connect(retry, &QPushButton::clicked, this, &TabController::retry);
    connect(&registry_, &DocumentRegistry::documentChanged, this,
            [this](DocumentRecord *record) {
                if (record == document_.get()) bindDocument();
            });

    connect(
        &registry_, &DocumentRegistry::revisionStaging, this,
        [this](DocumentRecord *record, PdfRevision candidate, bool &accepted) {
            if (record != document_.get() || !isLoaded()) return;
            stagedReading_ = captureReading();
            if (!view_->attachRevision(candidate, attachError_))
                accepted = false;
            else
                resetFindState();
        });

    connect(
        &registry_, &DocumentRegistry::revisionFinished, this,
        [this](DocumentRecord *record, bool committed) {
            if (record != document_.get() || !stagedReading_) return;
            auto reading = *stagedReading_;
            stagedReading_.reset();
            if (!committed) {
                QString rollbackError;
                if (view_->revision() != document_->revision)
                    view_->attachRevision(document_->revision, rollbackError);
            } else {
                history_.prune(document_->revision->pageCount());
                filter_->setSourceModel(document_->outline.get());
                expansion_.clear();
                filterOutline(search_->text());
            }
            attachError_.clear();
            reading.view.anchor.page =
                std::clamp(reading.view.anchor.page, 0, view_->pageCount() - 1);
            restoreReading(reading);
        });

    connect(qApp->styleHints(), &QStyleHints::colorSchemeChanged, this,
            [this] { applyAppearance(); });

    connect(splitter_, &QSplitter::splitterMoved, this, [this] {
        if (splitter_->sizes().value(0) > 0)
            sidebarWidth_ = splitter_->sizes()[0];
        emit changed();
    });

    const auto outlineChanged = [this] {
        sidebarExpansionDirty_ = true;
        invalidateOutlineWidth();
        // Bulk expansion/collapse emits one signal per row. Refreshing the
        // native window controls and document title for every row can cost
        // much more than changing the tree itself. Keep persistence dirty
        // immediately, but notify the window once after the operation settles.
        if (outlineChangeQueued_) return;
        outlineChangeQueued_ = true;
        QTimer::singleShot(0, this, [this] {
            outlineChangeQueued_ = false;
            // Expansion changes which ancestor is visible. Keep the highlight
            // on the deepest visible row once bulk changes settle.
            updateOutline();
            emit changed();
        });
    };
    connect(tree_, &QTreeView::expanded, this, outlineChanged);
    connect(tree_, &QTreeView::collapsed, this, outlineChanged);
    connect(tree_->verticalScrollBar(), &QScrollBar::valueChanged, this,
            [this] { emit changed(); });

    bindDocument();
}

void TabController::bindDocument() {
    if (document_->revision) {
        if (!view_) {
            view_ = createPdfView().release();
            layout_->addWidget(view_);
            connect(view_, &PdfView::filesDropped, this,
                    &TabController::filesDropped);
            connect(view_, &PdfView::stateChanged, this, [this] {
                updateOutline();
                emit changed();
            });
            connect(view_, &PdfView::navigationRequested, this,
                    [this](Destination destination,
                           Qt::KeyboardModifiers modifiers) {
                        navigate(destination, modifiers);
                    });
            connect(view_, &PdfView::searchResultsAdded, findSession_,
                    &SearchSession::addResults);
            connect(view_, &PdfView::searchFinished, findSession_,
                    &SearchSession::finish);
            connect(view_, &PdfView::searchFailed, findSession_,
                    &SearchSession::fail);
            findEscape_ = new QShortcut(QKeySequence(Qt::Key_Escape), view_);
            findEscape_->setContext(Qt::WidgetWithChildrenShortcut);
            findEscape_->setEnabled(false);
            connect(findEscape_, &QShortcut::activated, this, [this] {
                if (findVisible()) closeFind();
            });
        }

        if (view_->revision() != document_->revision) {
            if (view_->revision()) state_ = view_->captureState();
            if (view_->attachRevision(document_->revision, attachError_)) {
                resetFindState();
                filter_->setSourceModel(document_->outline.get());
                filterOutline(search_->text());
                view_->restoreState(state_);
                applyAppearance();
                restoreSidebar();
            }
        }
    }

    reloadStatus_->setVisible(isLoaded() && !document_->error.isEmpty());
    if (isLoaded() && !document_->error.isEmpty())
        reloadMessage_->setText(
            "Could not update this PDF. Keeping the previous version.\n" +
            document_->error);

    if (isLoaded()) {
        layout_->setCurrentWidget(view_);
    } else {
        error_->setText(QString("Cannot open %1\n\n%2\n\n%3")
                            .arg(title(), error(), document_->path));
        layout_->setCurrentWidget(failure_);
    }

    if (!document_->revision) filterOutline(search_->text());
    emit changed();
}

bool TabController::isLoaded() const { return view_ && view_->revision(); }
QString TabController::title() const {
    return QFileInfo(document_->path).fileName();
}
QString TabController::error() const {
    return attachError_.isEmpty() ? document_->error : attachError_;
}
ViewState TabController::captureState() const {
    return isLoaded() ? view_->captureState() : state_;
}
void TabController::restoreState(const ViewState &state) {
    state_ = state;

    if (isLoaded()) {
        view_->restoreState(state);
        view_->setAppearanceMode(state.appearance);
        applyAppearance();
    }

    emit changed();
}
void TabController::retry() {
    if (!attachError_.isEmpty() && document_->error.isEmpty())
        bindDocument();
    else {
        document_->retries = 0;
        registry_.reload(document_);
    }
}
void TabController::focusDocument() {
    if (isLoaded()) view_->focusDocument();
}

bool TabController::navigate(const Destination &destination,
                             Qt::KeyboardModifiers modifiers) {
    if (!isLoaded() || destination.anchor.page < 0 ||
        destination.anchor.page >= view_->pageCount())
        return false;

    if (modifiers.testFlag(Qt::ControlModifier)) {
        emit destinationTabRequested(destination);
        return true;
    }
    const auto departure = captureState();
    if (!view_->navigate(destination)) return false;

    findSession_->markAutoJumpComplete();
    history_.record(departure);
    emit changed();
    return true;
}
bool TabController::enterPage(const QString &input, QString &error) {
    if (!isLoaded()) return false;
    auto page = document_->revision->resolvePage(input, error);
    return page && navigate({{*page, {}}, std::nullopt});
}
void TabController::back() {
    if (!isLoaded()) return;

    const auto current = captureState();
    if (auto state = history_.back(current)) {
        findSession_->markAutoJumpComplete();
        state->appearance = current.appearance;
        restoreState(*state);
    }
    emit changed();
}
void TabController::forward() {
    if (!isLoaded()) return;

    const auto current = captureState();
    if (auto state = history_.forward(current)) {
        findSession_->markAutoJumpComplete();
        state->appearance = current.appearance;
        restoreState(*state);
    }
    emit changed();
}
void TabController::focusOutlineSearch() {
    sidebar_->show();

    if (view_)
        view_->focusControl(search_);
    else
        search_->setFocus();
    search_->selectAll();
    emit changed();
}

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

void TabController::toggleSidebar() {
    if (sidebarVisible() && splitter_->sizes().value(0) > 0)
        sidebarWidth_ = splitter_->sizes()[0];

    sidebar_->setVisible(!sidebarVisible());
    if (sidebarVisible())
        splitter_->setSizes(
            {sidebarWidth_, std::max(200, width() - sidebarWidth_)});
    emit changed();
}
bool TabController::sidebarVisible() const { return !sidebar_->isHidden(); }
bool TabController::outlineFollowsReading() const {
    return followReading_->isChecked();
}
void TabController::setOutlineFollowsReading(bool follow) {
    followReading_->setChecked(follow);
}
void TabController::setHighlightCurrentSection(bool highlight) {
    if (highlightCurrentSection_ == highlight) return;

    highlightCurrentSection_ = highlight;
    if (highlight) updateOutline(true);
}
void TabController::activateOutline() {
    // Enter can arrive while the latest keystrokes are still debounced. Apply
    // them first so the activation uses the results the user is about to see.
    flushOutlineFilter();
    auto *model = document_->outline.get();
    auto *node = model
                     ? model->node(filter_->mapToSource(tree_->currentIndex()))
                     : nullptr;

    if (node && node->destination)
        navigate(*node->destination, QApplication::keyboardModifiers());
}
void TabController::invalidateOutlineWidth() {
    static_cast<OutlineTree *>(tree_)->invalidateColumnWidth();
}

void TabController::flushOutlineFilter() {
    if (!filterTimer_.isActive() && !filterEditPending_) return;

    filterOutline(search_->text());
}

void TabController::filterOutline(const QString &text) {
    // Any direct call supersedes a queued keystroke update.
    filterTimer_.stop();
    filterEditPending_ = false;
    sidebarExpansionDirty_ = true;
    outlineTarget_ = QPersistentModelIndex();
    const bool entering = !filtering_ && !text.isEmpty();
    auto visit = [&](auto &&self, const QModelIndex &parent,
                     auto action) -> void {
        for (int i = 0; i < filter_->rowCount(parent); ++i) {
            auto index = filter_->index(i, 0, parent);
            action(index);
            self(self, index, action);
        }
    };

    if (entering) {
        expansion_.clear();
        visit(visit, {}, [this](const QModelIndex &index) {
            auto *node = document_->outline->node(filter_->mapToSource(index));
            if (tree_->isExpanded(index)) expansion_.insert(node->id);
        });
    }

    filtering_ = !text.isEmpty();
    filter_->setFilterFixedString(text);

    if (filtering_) {
        tree_->expandAll();
        tree_->setCurrentIndex(filter_->index(0, 0));
    } else {
        QModelIndexList expanded;
        visit(visit, {}, [this, &expanded](const QModelIndex &index) {
            auto *node = document_->outline->node(filter_->mapToSource(index));
            if (expansion_.contains(node->id)) expanded.append(index);
        });
        static_cast<OutlineTree *>(tree_)->restoreExpansion(
            std::move(expanded));
        updateOutline();
    }

    invalidateOutlineWidth();
    const bool hasOutline =
        document_->outline && document_->outline->rowCount() > 0;
    outlineEmpty_->setText(hasOutline ? "No matching contents"
                                      : "This PDF has no table of contents");

    auto *outlineLayout =
        qobject_cast<QStackedLayout *>(tree_->parentWidget()->layout());
    outlineLayout->setCurrentWidget(filter_->rowCount() > 0
                                        ? static_cast<QWidget *>(tree_)
                                        : outlineEmpty_);
    emit changed();
}
void TabController::updateOutline(bool force) {
    if (!isLoaded() || filtering_ || !document_->outline) return;

    const bool following = outlineFollowsReading();
    // Highlighting is independent of auto-jumping: the current section stays
    // selected whenever the Settings preference allows it, even with Follow
    // reading off.
    if (!highlightCurrentSection_ && !following) return;

    const auto index = filter_->mapFromSource(
        document_->outline->section(captureState().anchor));
    if (!index.isValid()) {
        if (highlightCurrentSection_)
            tree_->selectionModel()->clearCurrentIndex();
        outlineTarget_ = QPersistentModelIndex();
        return;
    }

    // A row inside a collapsed branch cannot be highlighted. Fall back to its
    // deepest visible ancestor: the shallowest collapsed branch containing the
    // section, or the section itself when it is already visible.
    auto visibleIndex = index;
    for (auto parent = index.parent(); parent.isValid();
         parent = parent.parent()) {
        if (!tree_->isExpanded(parent)) visibleIndex = parent;
    }

    const bool selectionChanged =
        highlightCurrentSection_ &&
        (force || visibleIndex != tree_->currentIndex());
    const bool revealChanged = following && (force || index != outlineTarget_);
    if (!selectionChanged && !revealChanged) return;

    if (revealChanged) {
        // The section matching the reading position is usually nested, and
        // QTreeView cannot scroll to a row inside a collapsed branch. Reveal
        // the branch so the contents panel follows the page instead of
        // silently scrolling to an invisible row.
        for (auto parent = index.parent(); parent.isValid();
             parent = parent.parent()) {
            if (!tree_->isExpanded(parent)) tree_->setExpanded(parent, true);
        }
        // Setting the current index does not move the tree on its own.
        tree_->scrollTo(index, QAbstractItemView::PositionAtCenter);
    }

    if (highlightCurrentSection_) {
        // Revealing expands the branches above the section, so select it
        // rather than the ancestor that was visible beforehand.
        const auto selected = following && revealChanged ? index : visibleIndex;
        if (force || selected != tree_->currentIndex())
            tree_->selectionModel()->setCurrentIndex(
                selected, QItemSelectionModel::ClearAndSelect |
                              QItemSelectionModel::Rows);
    }
    outlineTarget_ = index;
}
bool TabController::eventFilter(QObject *watched, QEvent *event) {
    if (watched == tree_->viewport() &&
        (event->type() == QEvent::MouseButtonPress ||
         event->type() == QEvent::MouseButtonRelease ||
         event->type() == QEvent::MouseButtonDblClick)) {
        auto *mouse = static_cast<QMouseEvent *>(event);
        if (mouse->button() == Qt::MiddleButton) {
            const auto index = tree_->indexAt(mouse->position().toPoint());
            if (event->type() == QEvent::MouseButtonPress) {
                middlePressedOutline_ = index;
            } else {
                const bool activate =
                    event->type() == QEvent::MouseButtonRelease &&
                    index.isValid() && index == middlePressedOutline_;
                middlePressedOutline_ = QPersistentModelIndex();
                if (activate && document_->outline) {
                    const auto *node =
                        document_->outline->node(filter_->mapToSource(index));
                    if (node && node->destination)
                        navigate(*node->destination, Qt::ControlModifier);
                }
            }
            return true;
        }
    }

    if (watched == splitter_->handle(1)) {
        if (view_) {
            switch (event->type()) {
            case QEvent::MouseButtonPress:
            case QEvent::MouseButtonDblClick:
                if (static_cast<QMouseEvent *>(event)->button() ==
                    Qt::LeftButton)
                    view_->setPaneResizeActive(splitter_->opaqueResize());
                break;
            case QEvent::MouseButtonRelease:
                if (static_cast<QMouseEvent *>(event)->button() ==
                    Qt::LeftButton)
                    view_->setPaneResizeActive(false);
                break;
            case QEvent::UngrabMouse:
            case QEvent::Hide:
            case QEvent::WindowDeactivate:
                view_->setPaneResizeActive(false);
                break;
            default:
                break;
            }
        }
        return false;
    }

    if (event->type() == QEvent::KeyPress) {
        auto *key = static_cast<QKeyEvent *>(event);
#ifdef Q_OS_MACOS
        // Qt maps the physical macOS Control key to MetaModifier.
        constexpr auto controlModifier = Qt::MetaModifier;
#else
        constexpr auto controlModifier = Qt::ControlModifier;
#endif
        if (watched == search_ && key->key() == Qt::Key_K &&
            key->modifiers() == controlModifier) {
            const int cursor = search_->cursorPosition();
            search_->setSelection(cursor, search_->text().size() - cursor);
            search_->del();
            return true;
        }

        if (key->key() == Qt::Key_Escape) {
            search_->clear();
            return true;
        }

        if (key->key() == Qt::Key_Return || key->key() == Qt::Key_Enter) {
            activateOutline();
            return true;
        }

        if (watched == search_ &&
            (key->key() == Qt::Key_Down || key->key() == Qt::Key_Up)) {
            flushOutlineFilter();
            if (view_)
                view_->focusControl(tree_);
            else
                tree_->setFocus();
            if (!tree_->currentIndex().isValid())
                tree_->setCurrentIndex(filter_->index(0, 0));
            return true;
        }
    }

    return QWidget::eventFilter(watched, event);
}

void TabController::copyReadingStateFrom(const TabController &source,
                                         bool includeHistory) {
    if (includeHistory) history_ = source.history_;
    sidebarWidth_ = source.sidebarWidth_;
    splitter_->setSizes(source.splitter_->sizes());
    sidebar_->setVisible(source.sidebarVisible());
    setOutlineFollowsReading(source.outlineFollowsReading());
    expansion_ = source.expansion_;

    QSet<quint64> visibleExpansion;
    auto collect = [&](auto &&self, const QModelIndex &parent) -> void {
        for (int i = 0; i < source.filter_->rowCount(parent); ++i) {
            auto index = source.filter_->index(i, 0, parent);
            auto *node = source.document_->outline->node(
                source.filter_->mapToSource(index));
            if (source.tree_->isExpanded(index))
                visibleExpansion.insert(node->id);
            self(self, index);
        }
    };
    collect(collect, {});

    if (!source.filtering_) expansion_ = visibleExpansion;
    filtering_ = source.filtering_;
    search_->setText(source.search_->text());

    if (search_->text().isEmpty()) filterOutline({});
    tree_->collapseAll();
    auto expand = [&](auto &&self, const QModelIndex &parent) -> void {
        for (int i = 0; i < filter_->rowCount(parent); ++i) {
            auto index = filter_->index(i, 0, parent);
            auto *node = document_->outline->node(filter_->mapToSource(index));
            if (visibleExpansion.contains(node->id))
                tree_->setExpanded(index, true);
            self(self, index);
        }
    };
    expand(expand, {});

    auto selection = source.filter_->mapToSource(source.tree_->currentIndex());
    tree_->setCurrentIndex(filter_->mapFromSource(selection));
    const int scroll = source.tree_->verticalScrollBar()->value();
    QTimer::singleShot(0, this, [this, scroll] {
        tree_->verticalScrollBar()->setValue(scroll);
    });
}

void TabController::setAppearance(AppearanceMode mode) {
    state_.appearance = mode;
    if (view_) view_->setAppearanceMode(mode);

    applyAppearance();
    emit changed();
}
void TabController::applyAppearance() {
    if (!isLoaded()) return;

    const auto mode = captureState().appearance;
    view_->setInverted(
        mode == AppearanceMode::Inverted ||
        (mode == AppearanceMode::FollowSystem &&
         qApp->styleHints()->colorScheme() == Qt::ColorScheme::Dark));
}
void TabController::locate() {
    const auto path =
        pdf_dialogs::choosePdf(this, "Locate PDF", document_->path);

    if (!path.isEmpty()) registry_.relocate(document_, path);
}

namespace {
QString outlinePath(QModelIndex index) {
    QJsonArray path;

    while (index.isValid()) {
        path.prepend(QJsonObject{{"row", index.row()},
                                 {"title", index.data().toString()}});
        index = index.parent();
    }

    return QString::fromUtf8(
        QJsonDocument(path).toJson(QJsonDocument::Compact));
}

QModelIndex findOutlinePath(QAbstractItemModel *model, const QString &text) {
    QModelIndex parent;
    if (!model) return {};

    auto json = QJsonDocument::fromJson(text.toUtf8());
    if (!json.isArray() || json.array().isEmpty()) return {};

    for (auto component : json.array()) {
        auto c = component.toObject();
        int row = c["row"].toInt(-1);
        auto next = model->index(row, 0, parent);
        if (!next.isValid() ||
            next.data().toString() != c["title"].toString()) {
            next = {};
            for (int i = 0; i < model->rowCount(parent); ++i) {
                auto candidate = model->index(i, 0, parent);
                if (candidate.data().toString() == c["title"].toString()) {
                    next = candidate;
                    break;
                }
            }
        }
        if (!next.isValid()) return {};

        parent = next;
    }
    return parent;
}
} // namespace

ReadingState TabController::captureReading() const {
    ReadingState result{captureState(), savedSidebar_};
    result.sidebar.insert("followReading", outlineFollowsReading());

    // Keep pending sidebar state intact until a missing document is recovered.
    if (!document_->outline) return result;
    if (sidebarExpansionDirty_) {
        expandedPaths_ = {};
        baselinePaths_ = {};
        auto visit = [&](auto &&self, QModelIndex parent) -> void {
            for (int i = 0; i < document_->outline->rowCount(parent); ++i) {
                auto index = document_->outline->index(i, 0, parent);
                const bool expanded =
                    tree_->isExpanded(filter_->mapFromSource(index));
                const bool baseline =
                    filtering_ &&
                    expansion_.contains(document_->outline->node(index)->id);
                if (expanded || baseline) {
                    const auto path = outlinePath(index);
                    if (expanded) expandedPaths_.append(path);
                    if (baseline) baselinePaths_.append(path);
                }
                self(self, index);
            }
        };

        visit(visit, {});
        sidebarExpansionDirty_ = false;
    }

    result.sidebar = {
        {"followReading", outlineFollowsReading()},
        {"visible", sidebarVisible()},
        {"width", splitter_->sizes().value(0) > 0 ? splitter_->sizes()[0]
                                                  : sidebarWidth_},
        {"filter", search_->text()},
        {"expanded", expandedPaths_},
        {"baseline", filtering_ ? baselinePaths_ : expandedPaths_},
        {"selection", outlinePath(filter_->mapToSource(tree_->currentIndex()))},
        {"scroll", tree_->verticalScrollBar()->value()}};

    return result;
}
void TabController::restoreReading(const ReadingState &state) {
    setOutlineFollowsReading(state.sidebar["followReading"].toBool(true));
    restoreState(state.view);

    savedSidebar_ = state.sidebar;
    restoreSidebar();
}
void TabController::restoreSidebar() {
    if (savedSidebar_.isEmpty()) return;

    sidebarExpansionDirty_ = true;
    const auto s = savedSidebar_;
    setOutlineFollowsReading(s["followReading"].toBool(true));
    sidebar_->setVisible(s["visible"].toBool(true));
    int width = sidebarWidth_ = std::clamp(s["width"].toInt(260), 160, 2000);
    splitter_->setSizes({width, std::max(200, this->width() - width)});

    if (!document_->outline) return;

    expansion_.clear();
    for (auto p : s["baseline"].toArray()) {
        auto index = findOutlinePath(document_->outline.get(), p.toString());
        if (auto *node = document_->outline->node(index))
            expansion_.insert(node->id);
    }

    filtering_ = !s["filter"].toString().isEmpty();
    search_->setText(s["filter"].toString());
    if (!filtering_) filterOutline({});

    QModelIndexList expanded;
    for (auto p : s["expanded"].toArray()) {
        auto index = findOutlinePath(document_->outline.get(), p.toString());
        if (index.isValid()) expanded.append(filter_->mapFromSource(index));
    }
    static_cast<OutlineTree *>(tree_)->restoreExpansion(std::move(expanded));

    auto selected =
        findOutlinePath(document_->outline.get(), s["selection"].toString());
    if (selected.isValid())
        tree_->setCurrentIndex(filter_->mapFromSource(selected));

    QTimer::singleShot(0, this, [this, s] {
        tree_->verticalScrollBar()->setValue(std::max(0, s["scroll"].toInt()));
    });
    savedSidebar_ = {};
}

void TabController::initializeReading(const AppSettings &settings) {
    ReadingState reading;
    reading.view.zoom = {settings.zoom, settings.customZoomPercent / 100.0};
    reading.view.appearance = settings.pageColors;
    reading.sidebar = {{"visible", settings.showContents},
                       {"followReading", settings.followReading}};
    restoreReading(reading);
}
