#include "main_window.h"
#include "pdf_view.h"

#include <QAction>
#include <QDoubleSpinBox>
#include <QFileDialog>
#include <QFileInfo>
#include <QLabel>
#include <QLineEdit>
#include <QMenuBar>
#include <QMessageBox>
#include <QSignalBlocker>
#include <QSpinBox>
#include <QStatusBar>
#include <QToolBar>

MainWindow::MainWindow() : pdf_(createPdfView().release()) {
    setWindowTitle("My PDF Viewer");
    resize(1100, 900);
    setMinimumSize(700, 450);
    setCentralWidget(pdf_);

    auto *toolbar = addToolBar("Reading controls");
    toolbar->setMovable(false);
    auto *open = toolbar->addAction("Open…");
    open->setShortcut(QKeySequence::Open);
    connect(open, &QAction::triggered, this, [this] {
        const auto path = QFileDialog::getOpenFileName(this, "Open PDF", {},
                                                       "PDF files (*.pdf)");
        if (!path.isEmpty()) openFile(path);
    });
    toolbar->addSeparator();
    previous_ = toolbar->addAction("Previous");
    next_ = toolbar->addAction("Next");
    connect(previous_, &QAction::triggered, this,
            [this] { pdf_->goToPage(pdf_->currentPage() - 1); });
    connect(next_, &QAction::triggered, this,
            [this] { pdf_->goToPage(pdf_->currentPage() + 1); });
    toolbar->addWidget(new QLabel(" Page ", toolbar));
    page_ = new QSpinBox(toolbar);
    page_->setKeyboardTracking(false);
    page_->setMinimumWidth(85);
    page_->setAccessibleName("Page number");
    toolbar->addWidget(page_);
    pageCount_ = new QLabel(toolbar);
    toolbar->addWidget(pageCount_);
    connect(page_, &QSpinBox::valueChanged, this,
            [this](int page) { pdf_->goToPage(page); });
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
    connect(zoom_, &QDoubleSpinBox::valueChanged, this,
            [this](double percent) { pdf_->setScaleFactor(percent / 100.0); });
    connect(zoom_, &QDoubleSpinBox::editingFinished, this, [this] {
        zoom_->findChild<QLineEdit *>()->setModified(false);
        refreshControls();
    });
    actualSize_ = toolbar->addAction("100%");
    actualSize_->setShortcut(QKeySequence("Ctrl+0"));
    connect(actualSize_, &QAction::triggered, this,
            [this] { pdf_->setScaleFactor(1.0); });
    fitWidth_ = toolbar->addAction("Fit width");
    connect(fitWidth_, &QAction::triggered, this, [this] { pdf_->fitWidth(); });
    toolbar->addSeparator();
    invert_ = toolbar->addAction("Invert colors");
    invert_->setCheckable(true);
    invert_->setShortcut(QKeySequence("Ctrl+I"));
    connect(invert_, &QAction::toggled, this, [this](bool inverted) {
        pdf_->setAppearanceMode(inverted ? AppearanceMode::Inverted
                                         : AppearanceMode::Normal);
        pdf_->setInverted(inverted);
    });

    auto *fileMenu = menuBar()->addMenu("File");
    fileMenu->addAction(open);
    auto *quit = fileMenu->addAction("Quit");
    quit->setShortcut(QKeySequence::Quit);
    quit->setMenuRole(QAction::QuitRole);
    connect(quit, &QAction::triggered, this, &QWidget::close);
    auto *editMenu = menuBar()->addMenu("Edit");
    auto *copy = editMenu->addAction("Copy");
    copy->setShortcut(QKeySequence::Copy);
    connect(copy, &QAction::triggered, this, [this] {
        if (page_->hasFocus())
            page_->findChild<QLineEdit *>()->copy();
        else if (zoom_->hasFocus())
            zoom_->findChild<QLineEdit *>()->copy();
        else
            pdf_->copySelection();
    });
    auto *viewMenu = menuBar()->addMenu("View");
    auto *zoomIn = viewMenu->addAction("Zoom in");
    zoomIn->setShortcuts({QKeySequence::ZoomIn, QKeySequence("Ctrl+=")});
    connect(zoomIn, &QAction::triggered, this,
            [this] { pdf_->setScaleFactor(pdf_->scaleFactor() * 1.2); });
    auto *zoomOut = viewMenu->addAction("Zoom out");
    zoomOut->setShortcut(QKeySequence::ZoomOut);
    connect(zoomOut, &QAction::triggered, this,
            [this] { pdf_->setScaleFactor(pdf_->scaleFactor() / 1.2); });
    viewMenu->addAction(actualSize_);
    viewMenu->addAction(fitWidth_);
    viewMenu->addAction(invert_);

    statusBar()->showMessage("Open a PDF to begin");
    connect(pdf_, &PdfView::stateChanged, this, &MainWindow::refreshControls);
    connect(
        pdf_, &PdfView::navigationRequested, this,
        [this](Destination destination, Qt::KeyboardModifiers modifiers) {
            if (modifiers.testFlag(Qt::ControlModifier)) {
                auto *window = new MainWindow;
                window->setAttribute(Qt::WA_DeleteOnClose);
                QString error;
                if (!window->pdf_->attachRevision(pdf_->revision(), error)) {
                    delete window;
                    statusBar()->showMessage(error);
                    return;
                }
                auto state = pdf_->captureState();
                state.anchor = destination.anchor;
                if (destination.zoom) state.zoom = *destination.zoom;
                window->pdf_->restoreState(state);
                window->invert_->setChecked(invert_->isChecked());
                window->setWindowTitle(windowTitle());
                window->show();
                window->pdf_->focusDocument();
            } else {
                pdf_->navigate(destination);
            }
        });
    refreshControls();
}

bool MainWindow::openFile(const QString &path) {
    QString error;
    static RevisionId generation = 0;
    auto revision = preparePdfDocument(QFileInfo(path).absoluteFilePath(),
                                       ++generation, error);
    if (!revision || !pdf_->attachRevision(std::move(revision), error)) {
        QMessageBox::warning(this, "Cannot open PDF", error);
        return false;
    }
    setWindowTitle(QFileInfo(path).fileName() + " — My PDF Viewer");
    setWindowFilePath(QFileInfo(path).absoluteFilePath());
    statusBar()->showMessage(QFileInfo(path).absoluteFilePath());
    pdf_->focusDocument();
    refreshControls();
    return true;
}

void MainWindow::refreshControls() {
    const int count = pdf_->pageCount();
    const int current = pdf_->currentPage();
    const bool loaded = count > 0;
    const QSignalBlocker blockPage(page_), blockZoom(zoom_);
    if (page_->maximum() != count) page_->setRange(loaded ? 1 : 0, count);
    if (!page_->hasFocus()) page_->setValue(current);
    page_->setEnabled(loaded);
    pageCount_->setText(QString(" / %1 ").arg(count));
    zoom_->setEnabled(loaded);
    if (!zoom_->hasFocus()) zoom_->setValue(pdf_->scaleFactor() * 100.0);
    previous_->setEnabled(current > 1);
    next_->setEnabled(loaded && current < count);
    fitWidth_->setEnabled(loaded);
    actualSize_->setEnabled(loaded);
    invert_->setEnabled(loaded);
}
