#include "app/application_controller.h"
#include "main_window.h"
#include "pdf_view.h"
#include "ui/tab_controller.h"

#include <QAction>
#include <QApplication>
#include <QCloseEvent>
#include <QDoubleSpinBox>
#include <QFileDialog>
#include <QLabel>
#include <QLineEdit>
#include <QMenuBar>
#include <QPointer>
#include <QPushButton>
#include <QSignalBlocker>
#include <QSpinBox>
#include <QStackedWidget>
#include <QStatusBar>
#include <QTabBar>
#include <QTabWidget>
#include <QToolBar>
#include <QVBoxLayout>

MainWindow::MainWindow(ApplicationController &application)
    : application_(application) {
    setWindowTitle("My PDF Viewer");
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
    newWindow->setShortcut(QKeySequence::New);
    connect(newWindow, &QAction::triggered, this,
            [this] { application_.createWindow(); });
    auto *open = fileMenu->addAction("Open…");
    open->setShortcut(QKeySequence::Open);
    connect(open, &QAction::triggered, this, &MainWindow::openDialog);
    duplicate_ = fileMenu->addAction("Duplicate Tab");
    duplicate_->setShortcut(QKeySequence("Ctrl+Shift+D"));
    connect(duplicate_, &QAction::triggered, this,
            [this] { application_.duplicateTab(activeTab()); });
    closeTab_ = fileMenu->addAction("Close Tab");
    closeTab_->setShortcut(QKeySequence::Close);
    connect(closeTab_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab())
            closeTab(tab);
        else
            close();
    });
    auto *closeWindow = fileMenu->addAction("Close Window");
    closeWindow->setShortcut(QKeySequence("Ctrl+Shift+W"));
    connect(closeWindow, &QAction::triggered, this, &QWidget::close);
    retry_ = fileMenu->addAction("Retry Opening PDF");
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
            tab->view()->goToPage(tab->view()->currentPage() - 1);
    });
    connect(next_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->goToPage(tab->view()->currentPage() + 1);
    });
    toolbar->addWidget(new QLabel(" Page ", toolbar));
    page_ = new QSpinBox(toolbar);
    page_->setKeyboardTracking(false);
    page_->setMinimumWidth(85);
    page_->setAccessibleName("Page number");
    toolbar->addWidget(page_);
    pageCount_ = new QLabel(toolbar);
    toolbar->addWidget(pageCount_);
    connect(page_, &QSpinBox::valueChanged, this, [this](int page) {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->goToPage(page);
    });
    connect(page_, &QSpinBox::editingFinished, this, [this] {
        page_->findChild<QLineEdit *>()->setModified(false);
        refreshControls();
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
    actualSize_->setShortcut(QKeySequence("Ctrl+0"));
    connect(actualSize_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->setScaleFactor(1);
    });
    fitWidth_ = toolbar->addAction("Fit width");
    connect(fitWidth_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->fitWidth();
    });
    toolbar->addSeparator();
    invert_ = toolbar->addAction("Invert colors");
    invert_->setCheckable(true);
    invert_->setShortcut(QKeySequence("Ctrl+I"));
    connect(invert_, &QAction::toggled, this, [this](bool inverted) {
        if (auto *tab = activeTab(); tab && tab->isLoaded()) {
            tab->view()->setAppearanceMode(inverted ? AppearanceMode::Inverted
                                                    : AppearanceMode::Normal);
            tab->view()->setInverted(inverted);
        }
    });

    auto *editMenu = menuBar()->addMenu("Edit");
    copy_ = editMenu->addAction("Copy");
    copy_->setShortcut(QKeySequence::Copy);
    connect(copy_, &QAction::triggered, this, [this] {
        if (page_->hasFocus())
            page_->findChild<QLineEdit *>()->copy();
        else if (zoom_->hasFocus())
            zoom_->findChild<QLineEdit *>()->copy();
        else if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->copySelection();
    });
    auto *viewMenu = menuBar()->addMenu("View");
    zoomIn_ = viewMenu->addAction("Zoom in");
    zoomIn_->setShortcuts({QKeySequence::ZoomIn, QKeySequence("Ctrl+=")});
    connect(zoomIn_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->setScaleFactor(tab->view()->scaleFactor() * 1.2);
    });
    zoomOut_ = viewMenu->addAction("Zoom out");
    zoomOut_->setShortcut(QKeySequence::ZoomOut);
    connect(zoomOut_, &QAction::triggered, this, [this] {
        if (auto *tab = activeTab(); tab && tab->isLoaded())
            tab->view()->setScaleFactor(tab->view()->scaleFactor() / 1.2);
    });
    viewMenu->addAction(actualSize_);
    viewMenu->addAction(fitWidth_);
    viewMenu->addAction(invert_);

    windowMenu_ = menuBar()->addMenu("Window");
    nextTab_ = new QAction("Select Next Tab", this);
    nextTab_->setShortcuts(
        {QKeySequence("Ctrl+Shift+]"), QKeySequence("Meta+Tab")});
    connect(nextTab_, &QAction::triggered, this, [this] { cycleTab(1); });
    previousTab_ = new QAction("Select Previous Tab", this);
    previousTab_->setShortcuts(
        {QKeySequence("Ctrl+Shift+["), QKeySequence("Meta+Shift+Tab")});
    connect(previousTab_, &QAction::triggered, this, [this] { cycleTab(-1); });
    // Persistent actions keep shortcuts working even before the menu is opened.
    addAction(nextTab_);
    addAction(previousTab_);
    for (int i = 0; i < 9; ++i) {
        auto *select = new QAction(QString("Select Tab %1").arg(i + 1), this);
        select->setShortcut(QKeySequence(QString("Ctrl+%1").arg(i + 1)));
        addAction(select);
        tabSelection_.append(select);
        connect(select, &QAction::triggered, this, [this, i] {
            if (i < tabs_->count()) tabs_->setCurrentIndex(i);
        });
    }
    connect(windowMenu_, &QMenu::aboutToShow, this,
            &MainWindow::rebuildWindowMenu);
    rebuildWindowMenu();
    refreshControls();
}

void MainWindow::openDialog() {
    const auto paths = QFileDialog::getOpenFileNames(this, "Open PDFs", {},
                                                     "PDF files (*.pdf)");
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
    connect(tab, &TabController::changed, this, [this, tab] {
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
    removeTab(tab);
    delete tab;
    if (!tabs_->count()) close();
}
void MainWindow::bindActiveTab() {
    disconnect(activeConnection_);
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
    const int count = pdf ? pdf->pageCount() : 0;
    const int current = pdf ? pdf->currentPage() : 0;
    const bool loaded = pdf != nullptr;
    const QSignalBlocker blockPage(page_), blockZoom(zoom_),
        blockInvert(invert_);
    if (page_->maximum() != count) page_->setRange(loaded ? 1 : 0, count);
    if (!page_->hasFocus()) page_->setValue(current);
    page_->setEnabled(loaded);
    pageCount_->setText(QString(" / %1 ").arg(count));
    zoom_->setEnabled(loaded);
    if (!zoom_->hasFocus())
        zoom_->setValue(pdf ? pdf->scaleFactor() * 100.0 : 100);
    previous_->setEnabled(current > 1);
    next_->setEnabled(loaded && current < count);
    for (auto *action : {fitWidth_, actualSize_, invert_, copy_, zoomIn_,
                         zoomOut_, duplicate_})
        action->setEnabled(loaded);
    invert_->setChecked(pdf && pdf->captureState().appearance ==
                                   AppearanceMode::Inverted);
    retry_->setEnabled(tab && !loaded);
    nextTab_->setEnabled(tabs_->count() > 1);
    previousTab_->setEnabled(tabs_->count() > 1);
    for (int i = 0; i < tabSelection_.size(); ++i)
        tabSelection_[i]->setEnabled(i < tabs_->count());
    closeTab_->setText(tab ? "Close Tab" : "Close Window");
    setWindowTitle(tab ? tab->title() + " — My PDF Viewer" : "My PDF Viewer");
    setWindowFilePath(tab ? tab->document()->path : QString());
    statusBar()->showMessage(
        tab ? (loaded ? tab->document()->path : tab->error())
            : "Open a PDF to begin");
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
}
void MainWindow::closeEvent(QCloseEvent *event) {
    closing_ = true;
    QMainWindow::closeEvent(event);
}
bool MainWindow::event(QEvent *event) {
    if (event->type() == QEvent::WindowActivate)
        application_.markActive(activeTab());
    return QMainWindow::event(event);
}
