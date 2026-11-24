#include "app/command_catalog.h"
#include "application_controller.h"
#include "build_info.h"
#include "main_window.h"
#include "platform/application_events.h"
#include "ui/pdf_file_dialog.h"
#include "ui/settings_window.h"
#include "ui/tab_controller.h"
#include "window_preparation.h"
#include <QAction>
#include <QApplication>
#include <QFileInfo>
#include <QFileOpenEvent>
#include <QMenuBar>
#include <QMessageBox>
#include <QScreen>
#include <QStandardPaths>
#include <QStatusBar>
#include <QTimer>
#include <utility>

ApplicationController::ApplicationController(QObject *parent)
    : QObject(parent), defaultMenu_(new QMenuBar) {
    // Defaults must exist before windows bind their actions; startPersistence
    // re-resolves them once stored overrides are known.
    keyBindings_ = KeyBindings::resolve({}, keyBindingWarnings_);
    configureApplicationUi();
#ifdef Q_OS_MACOS
    qApp->setQuitOnLastWindowClosed(false);
#else
    qApp->setQuitOnLastWindowClosed(true);
#endif
    qApp->installEventFilter(this);

    auto *file = defaultMenu_->addMenu("File");
    auto *newWindow = file->addAction("New Window");
    bindAction(newWindow, "app.newWindow");
    connect(newWindow, &QAction::triggered, this, [this] { createWindow(); });

    auto *open = file->addAction("Open…");
    bindAction(open, "app.open");
    connect(open, &QAction::triggered, this,
            &ApplicationController::openDialog);

    auto *quit = file->addAction("Quit");
    quit->setShortcut(QKeySequence::Quit);
    quit->setMenuRole(QAction::QuitRole);
    connect(quit, &QAction::triggered, qApp, &QApplication::quit);
    addSettingsAction(defaultMenu_->addMenu("Edit"));
#ifdef Q_OS_MACOS
    defaultWindowMenu_ = defaultMenu_->addMenu("Window");
    setNativeWindowMenu(defaultWindowMenu_);
#endif
    addAboutAction(defaultMenu_);

    saveTimer_.setSingleShot(true);
    saveTimer_.setInterval(600);
    connect(&saveTimer_, &QTimer::timeout, this, [this] { checkpoint(); });
    connect(qApp, &QApplication::aboutToQuit, this,
            &ApplicationController::prepareQuit);
    events_ = observeApplicationReopen(this, [this] { reopen(); });
}

ApplicationController::~ApplicationController() {
    shuttingDown_ = true;
    events_.reset();
    qApp->removeEventFilter(this);
    settingsWindow_.reset();

    while (!windows_.isEmpty())
        delete windows_.last();
#ifdef Q_OS_MACOS
    setNativeWindowMenu(nullptr);
#endif

    delete defaultMenu_;
}

QList<MainWindow *> ApplicationController::windows() const {
    QList<MainWindow *> result;
    for (auto *window : windows_)
        if (!window->isClosing()) result.append(window);

    return result;
}

MainWindow *ApplicationController::createWindow() {
    auto *window = new MainWindow(*this);
    window->setAttribute(Qt::WA_DeleteOnClose);
    windows_.append(window);
    connect(window, &QObject::destroyed, this, [this, window] {
        windows_.removeAll(window);
        if (shuttingDown_ || !windows().isEmpty()) return;

        QTimer::singleShot(0, this, [this] {
            if (shuttingDown_ || !windows().isEmpty()) return;

            // After foreign-window teardown Qt can retain the last reader's
            // empty native menus. Reinstall the application-wide fallback.
            const auto actions = defaultMenu_->actions();
            for (auto *action : actions)
                defaultMenu_->removeAction(action);

            for (auto *action : actions)
                defaultMenu_->addAction(action);
#ifdef Q_OS_MACOS
            setNativeWindowMenu(defaultWindowMenu_);
            updateSettingsMenuShortcut();
#endif
        });
    });
    window_preparation::prepare(window);
    window->show();
    window->raise();
    window->activateWindow();
    if (!persistenceWarning_.isEmpty())
        window->showPersistenceWarning(persistenceWarning_);

    stateChanged();

    return window;
}

TabController *ApplicationController::createTab(DocumentHandle document,
                                                const QUuid &id) {
    return new TabController(
        document, registry_, id.isNull() ? QUuid::createUuid() : id,
        settings_.highlightReading, keyBindings_.documentBindings());
}

MainWindow *ApplicationController::preferredWindow() const {
    MainWindow *result = nullptr;
    quint64 latest = 0;
    for (auto *window : windows()) {
        if (window->isActiveWindow()) return window;

        if (!result) result = window;

        if (auto *tab = window->activeTab(); tab && tab->lastActive >= latest) {
            latest = tab->lastActive;
            result = window;
        }
    }

    return result;
}

void ApplicationController::addAboutAction(QMenuBar *menuBar) {
    auto *help = menuBar->addMenu("Help");
    auto *about = help->addAction("About My PDF Viewer");
    about->setMenuRole(QAction::AboutRole);
    connect(about, &QAction::triggered, this, [this] {
        QString text =
            QString("Version %1").arg(QApplication::applicationVersion());
        if (gitRevision[0] != '\0')
            text += QString("\nGit revision %1")
                        .arg(QString::fromUtf8(gitRevision));
        if (gitWorktreeDirty) text += "\nDirty worktree";

        auto *dialog = new QMessageBox(preferredWindow());
#if QT_VERSION >= QT_VERSION_CHECK(6, 6, 0)
        dialog->setOption(QMessageBox::Option::DontUseNativeDialog);
#endif
        dialog->setWindowTitle("About My PDF Viewer");
        dialog->setWindowModality(Qt::ApplicationModal);
        dialog->setTextFormat(Qt::PlainText);
        dialog->setText(text);
        dialog->setStandardButtons(QMessageBox::Ok);
        dialog->setAttribute(Qt::WA_DeleteOnClose);
        window_preparation::prepare(dialog);
        dialog->show();
    });
}

TabController *ApplicationController::openFile(const QString &path,
                                               MainWindow *preferred) {
    // Rehydrate remembered identity before resolving aliases or a known rename.
    QList<DocumentHandle> remembered;
    for (const auto &saved : resumes_)
        remembered.append(
            registry_.restore(saved.id, saved.path, saved.device, saved.inode));

    auto document = registry_.resolve(path);
    if (!document->loadAttempted) registry_.load(document);

    TabController *existing = nullptr;
    for (auto *window : windows())
        for (auto *tab : window->tabs())
            if (tab->document() == document &&
                (!existing || tab->lastActive > existing->lastActive))
                existing = tab;
    if (existing) {
        windowFor(existing)->selectTab(existing);
        return existing;
    }

    auto *window =
        preferred && !preferred->isClosing() ? preferred : preferredWindow();
    if (!window) window = createWindow();

    auto *tab = createTab(document);
    auto saved = resumes_.constFind(document->id);
    if (settings_.restoreReadingState && saved != resumes_.cend())
        tab->restoreReading(saved->resume);
    else
        tab->initializeReading(settings_);

    window->insertTab(tab);
    window->selectTab(tab);
    if (!document->loadAttempted) tab->retry();

    return tab;
}

TabController *
ApplicationController::duplicateTab(TabController *source,
                                    std::optional<Destination> destination) {
    auto *window = windowFor(source);
    if (!window || !source->isLoaded()) return nullptr;

    auto state = source->captureState();
    if (destination) {
        state.anchor = destination->anchor;
        if (destination->zoom) state.zoom = *destination->zoom;
    }

    auto *tab = createTab(source->document());
    if (!tab->isLoaded()) {
        delete tab;
        return nullptr;
    }

    tab->restoreState(state);
    tab->copyReadingStateFrom(*source, false);
    window->insertTab(tab, window->tabs().indexOf(source) + 1);
    window->selectTab(tab);

    return tab;
}

bool ApplicationController::transferTab(TabController *source,
                                        MainWindow *target) {
    auto *origin = windowFor(source);
    if (!origin || !target || target->isClosing() || target == origin)
        return false;

    // Prepare before removing the source. Never move a live native NSView.
    auto *replacement = createTab(source->document(), source->id());
    if (source->isLoaded() && !replacement->isLoaded()) {
        delete replacement;
        return false;
    }

    replacement->lastActive = source->lastActive;
    replacement->restoreReading(source->captureReading());
    replacement->copyReadingStateFrom(*source, true);
    target->insertTab(replacement);
    origin->removeTab(source);
    delete source;
    target->selectTab(replacement);
    if (origin->tabs().isEmpty()) origin->close();

    return true;
}

bool ApplicationController::moveTabToNewWindow(TabController *source) {
    if (!windowFor(source)) return false;

    auto *target = createWindow();
    if (transferTab(source, target)) return true;

    target->close();

    return false;
}

MainWindow *ApplicationController::windowFor(TabController *tab) const {
    for (auto *window : windows())
        if (window->tabs().contains(tab)) return window;

    return nullptr;
}

void ApplicationController::markActive(TabController *tab) {
    if (!tab || restoring_ || quitting_) return;

    for (auto *window : windows())
        for (auto *previous : window->tabs())
            if (previous != tab && previous->document() == tab->document())
                remember(previous);

    tab->lastActive = ++activity_;
    remember(tab);
    if (!tab->document()->loadAttempted) tab->retry();

    stateChanged();
}

void ApplicationController::reopen() {
    auto *window = preferredWindow();
    if (!window) window = createWindow();
    if (window->isMinimized()) window->showNormal();

    window->show();
    window->raise();
    window->activateWindow();
}

void ApplicationController::openDialog() {
    const auto paths = pdf_dialogs::choosePdfs(preferredWindow(), "Open PDFs");
    for (const auto &path : paths)
        openFile(path);
}

bool ApplicationController::eventFilter(QObject *watched, QEvent *event) {
    if (watched == qApp && event->type() == QEvent::Quit) prepareQuit();

    // Hand the keyboard back after the panel hides, once the platform's own
    // window ordering has settled.
    if (settingsWindow_.get() == watched && event->type() == QEvent::Hide)
        QTimer::singleShot(0, this,
                           &ApplicationController::returnFocusFromSettings);

    if (watched == qApp && event->type() == QEvent::FileOpen) {
        const auto path = static_cast<QFileOpenEvent *>(event)->file();
        // A launch from Finder or Open With can deliver the file before the
        // deferred startup has read the session. Queue it rather than create a
        // window against unloaded defaults.
        if (!startupComplete_)
            pendingFiles_.append(path);
        else
            openFile(path);
        return true;
    }

    return QObject::eventFilter(watched, event);
}

void ApplicationController::remember(TabController *tab) {
    if (!store_ || restoring_ || quitting_ || !tab) return;

    auto d = tab->document();
    if (tab->lastActive < resumeActivity_.value(d->id)) {
        // Location belongs to the shared record even when this view is older.
        auto &saved = resumes_[d->id];
        saved.path = d->path;
        saved.device = d->device;
        saved.inode = d->inode;
        return;
    }

    resumeActivity_[d->id] = tab->lastActive;
    resumes_[d->id] = {
        d->id,          d->path, d->device, d->inode, tab->captureReading(),
        tab->lastActive};
}

void ApplicationController::stateChanged() {
    if (store_ && !restoring_ && !quitting_) saveTimer_.start();
}

SessionState ApplicationController::snapshot() {
    SessionState result;
    for (auto *window : windows()) {
        SavedWindow w;
        w.id = window->id();
        w.geometry = window->isMaximized() ? window->normalGeometry()
                                           : window->geometry();
        w.maximized = window->isMaximized();
        if (auto *tab = window->activeTab()) w.active = tab->id();

        for (auto *tab : window->tabs()) {
            remember(tab);
            w.tabs.append({tab->id(), tab->document()->id,
                           tab->captureReading(), tab->lastActive});
        }

        result.windows.append(w);
    }

    for (const auto &resume : resumes_)
        result.documents.append(resume);

    return result;
}

bool ApplicationController::checkpoint() {
    if (!store_ || restoring_ || quitting_) return false;

    QString error;
    if (store_->write(snapshot(), error)) return true;

    persistenceWarning_ = "Could not save reading state: " + error;
    for (auto *window : windows())
        window->showPersistenceWarning(persistenceWarning_);

    return false;
}

void ApplicationController::prepareQuit() {
    if (quitting_) return;

    saveTimer_.stop();
    checkpoint(); // Capture while every window and native view still exists.
    quitting_ = true;
}

void ApplicationController::startPersistence(const QString &directory) {
    if (store_) return;

    restoring_ = true;
    store_ = std::make_unique<StateStore>(
        directory.isEmpty()
            ? QStandardPaths::writableLocation(QStandardPaths::AppDataLocation)
            : directory);
    settingsStore_ = std::make_unique<SettingsStore>(
        QFileInfo(store_->path()).absolutePath());
    settings_ = settingsStore_->read(settingsWarning_);
    keyBindingWarnings_.clear();
    keyBindings_ =
        KeyBindings::resolve(settings_.keyBindings, keyBindingWarnings_);
    settings_.keyBindings = keyBindings_.overrides();
    applyKeyBindings();
    emit settingsChanged();
    auto state = store_->read(persistenceWarning_);
    if (!settingsWarning_.isEmpty()) {
        if (!persistenceWarning_.isEmpty()) persistenceWarning_ += "\n";
        persistenceWarning_ += settingsWarning_;
    }

    QHash<QUuid, DocumentHandle> documents;
    for (const auto &d : state.documents) {
        resumes_[d.id] = d;
        resumeActivity_[d.id] = d.activity;
        activity_ = std::max(activity_, d.activity);
        documents[d.id] = registry_.restore(d.id, d.path, d.device, d.inode);
    }

    // All windows/tabs exist before any document load. Each active document
    // loads first; unrelated inactive records stay lazy until selected.
    QList<QPair<MainWindow *, TabController *>> selections;
    QList<MainWindow *> maximized;
    for (const auto &w :
         settings_.reopenSession ? state.windows : QList<SavedWindow>{}) {
        auto *window = createWindow();
        window->setPersistentId(w.id);
        QRect available = QGuiApplication::primaryScreen()->availableGeometry();
        for (auto *screen : QGuiApplication::screens())
            if (screen->availableGeometry().contains(w.geometry.center())) {
                available = screen->availableGeometry();
                break;
            }

        QSize size = w.geometry.size()
                         .expandedTo(window->minimumSize())
                         .boundedTo(available.size());
        QRect geometry(w.geometry.topLeft(), size);
        geometry.moveLeft(std::clamp(geometry.x(), available.left(),
                                     available.right() - size.width() + 1));
        geometry.moveTop(std::clamp(geometry.y(), available.top(),
                                    available.bottom() - size.height() + 1));
        window->setGeometry(geometry);
        if (w.maximized) maximized.append(window);

        TabController *active = nullptr;
        for (const auto &t : w.tabs) {
            auto *tab = createTab(documents[t.document], t.id);
            tab->lastActive = t.activity;
            activity_ = std::max(activity_, t.activity);
            if (t.activity >= resumeActivity_.value(t.document))
                resumeActivity_[t.document] = t.activity;

            if (settings_.restoreReadingState)
                tab->restoreReading(t.reading);
            else
                tab->initializeReading(settings_);
            window->insertTab(tab, window->tabs().size());
            if (t.id == w.active) active = tab;
        }

        selections.append({window, active});
    }

    for (auto [window, tab] : selections) {
        if (tab) {
            window->selectTab(tab);
            if (!tab->document()->loadAttempted)
                registry_.load(tab->document());
        }
    }

    for (auto *window : maximized)
        window->showMaximized();

    restoring_ = false;
    for (auto [window, tab] : selections) {
        Q_UNUSED(tab);
        if (!persistenceWarning_.isEmpty())
            window->showPersistenceWarning(persistenceWarning_);
    }

    if (windows().isEmpty()) {
        auto *window = createWindow();
        if (!persistenceWarning_.isEmpty())
            window->showPersistenceWarning(persistenceWarning_);
    }

    // Open files that arrived before the session was read, now that defaults
    // and restored windows exist.
    startupComplete_ = true;
    const auto pending = std::exchange(pendingFiles_, {});
    for (const auto &path : pending)
        openFile(path);

    stateChanged();
}

QKeySequence ApplicationController::settingsShortcut() {
    return defaultSettingsShortcut();
}

void ApplicationController::addSettingsAction(QMenu *menu) {
    auto *action = menu->addAction("Settings…");
    action->setMenuRole(QAction::PreferencesRole);
    bindAction(action, "app.settings");
    connect(action, &QAction::triggered, this,
            &ApplicationController::showSettings);
}

void ApplicationController::bindAction(QAction *action,
                                       const QString &commandId) {
    trackedActions_.insert(action, commandId);
    connect(action, &QObject::destroyed, this,
            [this, action] { trackedActions_.remove(action); });
    action->setShortcuts(keyBindings_.sequences(commandId));
    if (commandId == "app.settings") updateSettingsMenuShortcut();
}

void ApplicationController::updateSettingsMenuShortcut() {
#ifdef Q_OS_MACOS
    updateNativeSettingsShortcut(keyBindings_.primary("app.settings"));
#endif
}

void ApplicationController::applyKeyBindings() {
    for (auto it = trackedActions_.cbegin(); it != trackedActions_.cend(); ++it)
        it.key()->setShortcuts(keyBindings_.sequences(it.value()));

    updateSettingsMenuShortcut();

    const auto documentKeys = keyBindings_.documentBindings();
    for (auto *window : windows())
        for (auto *tab : window->tabs())
            tab->setDocumentKeyBindings(documentKeys);
}

bool ApplicationController::setKeyBinding(const QString &commandId,
                                          const QKeySequence &sequence) {
    const auto validation = keyBindings_.validate(commandId, sequence);
    if (validation.check != BindingCheck::Accepted) return false;

    auto overrides = keyBindings_.overrides();
    if (sequence.isEmpty())
        overrides.insert(commandId, QKeySequence());
    else if (sequence == keyBindings_.defaultPrimary(commandId))
        overrides.remove(commandId);
    else
        overrides.insert(commandId, sequence);

    keyBindings_ = KeyBindings::resolve(overrides, keyBindingWarnings_);
    settings_.keyBindings = keyBindings_.overrides();
    applyKeyBindings();
    saveSettings();
    return true;
}

bool ApplicationController::clearKeyBinding(const QString &commandId) {
    const auto *spec = commandSpec(commandId);
    if (!spec || !spec->configurable) return false;
    if (keyBindings_.sequences(commandId).isEmpty()) return false;

    auto overrides = keyBindings_.overrides();
    overrides.insert(commandId, QKeySequence());
    keyBindings_ = KeyBindings::resolve(overrides, keyBindingWarnings_);
    settings_.keyBindings = keyBindings_.overrides();
    applyKeyBindings();
    saveSettings();
    return true;
}

bool ApplicationController::resetKeyBinding(const QString &commandId) {
    auto overrides = keyBindings_.overrides();
    if (!overrides.remove(commandId)) return false;

    keyBindings_ = KeyBindings::resolve(overrides, keyBindingWarnings_);
    settings_.keyBindings = keyBindings_.overrides();
    applyKeyBindings();
    saveSettings();
    return true;
}

bool ApplicationController::resetAllKeyBindings() {
    if (keyBindings_.overrides().isEmpty()) return false;

    keyBindings_ = KeyBindings::resolve({}, keyBindingWarnings_);
    settings_.keyBindings = keyBindings_.overrides();
    applyKeyBindings();
    saveSettings();
    return true;
}

BindingValidation ApplicationController::keyBindingValidation(
    const QString &commandId, const QKeySequence &sequence) const {
    return keyBindings_.validate(commandId, sequence);
}

void ApplicationController::showSettings() {
    if (!settingsWindow_) {
        settingsWindow_ = std::make_unique<SettingsWindow>(*this);
        settingsWindow_->installEventFilter(this);
        window_preparation::prepare(settingsWindow_.get());
    }
    if (settingsWindow_->isMinimized()) settingsWindow_->showNormal();
    settingsWindow_->show();
    settingsWindow_->raise();
    settingsWindow_->activateWindow();
}

bool ApplicationController::closeSettingsIfActive() {
    // A hidden window keeps its platform active flag, so check visibility
    // first: a closed panel must not swallow the reader's close shortcut.
    if (!settingsWindow_ || !settingsWindow_->isVisible() ||
        !settingsWindow_->isActiveWindow())
        return false;

    return settingsWindow_->close();
}

void ApplicationController::returnFocusFromSettings() {
    if (shuttingDown_ || QApplication::activeWindow()) return;

    // macOS orders the panel's key window out without promoting the reader, so
    // every shortcut would be dropped until the reader is clicked. A minimized
    // reader stays minimized; the user has to restore it deliberately.
    if (auto *window = preferredWindow();
        window && window->isVisible() && !window->isMinimized())
        window->activateWindow();
}

bool ApplicationController::canSaveSettings() const {
    return settingsStore_ && settingsStore_->writable();
}

void ApplicationController::updateSettings(const AppSettings &settings) {
    const bool highlightChanged =
        settings.highlightReading != settings_.highlightReading;
    settings_ = settings;
    if (highlightChanged)
        for (auto *window : windows())
            for (auto *tab : window->tabs())
                tab->setHighlightCurrentSection(settings_.highlightReading);
    saveSettings();
}

bool ApplicationController::saveSettings() {
    bool saved = false;
    if (canSaveSettings()) {
        QString error;
        saved = settingsStore_->write(settings_, error);
        settingsWarning_ =
            saved ? QString() : "Could not save settings: " + error;
    }
    emit settingsChanged();
    return saved;
}
