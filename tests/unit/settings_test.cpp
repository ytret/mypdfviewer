#include "app/application_controller.h"
#include "app/window_preparation.h"
#include "main_window.h"
#include "state/settings_store.h"
#include "ui/settings_window.h"
#include "ui/tab_controller.h"
#include <QCheckBox>
#include <QComboBox>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QFileOpenEvent>
#include <QJsonDocument>
#include <QJsonObject>
#include <QKeySequenceEdit>
#include <QLabel>
#include <QLineEdit>
#include <QMenu>
#include <QMenuBar>
#include <QPushButton>
#include <QSpinBox>
#include <QTabWidget>
#include <QTemporaryDir>
#include <QTest>

namespace {
int preparedSettings = 0;

void prepared(QWidget *window) {
    if (qobject_cast<SettingsWindow *>(window)) ++preparedSettings;
}

SettingsWindow *settingsWindow() {
    for (auto *widget : QApplication::topLevelWidgets())
        if (auto *window = qobject_cast<SettingsWindow *>(widget))
            return window;
    return nullptr;
}

void writeBytes(const QString &path, const QByteArray &bytes) {
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    QCOMPARE(file.write(bytes), bytes.size());
}
} // namespace

class SettingsTest : public QObject {
    Q_OBJECT
  private slots:
    void storage() {
        QTemporaryDir a, b;
        SettingsStore store(a.path()), isolated(b.path());
        QString error;

        const auto defaults = store.read(error);
        QVERIFY(error.isEmpty());
        QVERIFY(defaults.reopenSession && defaults.restoreReadingState);
        QCOMPARE(defaults.zoom, ZoomMode::FitWidth);
        QCOMPARE(defaults.customZoomPercent, 100);
        QCOMPARE(defaults.pageColors, AppearanceMode::FollowSystem);
        QVERIFY(defaults.showContents && defaults.followReading &&
                defaults.highlightReading);

        AppSettings s{false,
                      false,
                      ZoomMode::Manual,
                      237,
                      AppearanceMode::Inverted,
                      false,
                      false,
                      false};
        QVERIFY(store.write(s, error));
        QCOMPARE(store.read(error), s);
        QCOMPARE(isolated.read(error), defaults);

        s.customZoomPercent = 1000;
        QVERIFY(store.write(s, error));
        QCOMPARE(store.read(error), s);
        QCOMPARE(QDir(a.path()).entryList(QDir::Files),
                 QStringList{"settings-v1.json"});

        const auto valid =
            QJsonDocument::fromJson(SettingsStore::encode(s)).object();
        // Settings written before the highlight preference existed keep their
        // values and default to highlighting the current section.
        auto legacy = valid;
        legacy.remove("highlightReading");
        const auto decoded =
            SettingsStore::decode(QJsonDocument(legacy).toJson(), error);
        QVERIFY(decoded && decoded->highlightReading);
        QCOMPARE(decoded->followReading, s.followReading);
        for (const auto &key : valid.keys()) {
            auto invalid = valid;
            invalid[key] = QJsonValue::Null;
            QVERIFY(
                !SettingsStore::decode(QJsonDocument(invalid).toJson(), error));
        }
        for (const auto &entry :
             QList<QPair<QString, QJsonValue>>{{"schema", 2},
                                               {"schema", 1.1},
                                               {"zoom", -1},
                                               {"zoom", 3},
                                               {"pageColors", 3},
                                               {"customZoomPercent", 9},
                                               {"customZoomPercent", 1001},
                                               {"customZoomPercent", 10.5},
                                               {"showContents", 1}}) {
            auto invalid = valid;
            invalid[entry.first] = entry.second;
            QVERIFY(
                !SettingsStore::decode(QJsonDocument(invalid).toJson(), error));
        }

        for (const auto &bytes :
             {QByteArray("broken"), QByteArray("{\"schema\":2}")}) {
            writeBytes(store.path(), bytes);
            SettingsStore bad(a.path());

            QCOMPARE(bad.read(error), defaults);
            QVERIFY(!error.isEmpty());
            QVERIFY(!bad.writable());
            QVERIFY(!bad.write(s, error));

            QFile file(bad.path());
            QVERIFY(file.open(QIODevice::ReadOnly));
            QCOMPARE(file.readAll(), bytes);
        }
    }

    void atomicFailure() {
        QTemporaryDir temp;
        SettingsStore store(temp.path());
        QString error;

        // A nonempty directory at the destination forces atomic commit to fail.
        QVERIFY(QDir().mkpath(store.path()));
        const auto sentinel = store.path() + "/original";
        writeBytes(sentinel, "preserve me");

        QVERIFY(!store.write({}, error));
        QVERIFY(!error.isEmpty());
        QFile file(sentinel);
        QVERIFY(file.open(QIODevice::ReadOnly));
        QCOMPARE(file.readAll(), QByteArray("preserve me"));
        file.close();
        QVERIFY(QDir(store.path()).removeRecursively());
        QVERIFY(store.write({}, error));
    }

    void startup_data() {
        QTest::addColumn<bool>("session");
        QTest::addColumn<bool>("reading");

        for (bool session : {false, true})
            for (bool reading : {false, true})
                QTest::newRow(
                    qPrintable(QString("%1-%2").arg(session).arg(reading)))
                    << session << reading;
    }
    void startup() {
        QFETCH(bool, session);
        QFETCH(bool, reading);

        QTemporaryDir temp;
        SettingsStore settings(temp.path());
        AppSettings s{
            session, reading, ZoomMode::Manual, 175, AppearanceMode::Normal,
            false,   false};
        QString error;
        QVERIFY(settings.write(s, error));

        ReadingState remembered{
            {{7, {.2, .3}}, {ZoomMode::FitPage, 1}, AppearanceMode::Inverted},
            {{"visible", true},
             {"followReading", true},
             {"filter", "remembered"}}};
        ReadingState perTab = remembered;
        perTab.view.anchor.page = 4;
        SavedDocument d{QUuid::createUuid(),
                        QDir(QFileInfo(temp.path()).canonicalFilePath())
                            .filePath("missing.pdf"),
                        0,
                        0,
                        remembered,
                        2};
        SavedDocument closed{QUuid::createUuid(),
                             QDir(QFileInfo(temp.path()).canonicalFilePath())
                                 .filePath("closed.pdf"),
                             0,
                             0,
                             remembered,
                             1};
        SavedTab t{QUuid::createUuid(), d.id, perTab, 2};
        SavedTab t2{QUuid::createUuid(), d.id, remembered, 1};
        SavedWindow w{
            QUuid::createUuid(), {20, 20, 760, 650}, false, t2.id, {t, t2}};
        StateStore state(temp.path());
        QVERIFY(state.write({{d, closed}, {w}}, error));

        ApplicationController app;
        app.startPersistence(temp.path());
        QCOMPARE(app.settings(), s);
        QCOMPARE(app.windows().size(), 1);
        auto *window = app.windows().first();
        QCOMPARE(window->tabs().size(), session ? 2 : 0);
        auto verifyFresh = [&](TabController *tab) {
            QCOMPARE(tab->captureState().anchor.page, 0);
            QCOMPARE(tab->captureState().zoom.mode, ZoomMode::Manual);
            QCOMPARE(tab->captureState().zoom.factor, 1.75);
            QCOMPARE(tab->captureState().appearance, AppearanceMode::Normal);
            QVERIFY(!tab->sidebarVisible());
            QVERIFY(!tab->outlineFollowsReading());
            QVERIFY(
                tab->captureReading().sidebar["filter"].toString().isEmpty());
        };

        if (session) {
            QCOMPARE(window->id(), w.id);
            QCOMPARE(window->geometry(), w.geometry);
            QCOMPARE(window->tabs()[0]->id(), t.id);
            QCOMPARE(window->activeTab()->id(), t2.id);
            if (reading) {
                QCOMPARE(window->tabs()[0]->captureState().anchor.page, 4);
                QCOMPARE(window->tabs()[1]->captureState().anchor.page, 7);
            } else
                for (auto *tab : window->tabs())
                    verifyFresh(tab);
        }

        // Explicit requests select an existing tab or restore a closed
        // document.
        auto *explicitTab = app.openFile(d.path);
        if (session) QCOMPARE(explicitTab, window->tabs()[0]);
        if (reading)
            QCOMPARE(explicitTab->captureState().anchor.page, session ? 4 : 7);
        else
            verifyFresh(explicitTab);

        auto *closedTab = app.openFile(closed.path);
        if (reading) {
            QCOMPARE(closedTab->captureState().anchor.page, 7);
            QCOMPARE(closedTab->captureState().zoom.mode, ZoomMode::FitPage);
            QCOMPARE(closedTab->captureState().appearance,
                     AppearanceMode::Inverted);
            QCOMPARE(closedTab->captureReading().sidebar["filter"].toString(),
                     QString("remembered"));
        } else
            verifyFresh(closedTab);

        verifyFresh(app.openFile(temp.filePath("fresh.pdf")));

        auto changed = closedTab->captureReading();
        changed.view.anchor.page = 12;
        closedTab->restoreReading(changed);
        s.restoreReadingState = !reading;
        s.customZoomPercent = 250;
        app.updateSettings(s);
        QCOMPARE(closedTab->captureState().anchor.page, 12);
        QCOMPARE(app.openFile(closed.path), closedTab);
        QCOMPARE(closedTab->captureState().anchor.page, 12);

        // Changing restoration policy itself never deletes stored reading
        // history.
        QCOMPARE(state.read(error).documents.size(), 2);
        QCOMPARE(state.read(error).documents[0].resume.view.anchor.page, 7);
    }

    void fileOpenBeforeStartup() {
        QTemporaryDir temp;
        ApplicationController app;
        const auto path = temp.filePath("opened-early.pdf");
        QFileOpenEvent event(path);
        QCoreApplication::sendEvent(qApp, &event);
        // Launch services can deliver the document before the deferred
        // startup has read the session. It must wait rather than create a
        // window against defaults that are not loaded yet.
        QVERIFY(app.windows().isEmpty());

        app.startPersistence(temp.filePath("state"));
        QCOMPARE(app.windows().size(), 1);
        auto *tab = app.windows().first()->activeTab();
        QVERIFY(tab);
        QCOMPARE(QFileInfo(tab->document()->path).fileName(),
                 QString("opened-early.pdf"));
        QVERIFY(!tab->isLoaded());
    }

    void controlsAndSingleton() {
        QTemporaryDir temp;
        ApplicationController app;
        app.startPersistence(temp.path());
        preparedSettings = 0;

        window_preparation::setHook(prepared);
        app.showSettings();
        window_preparation::setHook(nullptr);
        auto *window = settingsWindow();
        QVERIFY(window);
        QCoreApplication::processEvents();

        for (auto *label : window->findChildren<QLabel *>())
            if (label->wordWrap() && label->isVisible())
                QVERIFY(label->height() >=
                        label->heightForWidth(label->width()));

        QVERIFY(!window->parentWidget());
        QVERIFY(!window->isModal());
        QCOMPARE(preparedSettings, 1);

        auto *zoom = window->findChild<QComboBox *>("zoom");
        auto *percent = window->findChild<QSpinBox *>("customZoomPercent");
        QVERIFY(!percent->isVisible());

        zoom->setCurrentIndex(2);
        QVERIFY(percent->isVisible());
        percent->setValue(235);

        auto *contents = window->findChild<QCheckBox *>("showContents");
        auto *follow = window->findChild<QCheckBox *>("followReading");
        auto *highlight = window->findChild<QCheckBox *>("highlightReading");
        QVERIFY(highlight->isChecked());
        contents->setChecked(false);
        QVERIFY(follow->isEnabled());
        follow->setChecked(false);
        highlight->setChecked(false);
        window->findChild<QCheckBox *>("reopenSession")->setChecked(false);
        window->findChild<QCheckBox *>("restoreReadingState")
            ->setChecked(false);
        window->findChild<QComboBox *>("pageColors")->setCurrentIndex(2);

        QCOMPARE(app.settings(),
                 (AppSettings{false, false, ZoomMode::Manual, 235,
                              AppearanceMode::Inverted, false, false, false}));

        SettingsStore store(temp.path());
        QString error;
        QCOMPARE(store.read(error), app.settings());

        zoom->setCurrentIndex(0);
        QVERIFY(!percent->isVisible());
        QCOMPARE(app.settings().customZoomPercent, 235);

        app.showSettings();
        QCOMPARE(settingsWindow(), window);
        window->close();
        app.showSettings();
        QCOMPARE(settingsWindow(), window);

        app.windows().first()->close();
        QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
        QVERIFY(window->isVisible());
        app.showSettings();
        QCOMPARE(settingsWindow(), window);
    }

    void highlightSettingAppliesToOpenTabs() {
        QTemporaryDir temp;
        ApplicationController app;
        app.startPersistence(temp.path());
        auto *tab = app.openFile(temp.filePath("missing.pdf"));
        QVERIFY(tab);
        QVERIFY(tab->highlightsCurrentSection());

        auto settings = app.settings();
        settings.highlightReading = false;
        app.updateSettings(settings);
        QVERIFY(!tab->highlightsCurrentSection());

        SettingsStore store(temp.path());
        QString error;
        QVERIFY(!store.read(error).highlightReading);
        QVERIFY(error.isEmpty());

        settings.highlightReading = true;
        app.updateSettings(settings);
        QVERIFY(tab->highlightsCurrentSection());
    }

    void closeShortcut() {
        QTemporaryDir temp;
        ApplicationController app;
        app.startPersistence(temp.path());
        auto *documentWindow = app.windows().first();
        app.showSettings();
        auto *window = settingsWindow();
        QVERIFY(window);

        QTRY_VERIFY(window->isActiveWindow());
        auto *zoom = window->findChild<QComboBox *>("zoom");
        zoom->setFocus();
        QTRY_VERIFY(zoom->hasFocus());

        QTest::keySequence(zoom, QKeySequence(QKeySequence::Close));
        QTRY_VERIFY(!window->isVisible());
        QVERIFY(documentWindow->isVisible());
        QCOMPARE(app.windows().size(), 1);

        // The reader takes the keyboard back, so the same shortcut now closes
        // the document instead of being swallowed by the hidden panel.
        QTRY_VERIFY(documentWindow->isActiveWindow());
        QTest::keySequence(documentWindow, QKeySequence(QKeySequence::Close));
        QTRY_VERIFY(app.windows().isEmpty());

        app.showSettings();
        QCOMPARE(settingsWindow(), window);
        QVERIFY(window->isVisible());
    }

    void saveErrorAndRetry() {
        QTemporaryDir temp;
        ApplicationController app;
        app.startPersistence(temp.path());
        app.showSettings();
        auto *window = settingsWindow();
        const auto path = temp.filePath("settings-v1.json");
        QVERIFY(QDir().mkpath(path));

        auto *box = window->findChild<QCheckBox *>("showContents");
        box->setChecked(false);
        QVERIFY(!app.settings().showContents);

        auto *error = window->findChild<QLabel *>("settingsError");
        auto *retry = window->findChild<QPushButton *>("retrySettings");
        QVERIFY(error->isVisible());
        QVERIFY(error->text().contains("Could not save settings"));
        QVERIFY(retry->isVisible());

        QVERIFY(QDir(path).removeRecursively());
        retry->click();
        QVERIFY(!error->isVisible());
        QVERIFY(!retry->isVisible());

        QString warning;
        QVERIFY(!SettingsStore(temp.path()).read(warning).showContents);
    }

    void invalidFileWarning() {
        QTemporaryDir temp;
        const auto path = temp.filePath("settings-v1.json");
        writeBytes(path, "broken settings");

        ApplicationController app;
        app.startPersistence(temp.path());
        app.showSettings();
        auto *window = settingsWindow();
        QVERIFY(window->findChild<QLabel *>("settingsError")->isVisible());
        QVERIFY(
            !window->findChild<QPushButton *>("retrySettings")->isVisible());

        window->findChild<QCheckBox *>("showContents")->setChecked(false);
        QVERIFY(!app.settings().showContents);
        QFile file(path);
        QVERIFY(file.open(QIODevice::ReadOnly));
        QCOMPARE(file.readAll(), QByteArray("broken settings"));

        QVERIFY(app.checkpoint()); // A bad preference file cannot block
                                   // checkpoints.
        QVERIFY(QFile::exists(temp.filePath("state-v1.json")));
    }

    void keyBindingStorage() {
        QTemporaryDir temp;
        SettingsStore store(temp.path());
        QString error;

        AppSettings s;
        s.keyBindings = {{"edit.find", QKeySequence("Ctrl+Alt+J")},
                         {"app.newWindow", QKeySequence()},
                         {"bogus.command", QKeySequence("Ctrl+Alt+K")}};
        QVERIFY(store.write(s, error));
        QCOMPARE(store.read(error), s);

        QFile file(store.path());
        QVERIFY(file.open(QIODevice::ReadOnly));
        const auto object = QJsonDocument::fromJson(file.readAll()).object();
        const auto stored = object["keyBindings"].toObject();
        QCOMPARE(stored["edit.find"].toString(), QString("Ctrl+Alt+J"));
        QCOMPARE(stored["app.newWindow"].toString(), QString());
        QCOMPARE(stored["bogus.command"].toString(), QString("Ctrl+Alt+K"));

        // Settings written before bindings existed keep working with no
        // overrides.
        auto legacy = object;
        legacy.remove("keyBindings");
        const auto decoded =
            SettingsStore::decode(QJsonDocument(legacy).toJson(), error);
        QVERIFY(decoded);
        QVERIFY(decoded->keyBindings.isEmpty());

        for (const auto &value : QList<QJsonValue>{
                 QJsonValue::Null, QJsonValue(1), QJsonValue(QString("Ctrl+J")),
                 QJsonValue(QJsonArray{QString("Ctrl+J")})}) {
            auto invalid = object;
            invalid["keyBindings"] = value;
            QVERIFY(
                !SettingsStore::decode(QJsonDocument(invalid).toJson(), error));
        }
        for (const auto &entry : QList<QPair<QString, QJsonValue>>{
                 {"edit.find", QJsonValue(1)},
                 {"edit.find", QJsonValue::Null},
                 {"edit.find", QJsonValue(QString("Ctrl+"))},
                 {"edit.find", QJsonValue(QString("Ctrl+K, Ctrl+C"))}}) {
            auto invalid = object;
            auto bindings = stored;
            bindings[entry.first] = entry.second;
            invalid["keyBindings"] = bindings;
            QVERIFY(
                !SettingsStore::decode(QJsonDocument(invalid).toJson(), error));
        }
    }

    void bindingNormalizationOnLoad() {
        QTemporaryDir temp;
        {
            SettingsStore store(temp.path());
            QString error;
            AppSettings s;
            s.keyBindings = {{"edit.find", QKeySequence(QKeySequence::Find)},
                             {"bogus.command", QKeySequence("Ctrl+Alt+K")}};
            QVERIFY(store.write(s, error));
        }

        ApplicationController app;
        app.startPersistence(temp.path());
        QVERIFY(app.keyBindingWarnings().join('\n').contains("bogus.command"));
        QVERIFY(!app.settings().keyBindings.contains("bogus.command"));
        // An override equal to the default is normalized away.
        QVERIFY(!app.settings().keyBindings.contains("edit.find"));

        QVERIFY(app.saveSettings());
        QString error;
        SettingsStore store(temp.path());
        QVERIFY(store.read(error).keyBindings.isEmpty());
    }

    void shortcutsPage() {
        QTemporaryDir temp;
        ApplicationController app;
        app.startPersistence(temp.path());
        auto *window = app.windows().first();
        app.showSettings();
        auto *settings = settingsWindow();
        QVERIFY(settings);

        auto *tabs = settings->findChild<QTabWidget *>("settingsTabs");
        QVERIFY(tabs);
        QCOMPARE(tabs->count(), 2);
        QCOMPARE(tabs->tabText(1), QString("Shortcuts"));
        tabs->setCurrentIndex(1);

        auto *page = settings->findChild<QWidget *>("shortcutsPage");
        QVERIFY(page && page->isVisible());

        auto *findAction = window->findChild<QAction *>("findAction");
        QVERIFY(findAction);
        QCOMPARE(findAction->shortcuts(),
                 QList<QKeySequence>{QKeySequence(QKeySequence::Find)});

        auto *edit =
            settings->findChild<QKeySequenceEdit *>("shortcut_edit.find");
        QVERIFY(edit);
        QCOMPARE(edit->keySequence(), QKeySequence(QKeySequence::Find));
        QVERIFY(!settings->findChild<QPushButton *>("shortcutReset_edit.find")
                     ->isEnabled());

        edit->setKeySequence(QKeySequence("Ctrl+Alt+J"));
        QMetaObject::invokeMethod(edit, "editingFinished");
        QCOMPARE(findAction->shortcuts(),
                 QList<QKeySequence>{QKeySequence("Ctrl+Alt+J")});
        QCOMPARE(app.keyBindings().primary("edit.find"),
                 QKeySequence("Ctrl+Alt+J"));
        QCOMPARE(app.settings().keyBindings.value("edit.find"),
                 QKeySequence("Ctrl+Alt+J"));
        QVERIFY(settings->findChild<QPushButton *>("shortcutReset_edit.find")
                    ->isEnabled());
        const auto status =
            settings->findChild<QLabel *>("shortcutError")->text();
        QVERIFY(status.contains("Find"));
        QVERIFY(status.contains("now"));

        // The fallback application menu follows the same binding.
        int fallbackCount = 0;
        QList<QMenuBar *> bars;
        for (auto *widget : QApplication::topLevelWidgets())
            if (auto *bar = qobject_cast<QMenuBar *>(widget)) bars.append(bar);
        bars.append(window->menuBar());
        for (auto *bar : bars)
            for (auto *menuAction : bar->actions())
                if (auto *menu = menuAction->menu())
                    for (auto *action : menu->actions())
                        if (action->text() == "Find…") {
                            ++fallbackCount;
                            QCOMPARE(action->shortcuts(),
                                     QList<QKeySequence>{
                                         QKeySequence("Ctrl+Alt+J")});
                        }
        QVERIFY(fallbackCount >= 1);

        // Filtering hides rows by title or category.
        auto *filter = settings->findChild<QLineEdit *>("shortcutFilter");
        QVERIFY(filter);
        filter->setText("Find Next");
        auto *findRow = settings->findChild<QWidget *>("row_edit.find");
        auto *nextRow = settings->findChild<QWidget *>("row_edit.findNext");
        QVERIFY(findRow && nextRow);
        QVERIFY(!findRow->isVisible());
        QVERIFY(nextRow->isVisible());
        filter->clear();

        // Restoring the default returns the action and removes the stored
        // override.
        settings->findChild<QPushButton *>("shortcutReset_edit.find")->click();
        QCOMPARE(findAction->shortcuts(),
                 QList<QKeySequence>{QKeySequence(QKeySequence::Find)});
        QVERIFY(!app.settings().keyBindings.contains("edit.find"));
        QCOMPARE(edit->keySequence(), QKeySequence(QKeySequence::Find));
    }

    void bindingConflict() {
        QTemporaryDir temp;
        ApplicationController app;
        app.startPersistence(temp.path());
        auto *window = app.windows().first();
        app.showSettings();
        auto *settings = settingsWindow();
        settings->findChild<QTabWidget *>("settingsTabs")->setCurrentIndex(1);
        auto *edit =
            settings->findChild<QKeySequenceEdit *>("shortcut_edit.findNext");
        auto *findNextAction = window->findChild<QAction *>("findNextAction");
        QVERIFY(edit && findNextAction);
        const auto previous = findNextAction->shortcuts();

        edit->setKeySequence(QKeySequence(QKeySequence::Find));
        QMetaObject::invokeMethod(edit, "editingFinished");
        auto *error = settings->findChild<QLabel *>("shortcutError");
        QVERIFY(error->isVisible());
        QVERIFY(error->text().contains("Find"));
        QCOMPARE(findNextAction->shortcuts(), previous);
        QCOMPARE(edit->keySequence(), QKeySequence(QKeySequence::FindNext));
        QVERIFY(!app.settings().keyBindings.contains("edit.findNext"));

        // Reserved editing chords are rejected the same way.
        edit->setKeySequence(QKeySequence(QKeySequence::Copy));
        QMetaObject::invokeMethod(edit, "editingFinished");
        QVERIFY(error->text().contains("reserved for editing"));
        QCOMPARE(findNextAction->shortcuts(), previous);
        QVERIFY(!app.settings().keyBindings.contains("edit.findNext"));
    }

    void bindingReset() {
        QTemporaryDir temp;
        ApplicationController app;
        app.startPersistence(temp.path());
        auto *window = app.windows().first();
        app.showSettings();
        auto *settings = settingsWindow();
        settings->findChild<QTabWidget *>("settingsTabs")->setCurrentIndex(1);
        auto *edit =
            settings->findChild<QKeySequenceEdit *>("shortcut_view.zoomIn");
        QAction *action = nullptr;
        for (auto *candidate : window->findChildren<QAction *>())
            if (candidate->text() == "Zoom in") action = candidate;
        const auto defaults = app.keyBindings().sequences("view.zoomIn");
        QCOMPARE(defaults.size(), 2);
        QVERIFY(action);

        edit->setKeySequence(QKeySequence("Ctrl+Alt+Z"));
        QMetaObject::invokeMethod(edit, "editingFinished");
        QCOMPARE(app.keyBindings().sequences("view.zoomIn"),
                 QList<QKeySequence>{QKeySequence("Ctrl+Alt+Z")});
        QVERIFY(!app.keyBindings()
                     .sequences("view.zoomIn")
                     .contains(QKeySequence("Ctrl+=")));

        // Delete in the editor unbinds immediately.
        QTest::keyClick(edit, Qt::Key_Delete);
        QTRY_VERIFY(app.keyBindings().sequences("view.zoomIn").isEmpty());
        QVERIFY(action->shortcuts().isEmpty());
        QVERIFY(app.settings().keyBindings.contains("view.zoomIn"));
        QVERIFY(app.settings().keyBindings.value("view.zoomIn").isEmpty());

        settings->findChild<QPushButton *>("shortcutReset_view.zoomIn")
            ->click();
        QCOMPARE(app.keyBindings().sequences("view.zoomIn"), defaults);
        QCOMPARE(action->shortcuts(), defaults);
        QVERIFY(!app.settings().keyBindings.contains("view.zoomIn"));

        // Reset All restores every override and alias.
        app.setKeyBinding("edit.find", QKeySequence("Ctrl+Alt+J"));
        app.setKeyBinding("go.nextPage", QKeySequence(Qt::Key_F5));
        QVERIFY(!app.keyBindings().overrides().isEmpty());
        settings->findChild<QPushButton *>("resetAllShortcuts")->click();
        QVERIFY(app.keyBindings().overrides().isEmpty());
        QCOMPARE(app.keyBindings().sequences("edit.find"),
                 QList<QKeySequence>{QKeySequence(QKeySequence::Find)});
        QCOMPARE(app.keyBindings().sequences("view.zoomIn"), defaults);
        QVERIFY(app.settings().keyBindings.isEmpty());
    }

    void bindingSurvivesGeneralEdit() {
        QTemporaryDir temp;
        ApplicationController app;
        app.startPersistence(temp.path());
        app.setKeyBinding("edit.find", QKeySequence("Ctrl+Alt+J"));

        auto settings = app.settings();
        settings.showContents = false;
        app.updateSettings(settings);
        QCOMPARE(app.settings().keyBindings.value("edit.find"),
                 QKeySequence("Ctrl+Alt+J"));

        QFile file(temp.filePath("settings-v1.json"));
        QVERIFY(file.open(QIODevice::ReadOnly));
        const auto object = QJsonDocument::fromJson(file.readAll()).object();
        QCOMPARE(object["keyBindings"].toObject()["edit.find"].toString(),
                 QString("Ctrl+Alt+J"));
        QVERIFY(!object["showContents"].toBool());
    }

    void bindingSaveError() {
        QTemporaryDir temp;
        ApplicationController app;
        app.startPersistence(temp.path());
        app.showSettings();
        auto *settings = settingsWindow();
        settings->findChild<QTabWidget *>("settingsTabs")->setCurrentIndex(1);
        const auto path = temp.filePath("settings-v1.json");
        QVERIFY(QDir().mkpath(path));

        auto *edit =
            settings->findChild<QKeySequenceEdit *>("shortcut_edit.find");
        QVERIFY(edit);
        edit->setKeySequence(QKeySequence("Ctrl+Alt+J"));
        QMetaObject::invokeMethod(edit, "editingFinished");

        QCOMPARE(app.keyBindings().primary("edit.find"),
                 QKeySequence("Ctrl+Alt+J"));
        auto *error = settings->findChild<QLabel *>("settingsError");
        QVERIFY(error->isVisible());
        QVERIFY(error->text().contains("Could not save settings"));
        QVERIFY(
            settings->findChild<QPushButton *>("retrySettings")->isVisible());

        QVERIFY(QDir(path).removeRecursively());
        settings->findChild<QPushButton *>("retrySettings")->click();
        QVERIFY(!error->isVisible());

        QString errorText;
        QCOMPARE(SettingsStore(temp.path())
                     .read(errorText)
                     .keyBindings.value("edit.find"),
                 QKeySequence("Ctrl+Alt+J"));
        QVERIFY(errorText.isEmpty());
    }

    void menuActions() {
        QTemporaryDir temp;
        ApplicationController app;
        app.startPersistence(temp.path());
        auto *window = app.windows().first();
        int count = 0;

        // Check both document and fallback menus, including native
        // role/shortcut.
        for (auto *widget : QApplication::topLevelWidgets()) {
            auto *bar = qobject_cast<QMenuBar *>(widget);
            if (!bar && widget == window) bar = window->menuBar();
            if (!bar) continue;
            for (auto *menuAction : bar->actions()) {
                auto *menu = menuAction->menu();
                if (!menu || menu->title() != "Edit") continue;
                for (auto *action : menu->actions()) {
                    if (action->text() != "Settings…") continue;
                    ++count;
                    QCOMPARE(action->menuRole(), QAction::PreferencesRole);
                    QCOMPARE(action->shortcut(),
                             ApplicationController::settingsShortcut());
                    action->trigger();
                    QVERIFY(settingsWindow()->isVisible());
                }
            }
        }

        QCOMPARE(count, 2);

#ifdef Q_OS_LINUX
        settingsWindow()->close();
        window->activateWindow();
        QTRY_VERIFY(window->isActiveWindow());
        QTest::keySequence(window, ApplicationController::settingsShortcut());
        QTRY_VERIFY(settingsWindow()->isVisible());
#endif
    }
};
QTEST_MAIN(SettingsTest)
#include "settings_test.moc"
