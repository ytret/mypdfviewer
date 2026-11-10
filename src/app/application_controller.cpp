#include "application_controller.h"
#include "main_window.h"
#include "platform/application_events.h"
#include "ui/tab_controller.h"
#include <QApplication>
#include <QFileDialog>
#include <QFileOpenEvent>
#include <QMenuBar>
#include <QTimer>

ApplicationController::ApplicationController(QObject *parent)
    : QObject(parent), defaultMenu_(new QMenuBar) {
    qApp->setQuitOnLastWindowClosed(false);
    qApp->installEventFilter(this);
    auto *file = defaultMenu_->addMenu("File");
    auto *newWindow = file->addAction("New Window");
    newWindow->setShortcut(QKeySequence::New);
    connect(newWindow, &QAction::triggered, this, [this] { createWindow(); });
    auto *open = file->addAction("Open…");
    open->setShortcut(QKeySequence::Open);
    connect(open, &QAction::triggered, this,
            &ApplicationController::openDialog);
    auto *quit = file->addAction("Quit");
    quit->setShortcut(QKeySequence::Quit);
    quit->setMenuRole(QAction::QuitRole);
    connect(quit, &QAction::triggered, qApp, &QApplication::quit);
    events_ = observeApplicationReopen(this, [this] { reopen(); });
}

ApplicationController::~ApplicationController() {
    shuttingDown_ = true;
    events_.reset();
    qApp->removeEventFilter(this);
    while (!windows_.isEmpty())
        delete windows_.last();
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
        });
    });
    window->show();
    window->raise();
    window->activateWindow();
    return window;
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

TabController *ApplicationController::openFile(const QString &path,
                                               MainWindow *preferred) {
    auto document = registry_.resolve(path);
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
    auto *tab = new TabController(document, registry_);
    window->insertTab(tab);
    window->selectTab(tab);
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
    auto *tab = new TabController(source->document(), registry_);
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
    auto *replacement =
        new TabController(source->document(), registry_, source->id());
    if (source->isLoaded() && !replacement->isLoaded()) {
        delete replacement;
        return false;
    }
    replacement->restoreState(source->captureState());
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
    if (tab) tab->lastActive = ++activity_;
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
    const auto paths = QFileDialog::getOpenFileNames(
        preferredWindow(), "Open PDFs", {}, "PDF files (*.pdf)");
    for (const auto &path : paths)
        openFile(path);
}
bool ApplicationController::eventFilter(QObject *watched, QEvent *event) {
    if (watched == qApp && event->type() == QEvent::FileOpen) {
        openFile(static_cast<QFileOpenEvent *>(event)->file());
        return true;
    }
    return QObject::eventFilter(watched, event);
}
