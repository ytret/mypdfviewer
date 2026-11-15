// Reading state: what a tab persists and restores, and how a restored outline
// path survives a changed tree. The encoding of the view half is in
// documents/pdf_document.h; this file owns the sidebar half.
#include "navigation/outline_model.h"
#include "outline_tree.h"
#include "pdf_view.h"
#include "tab_controller.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLineEdit>
#include <QScrollBar>
#include <QSplitter>
#include <QTimer>
#include <QTreeView>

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
