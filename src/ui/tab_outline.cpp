// The Contents sidebar: model wiring, the filter box, expansion persistence,
// and keeping the current-section highlight on the deepest visible row.
#include "navigation/outline_model.h"
#include "outline_tree.h"
#include "pdf_view.h"
#include "tab_controller.h"

#include <QApplication>
#include <QCheckBox>
#include <QHeaderView>
#include <QLabel>
#include <QLineEdit>
#include <QScrollBar>
#include <QSplitter>
#include <QStackedLayout>
#include <QTimer>
#include <QTreeView>
#include <QVBoxLayout>

#include <algorithm>

void TabController::focusOutlineSearch() {
    if (!sidebarVisible())
        toggleSidebar();
    else
        sidebar_->show();

    if (view_)
        view_->focusControl(search_);
    else
        search_->setFocus();
    search_->selectAll();
    emit changed();
}

void TabController::setDocumentKeyBindings(
    const QVector<DocumentKeyBinding> &keys) {
    documentKeys_ = keys;
    if (view_) view_->setDocumentKeyBindings(documentKeys_);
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