#include "state/key_bindings.h"

#include "app/command_catalog.h"

#include <QSet>

#include <algorithm>

namespace {
QList<QKeySequence> defaultSequences(const CommandSpec &spec) {
    QList<QKeySequence> result;
    if (!spec.defaultPrimary.isEmpty()) result.append(spec.defaultPrimary);
    result.append(spec.aliases);
    return result;
}

QString nativeText(const QKeySequence &sequence) {
    return sequence.toString(QKeySequence::NativeText);
}

bool isFunctionKey(int key) {
    return key >= Qt::Key_F1 && key <= Qt::Key_F12;
}

bool hasCommandModifier(Qt::KeyboardModifiers modifiers) {
#ifdef Q_OS_MACOS
    return modifiers.testFlag(Qt::ControlModifier);
#else
    return modifiers.testFlag(Qt::ControlModifier) ||
           modifiers.testFlag(Qt::AltModifier);
#endif
}

bool isReservedTraversal(const QKeySequence &sequence) {
    if (sequence.count() != 1) return false;

    const int key = sequence[0].key();
    return key == Qt::Key_Escape || key == Qt::Key_Return ||
           key == Qt::Key_Enter || key == Qt::Key_Tab ||
           key == Qt::Key_Backtab;
}

bool isReservedEditing(const QKeySequence &sequence) {
    static const QList<QKeySequence> reserved{
        QKeySequence(QKeySequence::Copy),
        QKeySequence(QKeySequence::Paste),
        QKeySequence(QKeySequence::Cut),
        QKeySequence(QKeySequence::SelectAll),
        QKeySequence(QKeySequence::Undo),
        QKeySequence(QKeySequence::Redo),
        QKeySequence(QKeySequence::Delete),
        QKeySequence(QKeySequence::Backspace),
    };
    return reserved.contains(sequence);
}
} // namespace

KeyBindings KeyBindings::resolve(const QMap<QString, QKeySequence> &overrides,
                                 QStringList &warnings) {
    KeyBindings result;
    const auto &specs = commandSpecs();

    for (const auto &spec : specs) {
        Resolved resolved;
        resolved.sequences = defaultSequences(spec);
        result.commands_.insert(spec.id, resolved);
    }

    for (auto it = overrides.cbegin(); it != overrides.cend(); ++it) {
        const auto *spec = commandSpec(it.key());
        if (!spec) {
            warnings.append(
                QString("Unknown shortcut command \"%1\" was ignored.")
                    .arg(it.key()));
            continue;
        }
        if (!spec->configurable) {
            warnings.append(
                QString("\"%1\" uses a fixed shortcut; the stored binding for "
                        "\"%2\" was ignored.")
                    .arg(spec->title, it.key()));
            continue;
        }

        auto &resolved = result.commands_[spec->id];
        if (it.value().isEmpty()) {
            if (resolved.sequences.isEmpty()) continue; // Nothing to unbind.
            resolved.sequences.clear();
            resolved.customized = true;
            result.overrides_.insert(spec->id, QKeySequence());
            continue;
        }

        if (it.value() == spec->defaultPrimary) continue;

        resolved.sequences = {it.value()};
        resolved.customized = true;
        result.overrides_.insert(spec->id, it.value());
    }

    // Catalog order makes a hand-edited file deterministic: the first
    // conflicting command keeps its binding, later ones fall back. A
    // customized command's default is vacated, so ownership ignores overrides
    // that have not been settled yet. That lets a settings file swap two
    // defaults directly.
    QSet<QString> settled;
    auto owner = [&](const QKeySequence &sequence,
                     const QString &excluding) -> QString {
        if (sequence.isEmpty()) return {};
        for (const auto &other : specs) {
            if (other.id == excluding) continue;
            const auto &state = result.commands_.value(other.id);
            if (state.customized && !settled.contains(other.id)) continue;
            if (state.sequences.contains(sequence)) return other.id;
        }
        return {};
    };

    for (const auto &spec : specs) {
        auto resolved = result.commands_.find(spec.id);
        if (resolved == result.commands_.end() || !resolved->customized)
            continue;

        QString conflict;
        for (const auto &sequence : resolved->sequences) {
            conflict = owner(sequence, spec.id);
            if (!conflict.isEmpty()) break;
        }
        if (!conflict.isEmpty()) {
            const auto *conflictSpec = commandSpec(conflict);
            warnings.append(
                QString("\"%1\" was reset because its shortcut conflicts "
                        "with \"%2\".")
                    .arg(spec.title,
                         conflictSpec ? conflictSpec->title : conflict));
            result.overrides_.remove(spec.id);

            const auto defaults = defaultSequences(spec);
            const bool free = std::all_of(
                defaults.cbegin(), defaults.cend(),
                [&](const auto &sequence) {
                    return owner(sequence, spec.id).isEmpty();
                });
            resolved->customized = false;
            resolved->sequences = free ? defaults : QList<QKeySequence>{};
        }
        settled.insert(spec.id);
    }

    return result;
}

QList<QKeySequence> KeyBindings::sequences(const QString &id) const {
    return commands_.value(id).sequences;
}

QKeySequence KeyBindings::primary(const QString &id) const {
    return sequences(id).value(0);
}

QKeySequence KeyBindings::defaultPrimary(const QString &id) const {
    const auto *spec = commandSpec(id);
    return spec ? spec->defaultPrimary : QKeySequence();
}

bool KeyBindings::isCustomized(const QString &id) const {
    return commands_.value(id).customized;
}

QString KeyBindings::ownerOf(const QKeySequence &sequence,
                             const QString &excluding) const {
    if (sequence.isEmpty()) return {};

    for (const auto &spec : commandSpecs()) {
        if (spec.id == excluding) continue;
        if (commands_.value(spec.id).sequences.contains(sequence))
            return spec.id;
    }
    return {};
}

BindingValidation KeyBindings::validate(const QString &id,
                                        const QKeySequence &candidate) const {
    BindingValidation result;
    const auto *spec = commandSpec(id);
    if (!spec || !spec->configurable) {
        result.check = BindingCheck::Unsupported;
        result.message = QString("\"%1\" cannot be customized.").arg(id);
        return result;
    }

    if (candidate.isEmpty()) {
        result.status = QString("\"%1\" is now unbound.").arg(spec->title);
        return result;
    }

    if (candidate.count() != 1) {
        result.check = BindingCheck::Unsupported;
        result.message =
            QString("\"%1\" needs a single key combination.")
                .arg(nativeText(candidate));
        return result;
    }

    const auto combination = candidate[0];
    const int key = combination.key();
    const auto modifiers =
        combination.keyboardModifiers() & ~Qt::KeypadModifier;
    const QString text = nativeText(candidate);

    if (spec->documentCommand) {
        if (!isDocumentKey(static_cast<Qt::Key>(key))) {
            result.check = BindingCheck::Unsupported;
            result.message =
                QString("\"%1\" is not a page key. Use an arrow, Page Up or "
                        "Page Down, Home, End, Space, or F1-F12.")
                    .arg(text);
            return result;
        }
    } else {
        if (isReservedTraversal(candidate)) {
            result.check = BindingCheck::Reserved;
            result.message =
                QString("\"%1\" is reserved for navigation and cancel.")
                    .arg(text);
            return result;
        }
        if (spec->id != "edit.copy" && isReservedEditing(candidate)) {
            result.check = BindingCheck::Reserved;
            result.message =
                QString("\"%1\" is reserved for editing text.").arg(text);
            return result;
        }
        if (!isFunctionKey(key) && !hasCommandModifier(modifiers)) {
            result.check = BindingCheck::Unsupported;
#ifdef Q_OS_MACOS
            result.message =
                QString("\"%1\" needs Command or a function key so it does not "
                        "intercept typing.")
                    .arg(text);
#else
            result.message =
                QString("\"%1\" needs Ctrl or Alt, or a function key, so it "
                        "does not intercept typing.")
                    .arg(text);
#endif
            return result;
        }
    }

    const auto conflict = ownerOf(candidate, id);
    if (!conflict.isEmpty()) {
        const auto *owner = commandSpec(conflict);
        result.check = BindingCheck::Conflict;
        result.conflictId = conflict;
        result.message =
            QString("\"%1\" is already used by \"%2\".")
                .arg(text, owner ? owner->title : conflict);
        return result;
    }

    result.status = QString("\"%1\" is now %2.").arg(spec->title, text);
    return result;
}

QVector<DocumentKeyBinding> KeyBindings::documentBindings() const {
    QVector<DocumentKeyBinding> result;

    for (const auto &spec : commandSpecs()) {
        if (!spec.documentCommand) continue;

        for (const auto &sequence : sequences(spec.id)) {
            if (auto binding =
                    documentBindingFor(sequence, *spec.documentCommand))
                result.append(*binding);
        }
    }

    return result;
}
