#include "input/document_keys.h"

#include <algorithm>
#include <iterator>

namespace {
QVector<DocumentCommandInfo> buildDocumentCommands() {
    return {
        {DocumentCommand::ScrollUp, "document.scrollUp", "Scroll Up",
         QKeySequence(Qt::Key_Up), {}},
        {DocumentCommand::ScrollDown, "document.scrollDown", "Scroll Down",
         QKeySequence(Qt::Key_Down), {}},
        {DocumentCommand::ScrollLeft, "document.scrollLeft", "Scroll Left",
         QKeySequence(Qt::Key_Left), {}},
        {DocumentCommand::ScrollRight, "document.scrollRight", "Scroll Right",
         QKeySequence(Qt::Key_Right), {}},
        {DocumentCommand::ScrollPageUp, "document.scrollPageUp",
         "Scroll Page Up", QKeySequence(Qt::Key_PageUp),
         {QKeySequence("Shift+Space")}},
        {DocumentCommand::ScrollPageDown, "document.scrollPageDown",
         "Scroll Page Down", QKeySequence(Qt::Key_PageDown),
         {QKeySequence("Space")}},
        {DocumentCommand::ScrollTop, "document.scrollTop", "Scroll to Top",
         QKeySequence(Qt::Key_Home), {}},
        {DocumentCommand::ScrollBottom, "document.scrollBottom",
         "Scroll to Bottom", QKeySequence(Qt::Key_End), {}},
    };
}
} // namespace

const QVector<DocumentCommandInfo> &documentCommandInfos() {
    static const auto infos = buildDocumentCommands();

    return infos;
}

bool isDocumentKey(Qt::Key key) {
    switch (key) {
    case Qt::Key_Left:
    case Qt::Key_Right:
    case Qt::Key_Up:
    case Qt::Key_Down:
    case Qt::Key_PageUp:
    case Qt::Key_PageDown:
    case Qt::Key_Home:
    case Qt::Key_End:
    case Qt::Key_Space:
        return true;
    default:
        return key >= Qt::Key_F1 && key <= Qt::Key_F12;
    }
}

std::optional<DocumentKeyBinding>
documentBindingFor(const QKeySequence &sequence, DocumentCommand command) {
    if (sequence.isEmpty()) return std::nullopt;

    const auto combination = sequence[0];
    if (!isDocumentKey(combination.key())) return std::nullopt;

    return DocumentKeyBinding{combination.key(),
                              combination.keyboardModifiers() &
                                  ~Qt::KeypadModifier,
                              command};
}

QVector<DocumentKeyBinding> defaultDocumentBindings() {
    QVector<DocumentKeyBinding> result;
    for (const auto &info : documentCommandInfos()) {
        auto add = [&](const QKeySequence &sequence) {
            if (auto binding = documentBindingFor(sequence, info.command))
                result.append(*binding);
        };
        add(info.primary);
        std::ranges::for_each(info.aliases, add);
    }

    return result;
}
