#include "app/command_catalog.h"
#include "input/document_keys.h"
#include "state/key_bindings.h"

#include <QHash>
#include <QSet>
#include <QTest>

namespace {
QKeySequence findDefault(const QString &id) {
    const auto *spec = commandSpec(id);
    return spec ? spec->defaultPrimary : QKeySequence();
}

QStringList defaultTexts(const CommandSpec &spec) {
    QStringList result;
    if (!spec.defaultPrimary.isEmpty())
        result.append(spec.defaultPrimary.toString(QKeySequence::PortableText));
    for (const auto &alias : spec.aliases)
        result.append(alias.toString(QKeySequence::PortableText));
    return result;
}

int bindingCount(const KeyBindings &bindings, DocumentCommand command) {
    int count = 0;
    for (const auto &binding : bindings.documentBindings())
        if (binding.command == command) ++count;
    return count;
}
} // namespace

class KeyBindingsTest final : public QObject {
    Q_OBJECT
  private slots:
    void catalogDefaults() {
        QSet<QString> ids;
        QSet<QString> titles;
        QHash<int, int> documentCounts;

        for (const auto &spec : commandSpecs()) {
            QVERIFY(!spec.id.isEmpty());
            QVERIFY(!spec.title.isEmpty());
            QVERIFY(!spec.category.isEmpty());
            QVERIFY(!ids.contains(spec.id));
            QVERIFY(!titles.contains(spec.title));
            ids.insert(spec.id);
            titles.insert(spec.title);

            if (spec.id.startsWith("app.")) {
                QCOMPARE(spec.scope, CommandScope::Application);
                QVERIFY(spec.configurable || spec.id == "app.quit");
            } else if (spec.documentCommand) {
                QCOMPARE(spec.scope, CommandScope::Document);
                ++documentCounts[int(*spec.documentCommand)];
            } else {
                QCOMPARE(spec.scope, CommandScope::Window);
                QVERIFY(spec.id.startsWith("window.selectTab") ||
                        spec.configurable);
            }
        }

        QCOMPARE(documentCounts.size(), documentCommandInfos().size());
        for (const auto &info : documentCommandInfos()) {
            QCOMPARE(documentCounts.value(int(info.command)), 1);
            const auto *spec = commandSpec(info.id);
            QVERIFY(spec);
            QCOMPARE(spec->title, info.title);
            QCOMPARE(spec->defaultPrimary, info.primary);
            QCOMPARE(spec->aliases, info.aliases);
            QCOMPARE(*spec->documentCommand, info.command);
        }

        // Defaults and aliases are unique across every command, including
        // fixed Quit and Select Tab entries.
        QSet<QString> used;
        for (const auto &spec : commandSpecs()) {
            for (const auto &text : defaultTexts(spec)) {
                QVERIFY2(!used.contains(text),
                         qPrintable(QString("%1 is assigned twice: %2")
                                        .arg(text, spec.id)));
                used.insert(text);
            }
        }

        QStringList warnings;
        const auto bindings = KeyBindings::resolve({}, warnings);
        QVERIFY(warnings.isEmpty());
        for (const auto &spec : commandSpecs()) {
            if (!spec.configurable) continue;
            QStringList sequences = defaultTexts(spec);
            for (const auto &text : sequences) {
                const auto sequence = QKeySequence::fromString(
                    text, QKeySequence::PortableText);
                // Tab-based aliases are catalog defaults but stay reserved
                // for user input with or without modifiers.
                const int key = sequence.isEmpty() ? 0 : sequence[0].key();
                if (key == Qt::Key_Escape || key == Qt::Key_Return ||
                    key == Qt::Key_Enter || key == Qt::Key_Tab ||
                    key == Qt::Key_Backtab)
                    continue;
                const auto validation =
                    bindings.validate(spec.id, sequence);
                QVERIFY2(validation.check == BindingCheck::Accepted,
                         qPrintable(QString("%1 default %2: %3")
                                        .arg(spec.id, text,
                                             validation.message)));
            }
        }

        // The fixed Quit and Select Tab chords stay reserved for their
        // commands.
        const auto quit = QKeySequence(QKeySequence::Quit);
        if (!quit.isEmpty() && commandSpec("app.quit")->configurable == false) {
            const auto validation = bindings.validate("edit.find", quit);
            QCOMPARE(validation.check, BindingCheck::Conflict);
            QCOMPARE(validation.conflictId, QString("app.quit"));
            QVERIFY(validation.message.contains("Quit"));
        }
        const auto select = bindings.validate("edit.find", QKeySequence("Ctrl+3"));
        QCOMPARE(select.check, BindingCheck::Conflict);
        QCOMPARE(select.conflictId, QString("window.selectTab3"));
    }

    void resolveOverrides() {
        QStringList warnings;
        auto bindings = KeyBindings::resolve({}, warnings);
        QVERIFY(warnings.isEmpty());
        QVERIFY(bindings.overrides().isEmpty());
        QCOMPARE(bindings.primary("edit.find"),
                 QKeySequence(QKeySequence::Find));
        QVERIFY(!bindings.isCustomized("edit.find"));
        QCOMPARE(bindings.sequences("view.zoomIn").size(), 2);

        bindings = KeyBindings::resolve(
            {{"view.zoomIn", QKeySequence("Ctrl+Alt+Z")}}, warnings);
        QVERIFY(warnings.isEmpty());
        QCOMPARE(bindings.sequences("view.zoomIn"),
                 QList<QKeySequence>{QKeySequence("Ctrl+Alt+Z")});
        QVERIFY(bindings.isCustomized("view.zoomIn"));
        QVERIFY(bindings.overrides().contains("view.zoomIn"));

        // An override equal to the default is not a customization and is
        // normalized out of the persisted map.
        bindings = KeyBindings::resolve(
            {{"edit.find", QKeySequence(QKeySequence::Find)}}, warnings);
        QVERIFY(warnings.isEmpty());
        QVERIFY(!bindings.isCustomized("edit.find"));
        QVERIFY(bindings.overrides().isEmpty());
        QCOMPARE(bindings.primary("edit.find"),
                 QKeySequence(QKeySequence::Find));

        warnings.clear();
        bindings = KeyBindings::resolve(
            {{"bogus.command", QKeySequence("Ctrl+Alt+Z")}}, warnings);
        QCOMPARE(warnings.size(), 1);
        QVERIFY(warnings.first().contains("bogus.command"));
        QVERIFY(bindings.overrides().isEmpty());

        warnings.clear();
        bindings = KeyBindings::resolve(
            {{"app.quit", QKeySequence("Ctrl+Alt+Z")}}, warnings);
        QCOMPARE(warnings.size(), 1);
        QVERIFY(warnings.first().contains("fixed"));
        QVERIFY(bindings.overrides().isEmpty());
        QCOMPARE(bindings.primary("app.quit"), QKeySequence(QKeySequence::Quit));
    }

    void resolveConflicts() {
        QStringList warnings;

        // Taking another command's default is rejected and the command falls
        // back to its own free default.
        auto bindings = KeyBindings::resolve(
            {{"edit.find", findDefault("edit.findNext")}}, warnings);
        QCOMPARE(warnings.size(), 1);
        QVERIFY(warnings.first().contains("Find Next"));
        QCOMPARE(bindings.primary("edit.find"),
                 QKeySequence(QKeySequence::Find));
        QVERIFY(!bindings.isCustomized("edit.find"));

        // Two overrides claiming one chord resolve in catalog order.
        warnings.clear();
        bindings = KeyBindings::resolve(
            {{"view.zoomIn", QKeySequence("Ctrl+Alt+Z")},
             {"view.zoomOut", QKeySequence("Ctrl+Alt+Z")}},
            warnings);
        QCOMPARE(warnings.size(), 1);
        QCOMPARE(bindings.primary("view.zoomIn"),
                 QKeySequence("Ctrl+Alt+Z"));
        QCOMPARE(bindings.primary("view.zoomOut"),
                 QKeySequence(QKeySequence::ZoomOut));
        QVERIFY(!bindings.isCustomized("view.zoomOut"));

        // A direct swap is accepted.
        warnings.clear();
        bindings = KeyBindings::resolve(
            {{"edit.find", findDefault("edit.findNext")},
             {"edit.findNext", findDefault("edit.find")}},
            warnings);
        QVERIFY(warnings.isEmpty());
        QCOMPARE(bindings.primary("edit.find"),
                 findDefault("edit.findNext"));
        QCOMPARE(bindings.primary("edit.findNext"),
                 findDefault("edit.find"));

        // A rejected command with no default becomes unbound when its
        // default set is empty.
        warnings.clear();
        bindings = KeyBindings::resolve(
            {{"view.zoomIn", QKeySequence("Ctrl+Alt+Z")},
             {"edit.copy", QKeySequence("Ctrl+Alt+Z")},
             {"go.nextPage", QKeySequence("Ctrl+Alt+Z")}},
            warnings);
        QCOMPARE(warnings.size(), 2);
        QCOMPARE(bindings.primary("edit.copy"), QKeySequence("Ctrl+Alt+Z"));
        QCOMPARE(bindings.primary("view.zoomIn"),
                 QKeySequence(QKeySequence::ZoomIn));
        QVERIFY(bindings.primary("go.nextPage").isEmpty());
        QVERIFY(bindings.sequences("go.nextPage").isEmpty());
    }

    void validateWindowKeys() {
        QStringList warnings;
        const auto bindings = KeyBindings::resolve({}, warnings);
        auto check = [&](const QString &id, const QKeySequence &sequence) {
            return bindings.validate(id, sequence);
        };

        auto validation = check("edit.find", QKeySequence("J"));
        QCOMPARE(validation.check, BindingCheck::Unsupported);
        QVERIFY(!validation.message.isEmpty());

        validation = check("edit.find", QKeySequence(Qt::Key_F5));
        QCOMPARE(validation.check, BindingCheck::Accepted);
        QVERIFY(validation.status.contains("F5"));

        const auto commandJ = QKeySequence(Qt::CTRL | Qt::Key_J);
        QCOMPARE(check("edit.find", commandJ).check, BindingCheck::Accepted);

        QCOMPARE(check("edit.find", QKeySequence(Qt::Key_Escape)).check,
                 BindingCheck::Reserved);
        QCOMPARE(check("edit.find", QKeySequence(Qt::Key_Return)).check,
                 BindingCheck::Reserved);
        QCOMPARE(check("edit.find", QKeySequence(Qt::Key_Tab)).check,
                 BindingCheck::Reserved);
        QCOMPARE(check("edit.find", QKeySequence(QKeySequence::SelectAll))
                     .check,
                 BindingCheck::Reserved);
        QCOMPARE(check("edit.find", QKeySequence(QKeySequence::Copy)).check,
                 BindingCheck::Reserved);
        QCOMPARE(check("edit.copy", QKeySequence(QKeySequence::Copy)).check,
                 BindingCheck::Accepted);

        validation = check("edit.find", findDefault("edit.findNext"));
        QCOMPARE(validation.check, BindingCheck::Conflict);
        QCOMPARE(validation.conflictId, QString("edit.findNext"));
        QVERIFY(validation.message.contains("Find Next"));

        validation = check("edit.find", QKeySequence("Ctrl+="));
        QCOMPARE(validation.check, BindingCheck::Conflict);
        QCOMPARE(validation.conflictId, QString("view.zoomIn"));

        validation = check("edit.find", QKeySequence("Ctrl+3"));
        QCOMPARE(validation.check, BindingCheck::Conflict);
        QCOMPARE(validation.conflictId, QString("window.selectTab3"));

        validation = check("edit.find", {});
        QCOMPARE(validation.check, BindingCheck::Accepted);
        QVERIFY(validation.status.contains("unbound"));

        validation = check("app.quit", QKeySequence("Ctrl+Alt+Z"));
        QCOMPARE(validation.check, BindingCheck::Unsupported);
    }

    void validateDocumentKeys() {
        QStringList warnings;
        const auto bindings = KeyBindings::resolve({}, warnings);
        auto check = [&](const QString &id, const QKeySequence &sequence) {
            return bindings.validate(id, sequence);
        };

        QCOMPARE(check("document.scrollDown", QKeySequence("J")).check,
                 BindingCheck::Unsupported);
        QCOMPARE(check("document.scrollDown", QKeySequence("A")).check,
                 BindingCheck::Unsupported);
        QCOMPARE(check("document.scrollDown", QKeySequence(Qt::Key_F5)).check,
                 BindingCheck::Accepted);
        auto left =
            check("document.scrollDown", QKeySequence(Qt::Key_Left));
        QCOMPARE(left.check, BindingCheck::Conflict);
        QCOMPARE(left.conflictId, QString("document.scrollLeft"));
        QCOMPARE(check("document.scrollDown", QKeySequence("Ctrl+Alt+Down"))
                     .check,
                 BindingCheck::Accepted);

        auto validation =
            check("document.scrollDown", QKeySequence("Ctrl+Alt+Left"));
        QCOMPARE(validation.check, BindingCheck::Conflict);
        QCOMPARE(validation.conflictId, QString("go.back"));

        const auto keypad = QKeySequence(Qt::KeypadModifier | Qt::Key_Left);
        const auto binding =
            documentBindingFor(keypad, DocumentCommand::ScrollLeft);
        QVERIFY(binding.has_value());
        QCOMPARE(binding->key, Qt::Key_Left);
        QCOMPARE(binding->modifiers, Qt::KeyboardModifiers());
        QCOMPARE(binding->command, DocumentCommand::ScrollLeft);
    }

    void documentTable() {
        QStringList warnings;
        const auto bindings = KeyBindings::resolve({}, warnings);
        const auto table = bindings.documentBindings();
        QCOMPARE(table.size(), 10); // Eight primaries and two aliases.
        QCOMPARE(bindingCount(bindings, DocumentCommand::ScrollPageDown), 2);
        QCOMPARE(bindingCount(bindings, DocumentCommand::ScrollPageUp), 2);

        auto find = [&](DocumentCommand command, Qt::Key key,
                        Qt::KeyboardModifiers modifiers) {
            for (const auto &binding : table)
                if (binding.command == command && binding.key == key &&
                    binding.modifiers == modifiers)
                    return true;
            return false;
        };
        QVERIFY(find(DocumentCommand::ScrollDown, Qt::Key_Down, {}));
        QVERIFY(find(DocumentCommand::ScrollLeft, Qt::Key_Left, {}));
        QVERIFY(find(DocumentCommand::ScrollPageDown, Qt::Key_Space, {}));
        QVERIFY(find(DocumentCommand::ScrollPageUp, Qt::Key_Space,
                     Qt::ShiftModifier));
        QVERIFY(find(DocumentCommand::ScrollTop, Qt::Key_Home, {}));
        QVERIFY(find(DocumentCommand::ScrollBottom, Qt::Key_End, {}));

        // Unbound document commands disappear from the table.
        const auto unbound = KeyBindings::resolve(
            {{"document.scrollDown", QKeySequence()},
             {"document.scrollLeft", QKeySequence()}},
            warnings);
        QVERIFY(warnings.isEmpty());
        QCOMPARE(unbound.documentBindings().size(), 8);
        QCOMPARE(bindingCount(unbound, DocumentCommand::ScrollDown), 0);
        QCOMPARE(bindingCount(unbound, DocumentCommand::ScrollLeft), 0);

        // A customized primary replaces the default aliases.
        const auto custom = KeyBindings::resolve(
            {{"document.scrollPageDown", QKeySequence(Qt::Key_F5)}},
            warnings);
        QVERIFY(warnings.isEmpty());
        QCOMPARE(custom.documentBindings().size(), 9);
        QCOMPARE(bindingCount(custom, DocumentCommand::ScrollPageDown), 1);
        bool spaceStillPagesDown = false;
        for (const auto &binding : custom.documentBindings())
            if (binding.command == DocumentCommand::ScrollPageDown &&
                binding.key == Qt::Key_Space)
                spaceStillPagesDown = true;
        QVERIFY(!spaceStillPagesDown);
    }
};

QTEST_MAIN(KeyBindingsTest)
#include "key_bindings_test.moc"
