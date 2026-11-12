#pragma once
#include "documents/pdf_document.h"
#include <QAbstractItemModel>
#include <QSortFilterProxyModel>

// One immutable tree index per revision; proxies and selections belong to tabs.
class OutlineModel final : public QAbstractItemModel {
  public:
    explicit OutlineModel(PdfRevision revision);
    QModelIndex index(int row, int column,
                      const QModelIndex &parent = {}) const override;
    QModelIndex parent(const QModelIndex &index) const override;
    int rowCount(const QModelIndex &parent = {}) const override;
    int columnCount(const QModelIndex & = {}) const override { return 1; }
    QVariant data(const QModelIndex &index, int role) const override;
    const OutlineNode *node(const QModelIndex &index) const;
    QModelIndex section(const Anchor &anchor) const;

  private:
    struct Entry {
        const OutlineNode *node;
        int parent;
        int row;
        QVector<int> children;
    };
    PdfRevision revision_;
    QVector<Entry> entries_;
};

class OutlineFilter final : public QSortFilterProxyModel {
  public:
    explicit OutlineFilter(QObject *parent = nullptr);
};
