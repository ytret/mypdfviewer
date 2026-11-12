#include "outline_model.h"

OutlineModel::OutlineModel(PdfRevision revision)
    : revision_(std::move(revision)) {
    entries_.append({nullptr, -1, 0, {}});
    auto add = [&](auto &&self, const QVector<OutlineNode> &nodes,
                   int parent) -> void {
        for (int row = 0; row < nodes.size(); ++row) {
            int id = entries_.size();
            entries_.append({&nodes[row], parent, row, {}});
            entries_[parent].children.append(id);
            self(self, nodes[row].children, id);
        }
    };

    add(add, revision_->outline(), 0);
}

QModelIndex OutlineModel::index(int row, int column,
                                const QModelIndex &parent) const {
    if (column != 0 || row < 0 || (parent.isValid() && parent.column() != 0))
        return {};

    int id = parent.isValid() ? int(parent.internalId()) : 0;
    if (row >= entries_[id].children.size()) return {};

    return createIndex(row, column, quintptr(entries_[id].children[row]));
}

QModelIndex OutlineModel::parent(const QModelIndex &index) const {
    if (!index.isValid()) return {};

    int id = entries_[index.internalId()].parent;
    return id <= 0 ? QModelIndex{}
                   : createIndex(entries_[id].row, 0, quintptr(id));
}

int OutlineModel::rowCount(const QModelIndex &parent) const {
    if (parent.isValid() && parent.column() != 0) return 0;

    return entries_[parent.isValid() ? parent.internalId() : 0].children.size();
}

const OutlineNode *OutlineModel::node(const QModelIndex &index) const {
    return index.isValid() ? entries_[index.internalId()].node : nullptr;
}

QVariant OutlineModel::data(const QModelIndex &index, int role) const {
    auto *item = node(index);
    return item && (role == Qt::DisplayRole || role == Qt::ToolTipRole)
               ? QVariant(item->title)
               : QVariant{};
}

QModelIndex OutlineModel::section(const Anchor &anchor) const {
    int best = 0;
    for (int i = 1; i < entries_.size(); ++i) {
        auto d = entries_[i].node->destination;
        if (!d) continue;

        const auto &a = d->anchor;
        if (a.page > anchor.page ||
            (a.page == anchor.page &&
             a.position.y() > anchor.position.y() + 0.01))
            continue;

        if (!best) {
            best = i;
            continue;
        }

        const auto &b = entries_[best].node->destination->anchor;
        if (a.page > b.page ||
            (a.page == b.page && a.position.y() >= b.position.y()))
            best = i;
    }

    return best ? createIndex(entries_[best].row, 0, quintptr(best))
                : QModelIndex{};
}

OutlineFilter::OutlineFilter(QObject *parent) : QSortFilterProxyModel(parent) {
    setFilterCaseSensitivity(Qt::CaseInsensitive);
    setRecursiveFilteringEnabled(true);
    setAutoAcceptChildRows(false);
}
