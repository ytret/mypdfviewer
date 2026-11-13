#pragma once

#include <QPixmap>
#include <QTreeView>
#include <tuple>

// Contents sidebar tree. It caches the measured column width so dragging the
// sidebar or the window does not rescan the whole outline, and on macOS it
// reuses rasterized disclosure arrows.
class OutlineTree final : public QTreeView {
  public:
    using QTreeView::QTreeView;

    void scrollTo(const QModelIndex &index, ScrollHint hint) override;
    int sizeHintForColumn(int column) const override;
    // Call this when rows, their labels or their expansion can have changed.
    void invalidateColumnWidth();
    // Restore arbitrary expansion states without laying out each visible row.
    void restoreExpansion(QModelIndexList indexes);

  protected:
    void mouseDoubleClickEvent(QMouseEvent *event) override;
    void contextMenuEvent(QContextMenuEvent *event) override;
    void changeEvent(QEvent *event) override;
#ifdef Q_OS_MACOS
    void drawBranches(QPainter *painter, const QRect &rect,
                      const QModelIndex &index) const override;
#endif

  private:
    void collapseDescendants(const QModelIndex &index);

    mutable int columnWidth_ = 0;
    mutable bool columnWidthValid_ = false;
    bool columnWidthRefreshQueued_ = false;
#ifdef Q_OS_MACOS
    using BranchKey = std::tuple<const QStyle *, QSize, qint64, qreal, bool>;
    mutable BranchKey branchKey_{};
    mutable QPixmap closedArrow_;
    mutable QPixmap openArrow_;
#endif
};

// Creates the tree with the platform specific item delegate and scroll bar
// already installed.
QTreeView *createOutlineTree(QWidget *parent);
