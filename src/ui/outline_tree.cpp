#include "outline_tree.h"
#include <QCache>
#include <QContextMenuEvent>
#include <QHeaderView>
#include <QMenu>
#include <QMouseEvent>
#include <QPainter>
#include <QScrollBar>
#include <QStyledItemDelegate>
#include <QTimer>
#include <QWheelEvent>
#include <QWidget>
#include <algorithm>
#include <tuple>

namespace {
#ifdef Q_OS_MACOS
struct OutlineLabel {
    QString text;
    QSize size;
    QFont font;
    qint64 palette;
    qreal scale;
    QStyle::State state;
    QStyleOptionViewItem::ViewItemFeatures features;
    Qt::LayoutDirection direction;
    Qt::TextElideMode elide;
    Qt::Alignment alignment;
    bool operator==(const OutlineLabel &) const = default;
};

size_t qHash(const OutlineLabel &label, size_t seed) {
    return qHashMulti(seed, label.text, label.size, label.font, label.palette,
                      label.scale, label.state.toInt(), label.features.toInt(),
                      label.direction, label.elide, label.alignment.toInt());
}
#endif

#ifdef Q_OS_MACOS
class OutlineScrollBar final : public QScrollBar {
  public:
    using QScrollBar::QScrollBar;

  protected:
    void wheelEvent(QWheelEvent *event) {
        const auto angle = event->angleDelta();
        // Cocoa marks precise scroll events as synthesized by the system.
        // It also estimates pixel deltas for ordinary mouse wheels.
        if (event->source() != Qt::MouseEventSynthesizedBySystem ||
            qAbs(angle.x()) <= qAbs(angle.y()) ||
            (event->modifiers() & (Qt::ControlModifier | Qt::ShiftModifier))) {
            QScrollBar::wheelEvent(event);
            return;
        }

        const int delta = event->pixelDelta().x();
        const int previous = value();
        setValue(previous + (invertedControls() ? -delta : delta));
        event->setAccepted(value() != previous);
    }
};

class OutlineDelegate final : public QStyledItemDelegate {
  public:
    explicit OutlineDelegate(QTreeView *tree) : QStyledItemDelegate(tree) {}

    void paint(QPainter *painter, const QStyleOptionViewItem &option,
               const QModelIndex &index) const override {
        // A window resize can repaint every outline row even when its label
        // and width are unchanged. Reuse the rasterized labels, keeping native
        // selection, focus and hover painting on the normal delegate path.
        if (option.rect.isEmpty() ||
            (option.state & (QStyle::State_Selected | QStyle::State_HasFocus |
                             QStyle::State_MouseOver))) {
            QStyledItemDelegate::paint(painter, option, index);
            return;
        }

        QStyleOptionViewItem item(option);
        initStyleOption(&item, index);
        constexpr auto titleFeatures =
            QStyleOptionViewItem::HasDisplay |
            QStyleOptionViewItem::IsDecoratedRootColumn;
        if ((item.features & ~titleFeatures) ||
            item.backgroundBrush.style() != Qt::NoBrush) {
            QStyledItemDelegate::paint(painter, option, index);
            return;
        }

        const auto *style = item.widget->style();
        if (style_ != style) {
            labels_.clear();
            style_ = style;
        }

        const qreal scale = painter->device()->devicePixelRatioF();
        const OutlineLabel key{item.text,
                               item.rect.size(),
                               item.font,
                               item.palette.cacheKey(),
                               scale,
                               item.state,
                               item.features,
                               item.direction,
                               item.textElideMode,
                               item.displayAlignment};
        if (const auto *label = labels_.object(key)) {
            painter->drawPixmap(item.rect.topLeft(), *label);
            return;
        }

        const auto pixels = item.rect.size() * scale;
        const auto cost = qsizetype(pixels.width()) * pixels.height() * 4;
        if (cost > labels_.maxCost()) {
            QStyledItemDelegate::paint(painter, option, index);
            return;
        }

        QPixmap label(pixels);
        label.setDevicePixelRatio(scale);
        label.fill(Qt::transparent);
        QPainter raster(&label);
        item.rect.moveTopLeft({0, 0});
        style->drawControl(QStyle::CE_ItemViewItem, &item, &raster,
                           item.widget);
        raster.end();

        painter->drawPixmap(option.rect.topLeft(), label);
        labels_.insert(key, new QPixmap(std::move(label)), cost);
    }

  private:
    mutable const QStyle *style_ = nullptr;
    mutable QCache<OutlineLabel, QPixmap> labels_{8 * 1024 * 1024};
};
#endif

} // namespace

#ifdef Q_OS_MACOS
QTreeView *createOutlineTree(QWidget *parent) {
    auto *tree = new OutlineTree(parent);
    tree->setItemDelegate(new OutlineDelegate(tree));
    tree->setHorizontalScrollBar(new OutlineScrollBar(Qt::Horizontal));
    return tree;
}
#else
QTreeView *createOutlineTree(QWidget *parent) {
    return new OutlineTree(parent);
}
#endif

void OutlineTree::scrollTo(const QModelIndex &index, ScrollHint hint) {
    // Following a selection should leave collapsed branches closed.
    if (visualRect(index).isEmpty()) return;

    // Qt scrolls both axes when bringing a row into view.
    auto *bar = horizontalScrollBar();
    const int horizontalPosition = bar->value();
    QTreeView::scrollTo(index, hint);
    bar->setValue(horizontalPosition);
}

void OutlineTree::mouseDoubleClickEvent(QMouseEvent *event) {
    if (event->button() != Qt::LeftButton) {
        event->accept();
        return;
    }

    QTreeView::mouseDoubleClickEvent(event);
}

void OutlineTree::restoreExpansion(QModelIndexList indexes) {
    // Missing-file tabs can have no columns; Qt 6.4 requires a valid section.
    if (header()->count() == 0) return;

    // Each expansion updates scrollbars, which asks a ResizeToContents header
    // to measure the visible titles again. Even hidden descendants can trigger
    // that scan. Keep the current width throughout the batch and measure the
    // completed tree once afterward.
    const auto resizeMode = header()->sectionResizeMode(0);
    header()->setSectionResizeMode(0, QHeaderView::Fixed);
    collapseAll();

    auto depth = [](QModelIndex index) {
        int result = 0;
        for (; index.isValid(); index = index.parent())
            ++result;
        return result;
    };

    // Keep descendants hidden while recording their expansion. Opening their
    // ancestors last reveals the prepared branches in a single layout instead
    // of repeatedly measuring an increasingly large visible tree.
    std::sort(
        indexes.begin(), indexes.end(),
        [&](const auto &a, const auto &b) { return depth(a) > depth(b); });

    for (const auto &index : indexes)
        if (index.isValid()) setExpanded(index, true);

    invalidateColumnWidth();
    header()->setSectionResizeMode(0, resizeMode);
}

void OutlineTree::contextMenuEvent(QContextMenuEvent *event) {
    const QPersistentModelIndex index =
        event->reason() == QContextMenuEvent::Keyboard ? currentIndex()
                                                       : indexAt(event->pos());
    if (!index.isValid()) return;

    auto *menu = new QMenu(this);
    menu->setAttribute(Qt::WA_DeleteOnClose);
    const bool expanded = isExpanded(index);
    auto *section = menu->addAction(expanded ? tr("Collapse section")
                                             : tr("Expand section"));
    section->setEnabled(model()->hasChildren(index));
    connect(section, &QAction::triggered, this, [this, index, expanded] {
        if (index.isValid()) setExpanded(index, !expanded);
    });
    for (const bool expand : {true, false}) {
        auto *action = menu->addAction(expand ? tr("Expand subsections")
                                              : tr("Collapse subsections"));
        bool hasSubsections = false;
        for (int row = 0; row < model()->rowCount(index); ++row)
            hasSubsections |=
                model()->hasChildren(model()->index(row, 0, index));
        action->setEnabled(hasSubsections);
        connect(action, &QAction::triggered, this, [this, index, expand] {
            if (!index.isValid()) return;
            // Expanded subsections hidden under a collapsed section would
            // show no effect, so open the section too. Collapsing leaves
            // the section open to show its now collapsed children.
            if (expand) {
                // Batch the layout and scrollbar updates. Expanding rows one
                // at a time repeatedly measures every revealed title through
                // the ResizeToContents header, making large sections quadratic.
                expandRecursively(index);
                return;
            }
            // Hide the descendants before clearing their expansion states so
            // each collapse does not remeasure the remaining visible titles.
            // Restore the section's own state once its children are prepared.
            const bool wasExpanded = isExpanded(index);
            collapse(index);
            collapseDescendants(index);
            if (wasExpanded) this->expand(index);
        });
    }

    const QPersistentModelIndex parent = index.parent();
    auto *collapseParent = menu->addAction(tr("Collapse parent"));
    collapseParent->setEnabled(parent.isValid());
    connect(collapseParent, &QAction::triggered, this, [this, parent] {
        if (!parent.isValid()) return;
        // Leave the parent closed so reopening it reveals collapsed rows.
        collapse(parent);
        collapseDescendants(parent);
    });

    menu->addSeparator();
    connect(menu->addAction(tr("Expand all")), &QAction::triggered, this,
            &QTreeView::expandAll);
    connect(menu->addAction(tr("Collapse all")), &QAction::triggered, this,
            &QTreeView::collapseAll);
    menu->popup(event->globalPos());
    event->accept();
}

// Clears the expansion of every row below index without touching index. Let
// callers close the subtree first so the traversal never remeasures titles
// that the collapse already hid.
void OutlineTree::collapseDescendants(const QModelIndex &index) {
    QList<QModelIndex> pending{index};
    while (!pending.isEmpty()) {
        const auto parent = pending.takeLast();
        for (int row = 0; row < model()->rowCount(parent); ++row) {
            const auto child = model()->index(row, 0, parent);
            // Bulk expansion also records expansion for leaf rows.
            setExpanded(child, false);
            if (model()->hasChildren(child)) pending.append(child);
        }
    }
}

int OutlineTree::sizeHintForColumn(int column) const {
    // Keep short rows clickable across the full sidebar width. The width
    // also covers every expanded row below the viewport so the horizontal
    // scrollbar reaches the longest title. Measuring the rows is
    // proportional to the whole outline, and the header asks for this hint
    // on every resize event, so remember the measured width instead of
    // rescanning while the sidebar or the window is dragged.
    if (!columnWidthValid_) {
        columnWidthValid_ = true;
        columnWidth_ = QTreeView::sizeHintForColumn(column);
    }

    return std::max(viewport()->width(), columnWidth_);
}

// Call this when rows, their labels or their expansion can have changed.
void OutlineTree::invalidateColumnWidth() {
    columnWidthValid_ = false;
    if (columnWidthRefreshQueued_) return;

    columnWidthRefreshQueued_ = true;

    // Recompute once the pending layout has settled so the horizontal
    // scroll range still covers the rows that just appeared.
    QTimer::singleShot(0, this, [this] {
        columnWidthRefreshQueued_ = false;
        if (!columnWidthValid_ && header()) resizeColumnToContents(0);
    });
}

void OutlineTree::changeEvent(QEvent *event) {
    QTreeView::changeEvent(event);
    if (event->type() == QEvent::FontChange ||
        event->type() == QEvent::StyleChange) {
        invalidateColumnWidth();
    }
}

#ifdef Q_OS_MACOS
void OutlineTree::drawBranches(QPainter *painter, const QRect &rect,
                               const QModelIndex &index) const {
    const auto *nativeStyle = style();
    if (nativeStyle->name() != QStringLiteral("macos") ||
        selectionModel()->isSelected(index) || !rootIsDecorated() ||
        rect.width() < indentation() || rect.isEmpty()) {
        QTreeView::drawBranches(painter, rect, index);
        return;
    }

    // The macOS style draws one disclosure arrow for a branch with
    // children. Caching it avoids a native redraw for every visible
    // branch on every resize.
    if (index.flags().testFlag(Qt::ItemNeverHasChildren) ||
        !model()->hasChildren(index))
        return;

    const bool expanded = isExpanded(index);
    const bool rtl = isRightToLeft();
    const QRect indicator(rtl ? rect.left() : rect.right() - indentation() + 1,
                          rect.top(), indentation(), rect.height());
    const qreal scale = painter->device()->devicePixelRatioF();
    const auto key = std::make_tuple(nativeStyle, indicator.size(),
                                     palette().cacheKey(), scale, rtl);
    if (key != branchKey_) {
        branchKey_ = key;
        closedArrow_ = {};
        openArrow_ = {};
    }

    auto &arrow = expanded ? openArrow_ : closedArrow_;
    if (arrow.isNull()) {
        arrow = QPixmap(indicator.size() * scale);
        arrow.setDevicePixelRatio(scale);
        arrow.fill(Qt::transparent);
        QPainter raster(&arrow);
        QStyleOption option;
        option.initFrom(this);
        option.rect = QRect(QPoint(), indicator.size());
        option.state.setFlag(QStyle::State_Children);
        option.state.setFlag(QStyle::State_Open, expanded);
        nativeStyle->drawPrimitive(QStyle::PE_IndicatorBranch, &option, &raster,
                                   this);
    }

    painter->drawPixmap(indicator.topLeft(), arrow);
}
#endif
