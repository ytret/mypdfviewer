#pragma once

#include "input/document_keys.h"

#include <QKeySequence>
#include <QList>
#include <QString>
#include <QVector>

#include <optional>

enum class CommandScope { Application, Window, Document };

struct CommandSpec {
    QString id;
    QString title;
    QString category;
    CommandScope scope = CommandScope::Window;
    QKeySequence defaultPrimary;
    QList<QKeySequence> aliases = {};
    std::optional<DocumentCommand> documentCommand = std::nullopt;
    bool configurable = true;
};

// Catalog order is the menu order and the deterministic conflict-resolution
// order. Built lazily because Qt standard-key resolution needs the platform
// theme; static initialization is too early.
const QVector<CommandSpec> &commandSpecs();
const CommandSpec *commandSpec(const QString &id);

// Platform Preferences key, with the conventional Ctrl+, fallback for
// desktops (and the offscreen platform) that define no binding.
QKeySequence defaultSettingsShortcut();
