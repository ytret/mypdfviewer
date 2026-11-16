#pragma once

#include "state/key_bindings.h"

#include <QHash>
#include <QKeySequence>
#include <QList>
#include <QString>
#include <QVector>
#include <QWidget>

struct CommandSpec;

class QLabel;
class QLineEdit;
class QKeySequenceEdit;
class QPushButton;

// The Shortcuts preference page: one single-chord editor per configurable
// command, grouped by category, with Clear/Reset and conflict feedback.
class KeyBindingEditor final : public QWidget {
    Q_OBJECT
  public:
    explicit KeyBindingEditor(QWidget *parent = nullptr);

    void setBindings(const KeyBindings &bindings,
                     const QStringList &warnings);
    void setStatus(const QString &text);
    void showValidation(const QString &commandId,
                        const BindingValidation &validation);

    // Test and accessibility hooks.
    QKeySequence sequence(const QString &commandId) const;
    bool isRowVisible(const QString &commandId) const;
    QLabel *titleLabel(const QString &commandId) const;
    static QString editorObjectName(const QString &commandId);

  signals:
    void bindingEdited(const QString &commandId, const QKeySequence &sequence);
    void bindingCleared(const QString &commandId);
    void resetRequested(const QString &commandId);
    void resetAllRequested();

  private:
    struct Row {
        const CommandSpec *spec = nullptr;
        QWidget *container = nullptr;
        QLabel *title = nullptr;
        QKeySequenceEdit *editor = nullptr;
        QLabel *unbound = nullptr;
        QPushButton *reset = nullptr;
        QKeySequence committed;
    };

    void filterRows(const QString &text);
    void updateRow(Row &row);

    KeyBindings bindings_;
    QHash<QString, Row> rows_;
    QHash<QString, QLabel *> groupHeadings_;
    QLabel *documentNote_ = nullptr;
    QLineEdit *filter_ = nullptr;
    QLabel *warnings_ = nullptr;
    QLabel *status_ = nullptr;
    QPushButton *resetAll_ = nullptr;
};
