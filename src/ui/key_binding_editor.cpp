#include "key_binding_editor.h"

#include "app/command_catalog.h"

#include <QContextMenuEvent>
#include <QHBoxLayout>
#include <QKeyEvent>
#include <QKeySequenceEdit>
#include <QLabel>
#include <QLineEdit>
#include <QMenu>
#include <QPushButton>
#include <QScrollArea>
#include <QSet>
#include <QVBoxLayout>

#include <algorithm>
#include <functional>

namespace {
// QKeySequenceEdit only clears through its internal finish delay; route
// Backspace/Delete and an explicit Clear action through the same commit path
// as recording so Settings can persist the unbound command immediately.
class ShortcutEdit final : public QKeySequenceEdit {
  public:
    using QKeySequenceEdit::QKeySequenceEdit;

    std::function<void()> clearRequested;

  protected:
    void keyPressEvent(QKeyEvent *event) override {
        if (event->key() == Qt::Key_Backspace ||
            event->key() == Qt::Key_Delete) {
            event->accept();
            if (keySequence().isEmpty()) return;
            clear();
            if (clearRequested) clearRequested();
            return;
        }
#if QT_VERSION >= QT_VERSION_CHECK(6, 5, 0)
        QKeySequenceEdit::keyPressEvent(event);
#else
        if (event->key() == Qt::Key_Control || event->key() == Qt::Key_Shift ||
            event->key() == Qt::Key_Alt || event->key() == Qt::Key_Meta) {
            event->accept();
            return;
        }
        setKeySequence(QKeySequence(event->keyCombination()));
        event->accept();
        emit editingFinished();
#endif
    }

    void contextMenuEvent(QContextMenuEvent *event) override {
        QMenu menu(this);
        auto *clearAction = menu.addAction(tr("Clear"));
        if (menu.exec(event->globalPos()) != clearAction) return;

        if (!keySequence().isEmpty()) clear();
        if (clearRequested) clearRequested();
    }
};
} // namespace

KeyBindingEditor::KeyBindingEditor(QWidget *parent) : QWidget(parent) {
    auto *outer = new QVBoxLayout(this);
    outer->setContentsMargins(0, 0, 0, 0);
    outer->setSpacing(8);

    filter_ = new QLineEdit(this);
    filter_->setObjectName("shortcutFilter");
    filter_->setPlaceholderText("Filter commands");
    filter_->setClearButtonEnabled(true);
    filter_->setAccessibleName("Filter shortcut commands");
    outer->addWidget(filter_);

    auto *scroll = new QScrollArea(this);
    scroll->setWidgetResizable(true);
    scroll->setFrameShape(QFrame::NoFrame);
    auto *content = new QWidget(scroll);
    content->setObjectName("shortcutList");
    auto *list = new QVBoxLayout(content);
    list->setContentsMargins(0, 0, 0, 0);
    list->setSpacing(6);

    QString category;
    for (const auto &spec : commandSpecs()) {
        if (!spec.configurable) continue;

        if (spec.category != category) {
            category = spec.category;
            if (!list->isEmpty()) list->addSpacing(6);
            auto *heading = new QLabel(category, content);
            QFont font = heading->font();
            font.setBold(true);
            heading->setFont(font);
            list->addWidget(heading);
            groupHeadings_.insert(category, heading);

            if (spec.scope == CommandScope::Document) {
                documentNote_ = new QLabel(
                    "Page keys apply only while the PDF page has focus. "
                    "Linux desktops may reserve Ctrl+Alt+arrow combinations "
                    "for workspace switching; the app cannot override that.",
                    content);
                documentNote_->setWordWrap(true);
                documentNote_->setObjectName("documentKeysNote");
                list->addWidget(documentNote_);
            }
        }

        Row row;
        row.spec = &spec;
        row.container = new QWidget(content);
        row.container->setObjectName("row_" + spec.id);
        auto *rowLayout = new QHBoxLayout(row.container);
        rowLayout->setContentsMargins(0, 0, 0, 0);
        rowLayout->setSpacing(8);

        row.title = new QLabel(spec.title, row.container);
        row.title->setObjectName("title_" + spec.id);
        row.title->setWordWrap(true);
        rowLayout->addWidget(row.title, 1);

        row.unbound = new QLabel("Unbound", row.container);
        row.unbound->setObjectName("unbound_" + spec.id);
        rowLayout->addWidget(row.unbound);

        auto *edit = new ShortcutEdit(row.container);
        edit->setObjectName(editorObjectName(spec.id));
#if QT_VERSION >= QT_VERSION_CHECK(6, 5, 0)
        edit->setMaximumSequenceLength(1);
#endif
        edit->setClearButtonEnabled(true);
        edit->setAccessibleName(spec.title + " shortcut");
        edit->setAccessibleDescription(
            "Click and press one key combination. Use Clear to unbind.");
        edit->setMinimumWidth(150);
        row.editor = edit;
        rowLayout->addWidget(edit);

        row.reset = new QPushButton("Reset", row.container);
        row.reset->setObjectName("shortcutReset_" + spec.id);
        row.reset->setAccessibleName("Reset " + spec.title + " shortcut");
        row.reset->setAutoDefault(false);
        rowLayout->addWidget(row.reset);

        list->addWidget(row.container);
        rows_.insert(spec.id, row);

        const QString id = spec.id;
        connect(edit, &QKeySequenceEdit::editingFinished, this, [this, id] {
            const auto it = rows_.constFind(id);
            if (it == rows_.cend()) return;

            const auto candidate = it->editor->keySequence();
            if (candidate == it->committed) return;
            if (candidate.isEmpty())
                emit bindingCleared(id);
            else
                emit bindingEdited(id, candidate);
        });
        connect(edit, &QKeySequenceEdit::keySequenceChanged, this,
                [this, id] { updateRow(rows_[id]); });
        edit->clearRequested = [this, id] {
            const auto it = rows_.constFind(id);
            if (it == rows_.cend() || it->committed.isEmpty()) return;
            emit bindingCleared(id);
        };
        connect(row.reset, &QPushButton::clicked, this,
                [this, id] { emit resetRequested(id); });
    }

    list->addStretch();
    scroll->setWidget(content);
    outer->addWidget(scroll, 1);

    warnings_ = new QLabel(this);
    warnings_->setObjectName("shortcutWarnings");
    warnings_->setWordWrap(true);
    warnings_->setTextFormat(Qt::PlainText);
    warnings_->hide();
    outer->addWidget(warnings_);

    status_ = new QLabel(this);
    status_->setObjectName("shortcutError");
    status_->setWordWrap(true);
    status_->setTextFormat(Qt::PlainText);
    status_->hide();
    outer->addWidget(status_);

    auto *footer = new QHBoxLayout;
    footer->addStretch();
    resetAll_ = new QPushButton("Reset All", this);
    resetAll_->setObjectName("resetAllShortcuts");
    resetAll_->setAccessibleName("Reset all keyboard shortcuts");
    resetAll_->setAutoDefault(false);
    footer->addWidget(resetAll_);
    outer->addLayout(footer);
    connect(resetAll_, &QPushButton::clicked, this,
            &KeyBindingEditor::resetAllRequested);
    connect(filter_, &QLineEdit::textChanged, this,
            &KeyBindingEditor::filterRows);
}

QString KeyBindingEditor::editorObjectName(const QString &commandId) {
    return "shortcut_" + commandId;
}

void KeyBindingEditor::setBindings(const KeyBindings &bindings,
                                   const QStringList &warnings) {
    bindings_ = bindings;
    for (auto &row : rows_) {
        row.committed = bindings_.primary(row.spec->id);
        // Leave a field being recorded alone; its own commit updates it.
        if (!row.editor->hasFocus()) {
            const QSignalBlocker block(row.editor);
            row.editor->setKeySequence(row.committed);
        }
        updateRow(row);
    }

    warnings_->setText(warnings.join('\n'));
    warnings_->setVisible(!warnings.isEmpty());

    bool anyCustomized = false;
    for (const auto &spec : commandSpecs())
        if (spec.configurable && bindings_.isCustomized(spec.id)) {
            anyCustomized = true;
            break;
        }
    resetAll_->setEnabled(anyCustomized);
}

void KeyBindingEditor::updateRow(Row &row) {
    const auto pending = row.editor->keySequence();
    row.unbound->setVisible(pending.isEmpty());
    row.unbound->setEnabled(false);
    row.reset->setEnabled(bindings_.isCustomized(row.spec->id));
}

void KeyBindingEditor::setStatus(const QString &text) {
    status_->setText(text);
    status_->setStyleSheet(QString());
    status_->setVisible(!text.isEmpty());
}

void KeyBindingEditor::showValidation(const QString &commandId,
                                      const BindingValidation &validation) {
    if (validation.check == BindingCheck::Accepted) {
        setStatus(validation.status);
        return;
    }

    status_->setStyleSheet("color: #b00020;");
    status_->setText(validation.message);
    status_->show();

    const auto it = rows_.constFind(commandId);
    if (it == rows_.cend()) return;
    const QSignalBlocker block(it->editor);
    it->editor->setKeySequence(it->committed);
    updateRow(rows_[commandId]);
}

QKeySequence KeyBindingEditor::sequence(const QString &commandId) const {
    const auto it = rows_.constFind(commandId);
    return it == rows_.cend() ? QKeySequence() : it->editor->keySequence();
}

bool KeyBindingEditor::isRowVisible(const QString &commandId) const {
    const auto it = rows_.constFind(commandId);
    return it != rows_.cend() && !it->container->isHidden();
}

QLabel *KeyBindingEditor::titleLabel(const QString &commandId) const {
    const auto it = rows_.constFind(commandId);
    return it == rows_.cend() ? nullptr : it->title;
}

void KeyBindingEditor::filterRows(const QString &text) {
    const auto needle = text.trimmed();
    QSet<QString> visibleCategories;

    for (auto &row : rows_) {
        const bool visible =
            needle.isEmpty() ||
            row.spec->title.contains(needle, Qt::CaseInsensitive) ||
            row.spec->category.contains(needle, Qt::CaseInsensitive);
        row.container->setVisible(visible);
        if (visible) visibleCategories.insert(row.spec->category);
    }

    for (auto it = groupHeadings_.cbegin(); it != groupHeadings_.cend(); ++it)
        it.value()->setVisible(visibleCategories.contains(it.key()));

    if (documentNote_)
        documentNote_->setVisible(visibleCategories.contains("Page Scrolling"));
}
