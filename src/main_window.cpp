#include "app/application_controller.h"
#include "main_window.h"
#include "pdf_view.h"
#include "platform/application_events.h"
#include "ui/pdf_file_dialog.h"
#include "ui/tab_controller.h"

#include <QAction>
#include <QActionGroup>
#include <QApplication>
#include <QCloseEvent>
#include <QDoubleSpinBox>
#include <QDragEnterEvent>
#include <QFileInfo>
#include <QLabel>
#include <QLineEdit>
#include <QMenuBar>
#include <QMimeData>
#include <QPointer>
#include <QPushButton>
#include <QSignalBlocker>
#include <QSpinBox>
#include <QStackedWidget>
#include <QStatusBar>
#include <QTabBar>
#include <QTabWidget>
#include <QToolBar>
#include <QUrl>
#include <QVBoxLayout>

namespace {
QStringList droppedFilePaths(const QDropEvent &event) {
    QStringList paths;
    if (!(event.possibleActions() & Qt::CopyAction)) return paths;

    for (const auto &url : event.mimeData()->urls()) {
        if (!url.isLocalFile()) continue;
        const auto path = url.toLocalFile();
        if (QFileInfo(path).isFile()) paths.append(path);
    }

    return paths;
}
} // namespace

MainWindow::MainWindow(ApplicationController &application)
    : application_(application) {
    setWindowTitle("My PDF Viewer");
    setAcceptDrops(true);

    persistenceWarning_ = new QLabel(this);
    persistenceWarning_->setWordWrap(true);
    persistenceWarning_->setTextFormat(Qt::PlainText);
    persistenceWarning_->hide();
    statusBar()->addPermanentWidget(persistenceWarning_, 1);

    resize(1100, 900);
    setMinimumSize(700, 450);
    pages_ = new QStackedWidget(this);
    setCentralWidget(pages_);

    empty_ = new QWidget(pages_);
    auto *emptyLayout = new QVBoxLayout(empty_);
    emptyLayout->addStretch();
    auto *welcome = new QLabel("Open a PDF to begin", empty_);
    welcome->setAlignment(Qt::AlignCenter);
    emptyLayout->addWidget(welcome);
    auto *openButton = new QPushButton("Open PDF…", empty_);
    emptyLayout->addWidget(openButton, 0, Qt::AlignHCenter);
    emptyLayout->addStretch();
    connect(openButton, &QPushButton::clicked, this, &MainWindow::openDialog);
    pages_->addWidget(empty_);

    tabs_ = new QTabWidget(pages_);
    tabs_->setDocumentMode(true);
    tabs_->setTabsClosable(true);
    tabs_->setMovable(true);
    tabs_->setElideMode(Qt::ElideMiddle);
    pages_->addWidget(tabs_);

    connect(tabs_, &QTabWidget::currentChanged, this,
            &MainWindow::bindActiveTab);
    connect(tabs_, &QTabWidget::tabCloseRequested, this, [this](int index) {
        closeTab(qobject_cast<TabController *>(tabs_->widget(index)));
    });
    connect(tabs_->tabBar(), &QTabBar::tabMoved, this,
            [this] { application_.stateChanged(); });

    tabs_->tabBar()->setContextMenuPolicy(Qt::CustomContextMenu);
    connect(tabs_->tabBar(), &QWidget::customContextMenuRequested, this,
            [this](const QPoint &point) {
                const int index = tabs_->tabBar()->tabAt(point);
                if (index < 0) return;

                tabs_->setCurrentIndex(index);
                QMenu menu(this);
                menu.addAction(duplicate_);
                menu.addAction(closeTab_);
                menu.addSeparator();
                auto *move = menu.addAction("Move Tab to New Window");
                connect(move, &QAction::triggered, this, [this] {
                    application_.moveTabToNewWindow(activeTab());
                });
                menu.exec(tabs_->tabBar()->mapToGlobal(point));
            });

    auto *fileMenu = menuBar()->addMenu("File");
    auto *newWindow = fileMenu->addAction("New Window");
    application_.bindAction(newWindow, "app.newWindow");
    connect(newWindow, &QAction::triggered, this,
            [this] { application_.createWindow(); });

    auto *open = fileMenu->addAction("Open…");
    application_.bindAction(open, "app.open");
    connect(open, &QAction::triggered, this, &MainWindow::openDialog);

    duplicate_ = fileMenu->addAction("Duplicate Tab");
    application_.bindAction(duplicate_, "file.duplicateTab");
    connect(duplicate_, &QAction::triggered, this,
            [this] { application_.duplicateTab(activeTab()); });

    closeTab_ = fileMenu->addAction("Close Tab");
    application_.bindAction(closeTab_, "file.closeTab");
    connect(closeTab_, &QAction::triggered, this, [this] {
        if (application_.closeSettingsIfActive()) return;

        if (auto *tab = activeTab())
            closeTab(tab);
        else
            close();
    });

    auto *closeWindow = fileMenu->addAction("Close Window");
    application_.bindAction(closeWindow, "file.closeWindow");
    connect(closeWindow, &QAction::triggered, this, [this] {
        if (!application_.closeSettingsIfActive()) close();
    });

    retry_ = fileMenu->addAction("Retry Opening PDF");
    application_.bindAction(retry_, "file.retryOpen");
    connect(retry_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab()) tab->retry();
    });

    fileMenu->addSeparator();
    auto *quit = fileMenu->addAction("Quit");
    quit->setShortcut(QKeySequence::Quit);
    quit->setMenuRole(QAction::QuitRole);
    connect(quit, &QAction::triggered, qApp, &QApplication::quit);

    auto *toolbar = addToolBar("Reading controls");
    toolbar->setMovable(false);
    toolbar->addAction(open);
    toolbar->addSeparator();
    previous_ = toolbar->addAction("Previous");
    next_ = toolbar->addAction("Next");
    connect(previous_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->navigate({{tab->view()->currentPage() - 2, {}}, std::nullopt});
    });
    connect(next_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->navigate({{tab->view()->currentPage(), {}}, std::nullopt});
    });

    toolbar->addWidget(new QLabel(" Page ", toolbar));
    page_ = new QLineEdit(toolbar);
    page_->setObjectName("pageEntry");
    page_->setFixedWidth(105);
    page_->setAccessibleName("Page label or physical number");
    page_->setToolTip("Enter a page label, or #N for a physical page");
    toolbar->addWidget(page_);
    pageCount_ = new QLabel(toolbar);
    toolbar->addWidget(pageCount_);
    connect(page_, &QLineEdit::returnPressed, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded()) {
            QString error;
            if (tab->enterPage(page_->text(), error)) {
                pageError_.clear();
                page_->setModified(false);
                tab->focusDocument();
            } else {
                pageError_ = error;
                statusBar()->showMessage(pageError_);
                page_->selectAll();
            }
        }
    });
    connect(page_, &QLineEdit::textEdited, this, [this] {
        pageError_.clear();
        refreshControls();
    });
    connect(page_, &QLineEdit::editingFinished, this, [this] {
        if (!page_->hasFocus()) refreshControls();
    });

    toolbar->addSeparator();
    zoom_ = new QDoubleSpinBox(toolbar);
    zoom_->setRange(10, 1000);
    zoom_->setDecimals(0);
    zoom_->setSingleStep(10);
    zoom_->setSuffix("%");
    zoom_->setKeyboardTracking(false);
    zoom_->setAccessibleName("Zoom percentage");
    zoom_->setMinimumWidth(95);
    toolbar->addWidget(zoom_);
    connect(zoom_, &QDoubleSpinBox::valueChanged, this, [this](double percent) {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->setScaleFactor(percent / 100.0);
    });
    connect(zoom_, &QDoubleSpinBox::editingFinished, this, [this] {
        zoom_->findChild<QLineEdit *>()->setModified(false);
        refreshControls();
    });

    actualSize_ = toolbar->addAction("100%");
    application_.bindAction(actualSize_, "view.actualSize");
    connect(actualSize_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->setScaleFactor(1);
    });

    fitWidth_ = toolbar->addAction("Fit width");
    application_.bindAction(fitWidth_, "view.fitWidth");
    connect(fitWidth_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->fitWidth();
    });

    fitPage_ = toolbar->addAction("Fit page");
    application_.bindAction(fitPage_, "view.fitPage");
    connect(fitPage_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->setZoom({ZoomMode::FitPage, 1});
    });

    toolbar->addSeparator();
    invert_ = toolbar->addAction("Invert colors");
    invert_->setCheckable(true);
    application_.bindAction(invert_, "view.invertColors");
    connect(invert_, &QAction::triggered, this, [this](bool inverted) {
        if (auto *tab = activeTab())
            tab->setAppearance(inverted ? AppearanceMode::Inverted
                                        : AppearanceMode::Normal);
    });

    auto *editMenu = menuBar()->addMenu("Edit");
    copy_ = editMenu->addAction("Copy");
    application_.bindAction(copy_, "edit.copy");
    connect(copy_, &QAction::triggered, this, [this] {
        if (page_->hasFocus())
            page_->copy();
        else if (zoom_->hasFocus())
            zoom_->findChild<QLineEdit *>()->copy();
        else if (auto *line =
                     qobject_cast<QLineEdit *>(QApplication::focusWidget()))
            line->copy();
        else if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->copySelection();
    });

    // Find and the Contents filter live here so their shortcuts are part of
    // the configurable catalog rather than per-platform literals.
    find_ = editMenu->addAction("Find…");
    find_->setObjectName("findAction");
    application_.bindAction(find_, "edit.find");
    connect(find_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab()) tab->showFind();
    });

    findNext_ = editMenu->addAction("Find Next");
    findNext_->setObjectName("findNextAction");
    application_.bindAction(findNext_, "edit.findNext");
    connect(findNext_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab()) tab->findNext();
    });

    findPrevious_ = editMenu->addAction("Find Previous");
    findPrevious_->setObjectName("findPreviousAction");
    application_.bindAction(findPrevious_, "edit.findPrevious");
    connect(findPrevious_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab()) tab->findPrevious();
    });

    filterContents_ = editMenu->addAction("Filter Contents");
    filterContents_->setObjectName("filterContentsAction");
    application_.bindAction(filterContents_, "edit.filterContents");
    connect(filterContents_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab()) tab->focusOutlineSearch();
    });

    editMenu->addSeparator();
    application_.addSettingsAction(editMenu);

    auto *viewMenu = menuBar()->addMenu("View");
    auto *tools = new QActionGroup(this);
    browse_ = tools->addAction("Browse");
    selectText_ = tools->addAction("Select Text");
    application_.bindAction(browse_, "view.browseTool");
    application_.bindAction(selectText_, "view.selectTextTool");
    browse_->setObjectName("browseTool");
    selectText_->setObjectName("selectTextTool");
    for (auto *action : tools->actions()) {
        action->setCheckable(true);
        toolbar->insertAction(invert_, action);
        viewMenu->addAction(action);
    }
    toolbar->insertSeparator(invert_);
    viewMenu->addSeparator();
    browse_->setChecked(true);
    browse_->setToolTip("Drag to move around the PDF");
    selectText_->setToolTip("Drag to select PDF text");
    connect(tools, &QActionGroup::triggered, this,
            &MainWindow::refreshControls);

    zoomIn_ = viewMenu->addAction("Zoom in");
    application_.bindAction(zoomIn_, "view.zoomIn");
    connect(zoomIn_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->setScaleFactor(tab->view()->scaleFactor() * 1.2);
    });

    zoomOut_ = viewMenu->addAction("Zoom out");
    application_.bindAction(zoomOut_, "view.zoomOut");
    connect(zoomOut_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->setScaleFactor(tab->view()->scaleFactor() / 1.2);
    });

    viewMenu->addAction(actualSize_);
    viewMenu->addAction(fitWidth_);
    viewMenu->addAction(fitPage_);

    sidebar_ = viewMenu->addAction("Show Contents");
    sidebar_->setCheckable(true);
    application_.bindAction(sidebar_, "view.toggleContents");
    connect(sidebar_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab()) {
            tab->toggleSidebar();
            refreshControls();
        }
    });

    followReading_ = viewMenu->addAction("Follow Reading in Contents");
    followReading_->setCheckable(true);
    application_.bindAction(followReading_, "view.followReading");
    connect(followReading_, &QAction::triggered, this, [this](bool follow) {
        if (auto *tab = activeTab()) tab->setOutlineFollowsReading(follow);
    });

    auto *colors = viewMenu->addMenu("Page Colors");
    auto *group = new QActionGroup(this);
    for (const auto &title : {"Follow System", "Normal", "Inverted"}) {
        auto *action = colors->addAction(title);
        action->setCheckable(true);
        group->addAction(action);
        int mode = appearance_.size();
        appearance_.append(action);
        application_.bindAction(
            action,
            QString("view.colors%1")
                .arg(QStringList{"System", "Normal", "Inverted"}[mode]));
        connect(action, &QAction::triggered, this, [this, mode] {
            if (auto *tab = activeTab())
                tab->setAppearance(AppearanceMode(mode));
        });
    }
    viewMenu->addAction(invert_);

    auto *go = menuBar()->addMenu("Go");
    back_ = go->addAction("Back");
    application_.bindAction(back_, "go.back");
    connect(back_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab()) tab->back();
    });

    forward_ = go->addAction("Forward");
    application_.bindAction(forward_, "go.forward");
    connect(forward_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab()) tab->forward();
    });

    toolbar->insertAction(previous_, back_);
    toolbar->insertAction(previous_, forward_);
    go->addAction(previous_);
    go->addAction(next_);
    application_.bindAction(previous_, "go.previousPage");
    application_.bindAction(next_, "go.nextPage");

    goToPage_ = go->addAction("Go to Page…");
    application_.bindAction(goToPage_, "go.goToPage");
    connect(goToPage_, &QAction::triggered, this, [this] {
        page_->setFocus();
        page_->selectAll();
    });

    windowMenu_ = menuBar()->addMenu("Window");
    nextTab_ = new QAction("Select Next Tab", this);
    application_.bindAction(nextTab_, "window.nextTab");
    connect(nextTab_, &QAction::triggered, this, [this] { cycleTab(1); });

    previousTab_ = new QAction("Select Previous Tab", this);
    application_.bindAction(previousTab_, "window.previousTab");
    connect(previousTab_, &QAction::triggered, this, [this] { cycleTab(-1); });

    // Persistent actions keep shortcuts working even before the menu is opened.
    addAction(nextTab_);
    addAction(previousTab_);
    for (int i = 0; i < 9; ++i) {
        auto *select = new QAction(QString("Select Tab %1").arg(i + 1), this);
        application_.bindAction(select,
                                QString("window.selectTab%1").arg(i + 1));
        addAction(select);
        tabSelection_.append(select);
        connect(select, &QAction::triggered, this, [this, i] {
            if (i < tabs_->count()) tabs_->setCurrentIndex(i);
        });
    }

    connect(windowMenu_, &QMenu::aboutToShow, this,
            &MainWindow::rebuildWindowMenu);
    rebuildWindowMenu();
    application_.addAboutAction(menuBar());
    refreshControls();
}

void MainWindow::dragEnterEvent(QDragEnterEvent *event) {
    if (droppedFilePaths(*event).isEmpty()) return;

    event->setDropAction(Qt::CopyAction);
    event->accept();
}

void MainWindow::dropEvent(QDropEvent *event) {
    const auto paths = droppedFilePaths(*event);
    if (paths.isEmpty()) return;

    event->setDropAction(Qt::CopyAction);
    event->accept();
    openDroppedFiles(paths);
}

void MainWindow::openDroppedFiles(const QStringList &paths) {
    for (const auto &path : paths)
        openFile(path);
}

void MainWindow::openDialog() {
    const auto paths = pdf_dialogs::choosePdfs(this, "Open PDFs");
    for (const auto &path : paths)
        openFile(path);
}

bool MainWindow::openFile(const QString &path) {
    return application_.openFile(path, this)->isLoaded();
}

QList<TabController *> MainWindow::tabs() const {
    QList<TabController *> result;
    for (int i = 0; i < tabs_->count(); ++i)
        result.append(qobject_cast<TabController *>(tabs_->widget(i)));

    return result;
}

TabController *MainWindow::activeTab() const {
    return qobject_cast<TabController *>(tabs_->currentWidget());
}

void MainWindow::insertTab(TabController *tab, int index) {
    if (index < 0) index = tabs_->currentIndex() + 1;

    tabs_->insertTab(index, tab, tab->title());
    tabs_->setTabToolTip(tabs_->indexOf(tab), tab->document()->path);
    connect(tab, &TabController::closeRequested, this,
            [this, tab] { closeTab(tab); });
    connect(tab, &TabController::filesDropped, this,
            &MainWindow::openDroppedFiles);
    connect(tab, &TabController::changed, this, [this, tab] {
        application_.stateChanged();
        int index = tabs_->indexOf(tab);
        if (index >= 0) {
            tabs_->setTabText(index, tab->title());
            tabs_->setTabToolTip(index, tab->document()->path);
        }
    });
    connect(tab, &TabController::destinationTabRequested, this,
            [this, tab](Destination destination) {
                application_.duplicateTab(tab, destination);
            });

    application_.stateChanged();
    pages_->setCurrentWidget(tabs_);
    refreshControls();
}

void MainWindow::selectTab(TabController *tab) {
    if (tabs_->indexOf(tab) < 0) return;

    tabs_->setCurrentWidget(tab);
    application_.markActive(tab);
    if (isMinimized()) showNormal();

    show();
    raise();
    activateWindow();
    tab->focusDocument();
    refreshControls();
}

void MainWindow::removeTab(TabController *tab) {
    tabs_->removeTab(tabs_->indexOf(tab));
    if (!tabs_->count()) pages_->setCurrentWidget(empty_);

    refreshControls();
}

void MainWindow::closeTab(TabController *tab) {
    if (!tab || tabs_->indexOf(tab) < 0) return;

    application_.remember(tab);
    removeTab(tab);
    delete tab;
    application_.stateChanged();
    if (!tabs_->count()) close();
}

void MainWindow::bindActiveTab() {
    disconnect(activeConnection_);
    pageError_.clear();
    page_->clearFocus();
    zoom_->clearFocus();
    if (auto *tab = activeTab()) {
        application_.markActive(tab);
        activeConnection_ = connect(tab, &TabController::changed, this,
                                    &MainWindow::refreshControls);
        tab->focusDocument();
    }

    refreshControls();
}

void MainWindow::cycleTab(int direction) {
    int count = tabs_->count();
    if (count)
        tabs_->setCurrentIndex((tabs_->currentIndex() + direction + count) %
                               count);
}

void MainWindow::refreshControls() {
    auto *tab = activeTab();
    auto *pdf = tab && tab->isLoaded() ? tab->view() : nullptr;
    const auto state = tab ? tab->captureState() : ViewState{};
    const int count = pdf ? pdf->pageCount() : 0;
    const int current = count ? state.anchor.page + 1 : 0;
    const bool loaded = pdf != nullptr;
    if (pdf)
        pdf->setPointerTool(browse_->isChecked() ? PointerTool::Browse
                                                 : PointerTool::SelectText);

    const QSignalBlocker blockPage(page_), blockZoom(zoom_),
        blockInvert(invert_);
    if (!page_->hasFocus())
        page_->setText(loaded ? pdf->revision()->pageLabels()[current - 1]
                              : QString());
    page_->setEnabled(loaded);
    pageCount_->setText(QString(" (%1 / %2) ").arg(current).arg(count));
    zoom_->setEnabled(loaded);
    if (!zoom_->hasFocus())
        zoom_->setValue(pdf ? state.zoom.factor * 100.0 : 100);

    previous_->setEnabled(current > 1);
    next_->setEnabled(loaded && current < count);
    for (auto *action :
         {fitWidth_, fitPage_, actualSize_, invert_, copy_, zoomIn_, zoomOut_,
          duplicate_, sidebar_, followReading_, goToPage_, browse_, selectText_,
          filterContents_})
        action->setEnabled(loaded);
    if (find_) find_->setEnabled(loaded && tab && tab->supportsTextSearch());
    if (findNext_) findNext_->setEnabled(tab && tab->canFindNext());
    if (findPrevious_) findPrevious_->setEnabled(tab && tab->canFindPrevious());

    const auto mode = state.appearance;
    invert_->setChecked(mode == AppearanceMode::Inverted);
    for (int i = 0; i < appearance_.size(); ++i) {
        appearance_[i]->setEnabled(tab != nullptr);
        appearance_[i]->setChecked(int(mode) == i);
    }

    back_->setEnabled(loaded && tab->canBack());
    forward_->setEnabled(loaded && tab->canForward());
    sidebar_->setChecked(tab && tab->sidebarVisible());
    followReading_->setChecked(tab && tab->outlineFollowsReading());
    retry_->setEnabled(tab && !loaded);
    nextTab_->setEnabled(tabs_->count() > 1);
    previousTab_->setEnabled(tabs_->count() > 1);
    for (int i = 0; i < tabSelection_.size(); ++i)
        tabSelection_[i]->setEnabled(i < tabs_->count());

    closeTab_->setText(tab ? "Close Tab" : "Close Window");
    setWindowTitle(tab ? tab->title() + " — My PDF Viewer" : "My PDF Viewer");
    setWindowFilePath(tab ? tab->document()->path : QString());
    statusBar()->showMessage(
        !pageError_.isEmpty()
            ? pageError_
            : (tab ? (loaded ? tab->document()->path : tab->error())
                   : "Open a PDF to begin"));
}

void MainWindow::rebuildWindowMenu() {
    windowMenu_->clear();
    qDeleteAll(windowMenu_->findChildren<QMenu *>(QString(),
                                                  Qt::FindDirectChildrenOnly));
    windowMenu_->addAction(nextTab_);
    windowMenu_->addAction(previousTab_);

    auto *select = windowMenu_->addMenu("Select Tab");
    for (auto *action : tabSelection_)
        select->addAction(action);

    windowMenu_->addSeparator();
    auto *newWindow = windowMenu_->addAction("Move Tab to New Window");
    newWindow->setEnabled(activeTab());
    connect(newWindow, &QAction::triggered, this, [this] {
        if (!application_.moveTabToNewWindow(activeTab()))
            statusBar()->showMessage(
                "Could not move tab; the source view was kept.");
    });

    auto *move = windowMenu_->addMenu("Move Tab to Window");
    int index = 0;
    for (auto *window : application_.windows()) {
        ++index;
        if (window == this) continue;

        auto *action = move->addAction(
            QString("Window %1 — %2").arg(index).arg(window->windowTitle()));
        QPointer<MainWindow> target(window);
        connect(action, &QAction::triggered, this, [this, target] {
            if (!target || !application_.transferTab(activeTab(), target))
                statusBar()->showMessage(
                    "Could not move tab; the source view was kept.");
        });
    }
    move->setEnabled(activeTab() && !move->actions().isEmpty());
#ifndef Q_OS_MACOS
    windowMenu_->addSeparator();
    for (auto *window : application_.windows()) {
        auto *action = windowMenu_->addAction(window->windowTitle());
        action->setCheckable(true);
        action->setChecked(window == this);
        QPointer<MainWindow> target(window);
        connect(action, &QAction::triggered, this, [target] {
            if (!target) return;

            if (target->isMinimized()) target->showNormal();

            target->show();
            target->raise();
            target->activateWindow();
        });
    }
#endif
}

void MainWindow::closeEvent(QCloseEvent *event) {
    for (auto *tab : tabs())
        application_.remember(tab);

    application_.stateChanged();
    closing_ = true;
    QMainWindow::closeEvent(event);
}

bool MainWindow::event(QEvent *event) {
    if (event->type() == QEvent::Move || event->type() == QEvent::Resize ||
        event->type() == QEvent::WindowStateChange)
        application_.stateChanged();

    if (event->type() == QEvent::WindowActivate) {
#ifdef Q_OS_MACOS
        setNativeWindowMenu(windowMenu_);
#endif
        application_.markActive(activeTab());
    }

    return QMainWindow::event(event);
}

void MainWindow::showPersistenceWarning(const QString &text) {
    persistenceWarning_->setText(text);
    persistenceWarning_->show();
}
