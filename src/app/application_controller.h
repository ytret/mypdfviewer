#pragma once

#include "documents/document_registry.h"
#include "state/key_bindings.h"
#include "state/settings_store.h"
#include "state/state_store.h"
#include <QHash>
#include <QKeySequence>
#include <QObject>
#include <QStringList>
#include <QTimer>
#include <memory>

class MainWindow;
class SettingsWindow;
class TabController;
class QAction;
class QMenu;
class QMenuBar;
class ApplicationEvents;

class ApplicationController final : public QObject {
    Q_OBJECT
  public:
    explicit ApplicationController(QObject *parent = nullptr);
    ~ApplicationController() override;
    MainWindow *createWindow();
    QList<MainWindow *> windows() const;
    TabController *openFile(const QString &path,
                            MainWindow *preferred = nullptr);
    TabController *duplicateTab(TabController *source,
                                std::optional<Destination> destination = {});
    bool transferTab(TabController *source, MainWindow *target);
    bool moveTabToNewWindow(TabController *source);
    MainWindow *windowFor(TabController *tab) const;
    void markActive(TabController *tab);
    void reopen();
    void startPersistence(const QString &directory = {});
    bool checkpoint();
    void stateChanged();
    void remember(TabController *tab);
    void prepareQuit();
    void addAboutAction(QMenuBar *menuBar);
    const AppSettings &settings() const { return settings_; }
    void updateSettings(const AppSettings &settings);
    bool saveSettings();
    void showSettings();
    bool closeSettingsIfActive();
    void addSettingsAction(QMenu *menu);
    // Platform Preferences key, with the conventional Ctrl+, fallback for
    // desktops (and the offscreen platform) that define no binding.
    static QKeySequence settingsShortcut();
    // Tracks a reader or fallback action so shortcut edits apply immediately.
    void bindAction(QAction *action, const QString &commandId);
    void updateSettingsMenuShortcut();
    bool setKeyBinding(const QString &commandId, const QKeySequence &sequence);
    bool clearKeyBinding(const QString &commandId);
    bool resetKeyBinding(const QString &commandId);
    bool resetAllKeyBindings();
    BindingValidation keyBindingValidation(const QString &commandId,
                                           const QKeySequence &sequence) const;
    const KeyBindings &keyBindings() const { return keyBindings_; }
    QStringList keyBindingWarnings() const { return keyBindingWarnings_; }
    QString settingsWarning() const { return settingsWarning_; }
    bool canSaveSettings() const;
    QString persistenceWarning() const { return persistenceWarning_; }
    DocumentRegistry &registry() { return registry_; }

  signals:
    void settingsChanged();

  protected:
    bool eventFilter(QObject *watched, QEvent *event) override;

  private:
    TabController *createTab(DocumentHandle document, const QUuid &id = {});
    MainWindow *preferredWindow() const;
    void returnFocusFromSettings();
    SessionState snapshot();
    std::unique_ptr<StateStore> store_;
    std::unique_ptr<SettingsStore> settingsStore_;
    AppSettings settings_;
    QString settingsWarning_;
    KeyBindings keyBindings_;
    QStringList keyBindingWarnings_;
    QHash<QAction *, QString> trackedActions_;
    std::unique_ptr<SettingsWindow> settingsWindow_;
    QHash<QUuid, SavedDocument> resumes_;
    QHash<QUuid, quint64> resumeActivity_;
    QTimer saveTimer_;
    bool restoring_ = false;
    bool quitting_ = false;
    QString persistenceWarning_;
    void openDialog();
    void applyKeyBindings();
    DocumentRegistry registry_;
    QList<MainWindow *> windows_;
    // Files delivered before startup has read the session; opened afterwards.
    QStringList pendingFiles_;
    bool startupComplete_ = false;
    quint64 activity_ = 0;
    bool shuttingDown_ = false;
    QMenuBar *defaultMenu_;
#ifdef Q_OS_MACOS
    QMenu *defaultWindowMenu_;
#endif
    std::unique_ptr<ApplicationEvents> events_;
};
