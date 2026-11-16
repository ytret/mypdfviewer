#pragma once

#include "input/document_keys.h"

#include <QHash>
#include <QKeySequence>
#include <QMap>
#include <QString>
#include <QStringList>
#include <QVector>

enum class BindingCheck { Accepted, Unsupported, Reserved, Conflict };

struct BindingValidation {
    BindingCheck check = BindingCheck::Accepted;
    QString conflictId;
    QString message;
    QString status; // Confirmation text for an accepted edit.
};

// A resolved, conflict-free key map. Defaults and aliases come from the
// command catalog; overrides are the stored customizations.
class KeyBindings final {
  public:
    static KeyBindings resolve(const QMap<QString, QKeySequence> &overrides,
                               QStringList &warnings);

    QList<QKeySequence> sequences(const QString &id) const;
    QKeySequence primary(const QString &id) const;
    QKeySequence defaultPrimary(const QString &id) const;
    bool isCustomized(const QString &id) const;
    BindingValidation validate(const QString &id,
                               const QKeySequence &candidate) const;
    QVector<DocumentKeyBinding> documentBindings() const;

    // Accepted and normalized overrides only. Unknown, non-configurable, and
    // rejected entries are gone, so the controller can persist this map.
    QMap<QString, QKeySequence> overrides() const { return overrides_; }

  private:
    struct Resolved {
        QList<QKeySequence> sequences;
        bool customized = false;
    };

    QString ownerOf(const QKeySequence &sequence,
                    const QString &excluding) const;

    QHash<QString, Resolved> commands_;
    QMap<QString, QKeySequence> overrides_;
};
