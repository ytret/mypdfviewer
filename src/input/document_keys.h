#pragma once

#include <QKeySequence>
#include <QList>
#include <QString>
#include <QVector>

#include <optional>

// Page-surface commands. These are not QActions: an adapter matches its
// resolved table only while the PDF surface owns keyboard focus, so plain
// arrows never fire from a text field or the Contents tree.
enum class DocumentCommand {
    ScrollUp,
    ScrollDown,
    ScrollLeft,
    ScrollRight,
    ScrollPageUp,
    ScrollPageDown,
    ScrollTop,
    ScrollBottom,
};

struct DocumentKeyBinding {
    Qt::Key key = Qt::Key_unknown;
    Qt::KeyboardModifiers modifiers;
    DocumentCommand command = DocumentCommand::ScrollUp;

    bool operator==(const DocumentKeyBinding &) const = default;
};

struct DocumentCommandInfo {
    DocumentCommand command;
    QString id;
    QString title;
    QKeySequence primary;
    QList<QKeySequence> aliases;
};

// Lazily built; QKeySequence construction wants an application and platform
// theme.
const QVector<DocumentCommandInfo> &documentCommandInfos();

QVector<DocumentKeyBinding> defaultDocumentBindings();

// The base-key whitelist: arrows, Page Up/Down, Home, End, Space, F1-F12.
bool isDocumentKey(Qt::Key key);

// Converts a one-chord sequence into an adapter binding. Empty sequences and
// sequences outside the whitelist produce no binding. Keypad is normalized
// away so the Linux event filter and stored bindings agree.
std::optional<DocumentKeyBinding>
documentBindingFor(const QKeySequence &sequence, DocumentCommand command);
