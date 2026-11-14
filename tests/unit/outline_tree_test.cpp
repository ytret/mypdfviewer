#include "ui/outline_tree.h"

#include <QHeaderView>
#include <QScrollBar>
#include <QStandardItemModel>
#include <QStyledItemDelegate>
#include <QTest>

namespace {
class CountingDelegate final : public QStyledItemDelegate {
  public:
    mutable int measurements = 0;

    QSize sizeHint(const QStyleOptionViewItem &option,
                   const QModelIndex &index) const override {
        ++measurements;
        return QStyledItemDelegate::sizeHint(option, index);
    }
};
} // namespace

class OutlineTreeTest : public QObject {
    Q_OBJECT
  private slots:
    void restoreManyBranches() {
        QStandardItemModel model;
        QModelIndexList expanded;
        constexpr int branches = 120;
        constexpr int children = 20;

        for (int i = 0; i < branches; ++i) {
            auto *branch = new QStandardItem(QString("Section %1").arg(i));
            for (int j = 0; j < children; ++j)
                branch->appendRow(new QStandardItem(QString(200, 'W')));
            model.appendRow(branch);
            expanded.append(branch->index());
        }

        CountingDelegate delegate;
        OutlineTree tree;
        tree.setModel(&model);
        tree.setItemDelegate(&delegate);
        tree.setUniformRowHeights(true);
        tree.header()->setStretchLastSection(false);
        tree.header()->setSectionResizeMode(QHeaderView::ResizeToContents);
        tree.header()->setResizeContentsPrecision(-1);
        connect(&tree, &QTreeView::expanded, &tree,
                [&] { tree.invalidateColumnWidth(); });
        connect(&tree, &QTreeView::collapsed, &tree,
                [&] { tree.invalidateColumnWidth(); });
        tree.resize(300, 500);
        tree.show();
        QCoreApplication::processEvents();
        delegate.measurements = 0;

        tree.restoreExpansion(expanded);
        QCoreApplication::processEvents();

        // Count delegate work instead of relying on machine-specific timing.
        // Repeated full scans while opening siblings make this quadratic.
        QVERIFY2(delegate.measurements < branches * (children + 1) * 4,
                 qPrintable(
                     QString("Measured %1 titles").arg(delegate.measurements)));

        for (const auto &index : expanded)
            QVERIFY(tree.isExpanded(index));
        QCOMPARE(tree.header()->sectionResizeMode(0),
                 QHeaderView::ResizeToContents);
        QVERIFY(tree.horizontalScrollBar()->maximum() > 0);
        const int expandedWidth = tree.columnWidth(0);

        // Replacement also clears old states and recomputes a narrower width.
        tree.restoreExpansion({});
        QCoreApplication::processEvents();

        for (const auto &index : expanded)
            QVERIFY(!tree.isExpanded(index));
        QVERIFY(tree.columnWidth(0) < expandedWidth);
    }
};

QTEST_MAIN(OutlineTreeTest)
#include "outline_tree_test.moc"
