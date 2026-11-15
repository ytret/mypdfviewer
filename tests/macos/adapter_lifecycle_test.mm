#include "adapter_fixture.h"
#include "adapter_test.h"
#include "platform/macos/document/read_only_pdf_document.h"

using namespace adapter_test;

void AdapterTest::init() {
    QVERIFY2(adapter_test::testDisplayIsAvailable(),
             qPrintable(adapter_test::testDisplayDescription()));
}

void AdapterTest::initTestCase() {
    application_ = std::make_unique<ApplicationController>();
    // A test executable is not launched by Finder as a foreground .app.
    // Establish that policy before tests that send native keyboard events.
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [NSApp activate];
}

void AdapterTest::cleanup() {
    for (auto *window : application_->windows())
        window->close();
    QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
}

void AdapterTest::cleanupTestCase() { application_.reset(); }

void AdapterTest::fileLifecycle() {
    QTemporaryDir temp;
    const auto path = temp.filePath("watched.pdf");
    auto write = [](const QString &path, const QByteArray &bytes, bool atomic) {
        if (atomic) {
            QSaveFile file(path);
            return file.open(QIODevice::WriteOnly) &&
                   file.write(bytes) == bytes.size() && file.commit();
        }
        QFile file(path);
        return file.open(QIODevice::WriteOnly | QIODevice::Truncate) &&
               file.write(bytes) == bytes.size();
    };
    QVERIFY(write(path, fixture(), false));
    auto &app = *application_;
    auto *first = app.openFile(path);
    auto *second = app.duplicateTab(first);
    auto *otherWindow = app.createWindow();
    QVERIFY(app.transferTab(second, otherWindow));
    second = otherWindow->activeTab();
    QTRY_VERIFY(first->view()->isReady());
    QTRY_VERIFY(second->view()->isReady());
    first->restoreState(
        {{3, {0, .2}}, {ZoomMode::Manual, 1.7}, AppearanceMode::Inverted});
    second->restoreState(
        {{1, {0, .1}}, {ZoomMode::FitPage, 1}, AppearanceMode::Normal});
    auto *tree = first->findChild<QTreeView *>();
    tree->expandAll();
    auto *search = first->findChild<QLineEdit *>();
    search->setText("Second");
    const auto firstId = first->id(), secondId = second->id();
    auto document = first->document();
    const auto documentId = document->id;
    const auto original = document->revision;
    QTRY_COMPARE(first->captureState().anchor.page, 3);
    QVERIFY(first->navigate({{0, {}}, {}}));
    QVERIFY(first->navigate({{3, {0, .2}}, {}}));

    // A partial external write leaves every loaded view and shared bytes
    // intact.
    QVERIFY(write(path, "partial", false));
    QTRY_VERIFY(!document->error.isEmpty());
    QCOMPARE(document->revision, original);
    QCOMPARE(first->view()->revision(), original);
    QCOMPARE(second->view()->revision(), original);
    QCOMPARE(original->bytes(), fixture());
    auto messages = first->findChildren<QLabel *>();
    QVERIFY(std::any_of(messages.begin(), messages.end(), [](QLabel *label) {
        return label->text().contains("Keeping the previous version") &&
               !label->isHidden();
    }));

    // Atomic rename-over publication updates all windows and clamps
    // shortening.
    const auto shortened = fixture(true, 2);
    QVERIFY(write(path, shortened, true));
    QTRY_COMPARE_WITH_TIMEOUT(document->revision->pageCount(), 2, 5000);
    QTRY_VERIFY(first->view()->isReady());
    QTRY_VERIFY(second->view()->isReady());
    QCOMPARE(first->id(), firstId);
    QCOMPARE(second->id(), secondId);
    QCOMPARE(document->id, documentId);
    QCOMPARE(first->view()->revision(), document->revision);
    QCOMPARE(second->view()->revision(), document->revision);
    QTRY_COMPARE(first->captureState().anchor.page, 1);
    QCOMPARE(first->captureState().zoom.mode, ZoomMode::Manual);
    QCOMPARE(first->captureState().zoom.factor, 1.7);
    QCOMPARE(first->captureState().appearance, AppearanceMode::Inverted);
    QCOMPARE(second->captureState().zoom.mode, ZoomMode::FitPage);
    QCOMPARE(second->captureState().appearance, AppearanceMode::Normal);
    QCOMPARE(search->text(), QString("Second"));
    QVERIFY(tree->currentIndex().isValid());
    first->back();
    QTRY_COMPARE(first->captureState().anchor.page, 0);
    QVERIFY(!first->canBack()); // Removed page 4 was pruned, rather than
                                // clamped.
    first->forward();
    QTRY_COMPARE(first->captureState().anchor.page, 1);
    QVERIFY(document->error.isEmpty());
    QFile source(path);
    QVERIFY2(source.open(QIODevice::ReadOnly),
             qPrintable(source.errorString()));
    QCOMPARE(source.readAll(), shortened); // Viewer never rewrites the PDF.
    source.close();

    // The watch is re-established: another in-place update is observed.
    QVERIFY(write(path, fixture(false), false));
    QTRY_COMPARE(document->revision->pageCount(), 4);
    QTRY_VERIFY(document->outline->rowCount() == 0);
    QCOMPARE(search->text(), QString("Second"));
    QCOMPARE(first->captureState().appearance, AppearanceMode::Inverted);

    // A same-directory rename retains ID, and the new path remains watched.
    const auto renamed = temp.filePath("renamed.pdf");
    QVERIFY(QFile::rename(path, renamed));
    QTRY_COMPARE(document->path, QFileInfo(renamed).canonicalFilePath());
    QCOMPARE(app.openFile(renamed), second);
    QCOMPARE(document->id, documentId);
    QVERIFY(write(renamed, shortened, true));
    QTRY_COMPARE(document->revision->pageCount(), 2);

    // Unresolved removal retains old views; recreating the path recovers.
    const auto retained = document->revision;
    QVERIFY(QFile::remove(renamed));
    QTRY_VERIFY(!document->error.isEmpty());
    QCOMPARE(first->view()->revision(), retained);
    QCOMPARE(second->view()->revision(), retained);
    QVERIFY(write(renamed, fixture(), true));
    QTRY_COMPARE(document->revision->pageCount(), 4);
    QTRY_VERIFY(document->error.isEmpty());
}

void AdapterTest::reloadTransactions() {
    QTemporaryDir temp;
    const auto path = temp.filePath("first.pdf");
    const auto replacement = temp.filePath("replacement.pdf");
    for (const auto &location : {path, replacement}) {
        QFile file(location);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(location == path ? fixture() : fixture(true, 2));
    }
    auto &app = *application_;
    auto *tab = app.openFile(path);
    auto *duplicate = app.duplicateTab(tab);
    auto document = tab->document();
    const auto original = document->revision;
    tab->restoreState(
        {{2, {0, .31}}, {ZoomMode::Manual, 1.4}, AppearanceMode::Inverted});
    duplicate->restoreState(
        {{1, {0, .12}}, {ZoomMode::FitWidth, 1}, AppearanceMode::Normal});
    auto saved = tab->captureState();
    auto duplicateSaved = duplicate->captureState();
    const auto connection =
        connect(&app.registry(), &DocumentRegistry::revisionStaging, this,
                [](DocumentRecord *, PdfRevision, bool &accepted) {
                    accepted = false;
                });
    QVERIFY(!app.registry().relocate(document, replacement));
    QCOMPARE(document->path, QFileInfo(path).canonicalFilePath());
    QCOMPARE(document->revision, original);
    QCOMPARE(tab->view()->revision(), original);
    QCOMPARE(duplicate->view()->revision(), original);
    QCOMPARE(tab->captureState().anchor.page, saved.anchor.page);
    QCOMPARE(tab->captureState().anchor.position, saved.anchor.position);
    QCOMPARE(tab->captureState().appearance, saved.appearance);
    QCOMPARE(duplicate->captureState().anchor.page, duplicateSaved.anchor.page);
    disconnect(connection);
    // Explicit Retry cancels the backoff and keeps shared views
    // coordinated.
    tab->retry();
    QTRY_VERIFY(document->error.isEmpty());
    QTRY_VERIFY(!document->preparing);

    // Queue an old read, then synchronously Locate a newer revision before
    // delivering its completion. The obsolete result must never be staged.
    int staged = 0;
    auto count =
        connect(&app.registry(), &DocumentRegistry::revisionStaging, this,
                [&staged](DocumentRecord *, PdfRevision, bool &) { ++staged; });
    app.registry().reload(document);
    QTest::qSleep(
        50); // Worker can finish, GUI callbacks intentionally withheld.
    QVERIFY(app.registry().relocate(document, replacement));
    const auto located = document->revision;
    QCOMPARE(located->pageCount(), 2);
    QTest::qWait(100);
    QCOMPARE(staged, 1);
    QCOMPARE(document->revision, located);
    QCOMPARE(document->path, QFileInfo(replacement).canonicalFilePath());
    disconnect(count);

    // Closing a record during preparation cannot resurrect it or emit
    // changes.
    DocumentRegistry registry;
    auto closing = registry.resolve(path);
    QSignalSpy changes(&registry, &DocumentRegistry::documentChanged);
    std::weak_ptr<DocumentRecord> weak = closing;
    registry.reload(closing);
    closing.reset();
    QVERIFY(weak.expired());
    QTest::qWait(100);
    QCOMPARE(changes.size(), 0);

    // Exhausted retries stop; a later directory event still recovers a
    // missing tab.
    const auto missing = temp.filePath("missing.pdf");
    auto absent = registry.resolve(missing);
    QTRY_VERIFY_WITH_TIMEOUT(!absent->reloadTimer.isActive() &&
                                 !absent->preparing && absent->retries == 4,
                             12000);
    QVERIFY(!absent->revision);
    QFile file(missing);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture());
    file.close();
    QTRY_VERIFY(absent->revision);
    QVERIFY(absent->error.isEmpty());
}

void AdapterTest::largeDocumentOpen() {
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to a large PDF.");
    QElapsedTimer timer;
    timer.start();
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QVERIFY(tab->isLoaded());
    const auto attached = timer.elapsed();
    QTRY_VERIFY(tab->view()->isReady());
    qInfo() << "Large PDF open: pages" << tab->view()->pageCount()
            << "attached ms" << attached << "ready ms" << timer.elapsed();

    // Validate every label and outline destination after the timed open.
    const auto revision = tab->document()->revision;
    compareRevisionMetadata(revision, makeDocument(revision->bytes()));
}

void AdapterTest::largeDocumentAcceptance() {
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty())
        QSKIP("Set MYPDFVIEWER_TEST_PDF to the supplied ARM manual.");
    QFile source(path);
    QVERIFY2(source.open(QIODevice::ReadOnly),
             qPrintable(source.errorString()));
    const auto hash =
        QCryptographicHash::hash(source.readAll(), QCryptographicHash::Sha256);
    source.close();
    QElapsedTimer elapsed;
    elapsed.start();
    auto &app = *application_;
    auto *tab = app.openFile(path);
    QVERIFY(tab->isLoaded());
    QTRY_VERIFY(tab->view()->isReady());
    const auto revision = tab->document()->revision;
    QVERIFY(revision->pageCount() > 100);
    QVERIFY(!revision->outline().isEmpty());
    qInfo() << "Large manual pages:" << revision->pageCount()
            << "open/ready ms:" << elapsed.elapsed();
    auto *window = app.windows().first();
    QCOMPARE(app.openFile(path, window), tab);
    QString error;
    QVERIFY(tab->enterPage("#69", error));
    QTRY_COMPARE(tab->captureState().anchor.page, 68);
    auto *duplicate = app.duplicateTab(tab);
    auto *other = app.createWindow();
    QVERIFY(app.transferTab(duplicate, other));
    duplicate = other->activeTab();
    QTRY_VERIFY(duplicate->view()->isReady());
    QVERIFY(duplicate->enterPage("#100", error));
    QTRY_COMPARE(duplicate->captureState().anchor.page, 99);
    QCOMPARE(tab->captureState().anchor.page, 68);
    bool checkedLabel = false;

    for (int page = 0; page < revision->pageCount(); ++page) {
        const auto label = revision->pageLabels()[page];
        if (label == QString::number(page + 1) ||
            revision->resolvePage(label, error) != page)
            continue;
        QVERIFY(tab->enterPage(label, error));
        QTRY_COMPARE(tab->captureState().anchor.page, page);
        checkedLabel = true;
        break;
    }

    QVERIFY2(checkedLabel,
             "The representative manual should contain custom page labels");
    auto *tree = tab->findChild<QTreeView *>();
    auto *search = tab->findChild<QLineEdit *>();
    auto *filter = static_cast<OutlineFilter *>(tree->model());
    auto *model = tab->document()->outline.get();
    QModelIndex selected;
    auto findNested = [&](auto &&self, const QModelIndex &parent) -> void {
        for (int row = 0; row < model->rowCount(parent) && !selected.isValid();
             ++row) {
            auto index = model->index(row, 0, parent);
            auto *node = model->node(index);
            if (parent.isValid() && node->destination &&
                node->destination->anchor.page > 0)
                selected = index;
            else
                self(self, index);
        }
    };
    findNested(findNested, {});
    QVERIFY(selected.isValid());
    const auto *node = model->node(selected);
    const auto before = tab->captureState().anchor.page;
    elapsed.restart();
    search->setText(node->title);
    const auto target = filter->mapFromSource(selected);
    QVERIFY(target.isValid());
    QVERIFY(target.parent().isValid());
    QCOMPARE(tab->captureState().anchor.page, before);
    qInfo() << "Large TOC filter ms:" << elapsed.elapsed();
    tree->setCurrentIndex(target);
    QTest::keyClick(tree, Qt::Key_Up);
    QTest::keyClick(tree, Qt::Key_Down);
    QCOMPARE(tree->currentIndex(), target);
    QTest::keyClick(tree, Qt::Key_Return);
    QTRY_COMPARE(tab->captureState().anchor.page,
                 node->destination->anchor.page);
    tab->back();
    QTRY_COMPARE(tab->captureState().anchor.page, before);
    tab->forward();
    QTRY_COMPARE(tab->captureState().anchor.page,
                 node->destination->anchor.page);
    QTest::keyClick(search, Qt::Key_Escape);
    QVERIFY(search->text().isEmpty());
    tab->view()->fitWidth();

    for (int width : {1080, 973, 972, 811, 812, 1080}) {
        resizeTestWindow(window, width, 760);
        QTest::qWait(40);
        auto *nativeView = native(tab->view());
        auto *scroll = scrollSurface(nativeView);
        QTRY_VERIFY(nativeView.documentView.frame.size.width <=
                    scroll.contentView.bounds.size.width + 1);
        QCOMPARE(tab->captureState().zoom.mode, ZoomMode::FitWidth);
    }

    tab->view()->setZoom({ZoomMode::FitPage, 1});
    QTRY_COMPARE(tab->captureState().zoom.mode, ZoomMode::FitPage);
    tab->view()->setZoom({ZoomMode::Manual, 1.25});
    QTRY_VERIFY(std::abs(tab->view()->scaleFactor() - 1.25) < .01);
    tab->setAppearance(AppearanceMode::Inverted);
    QTRY_VERIFY(pageIsInverted(native(tab->view())));
    tab->setAppearance(AppearanceMode::Normal);
    QTRY_VERIFY(!pageIsInverted(native(tab->view())));
    QVERIFY(source.open(QIODevice::ReadOnly));
    QCOMPARE(
        QCryptographicHash::hash(source.readAll(), QCryptographicHash::Sha256),
        hash);
}

void AdapterTest::largeDocumentLifecycle() {
    const auto sourcePath = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (sourcePath.isEmpty())
        QSKIP("Set MYPDFVIEWER_TEST_PDF to a large PDF for this opt-in "
              "check.");
    QFile source(sourcePath);
    QVERIFY2(source.open(QIODevice::ReadOnly),
             qPrintable(source.errorString()));
    const auto bytes = source.readAll();
    const auto sourceHash =
        QCryptographicHash::hash(bytes, QCryptographicHash::Sha256);
    source.close();
    QTemporaryDir temp;
    const auto path = temp.filePath("manual.pdf");
    QFile copy(path);
    QVERIFY(copy.open(QIODevice::WriteOnly));
    QCOMPARE(copy.write(bytes), bytes.size());
    copy.close();

    auto &app = *application_;
    auto *first = app.openFile(path);
    QVERIFY(first->isLoaded());
    auto document = first->document();
    QVERIFY(document->revision->pageCount() > 100);
    const int pageCount = document->revision->pageCount();

    first->restoreState(
        {{68, {0, .2}}, {ZoomMode::Manual, 1.5}, AppearanceMode::Inverted});
    auto *second = app.duplicateTab(first);
    auto *window = app.createWindow();
    QVERIFY(app.transferTab(second, window));
    second = window->activeTab();
    second->restoreState(
        {{99, {}}, {ZoomMode::FitWidth, 1}, AppearanceMode::Normal});
    QTRY_VERIFY(first->view()->isReady());
    QTRY_VERIFY(second->view()->isReady());
    const auto retained = document->revision;

    QVERIFY(copy.open(QIODevice::WriteOnly | QIODevice::Truncate));
    copy.write("partial update");
    copy.close();
    QTRY_VERIFY(!document->error.isEmpty());
    QCOMPARE(first->view()->revision(), retained);
    QCOMPARE(second->view()->revision(), retained);

    QSaveFile replacement(path);
    QVERIFY(replacement.open(QIODevice::WriteOnly));
    QCOMPARE(replacement.write(bytes), bytes.size());
    QVERIFY(replacement.commit());
    QTRY_VERIFY_WITH_TIMEOUT(document->revision != retained, 10000);
    QCOMPARE(document->revision->pageCount(), pageCount);

    QTRY_VERIFY(first->view()->isReady());
    QTRY_VERIFY(second->view()->isReady());
    QTRY_COMPARE(first->captureState().anchor.page, 68);
    QTRY_COMPARE(second->captureState().anchor.page, 99);
    QCOMPARE(first->captureState().zoom.factor, 1.5);
    QCOMPARE(first->captureState().appearance, AppearanceMode::Inverted);
    QCOMPARE(second->captureState().zoom.mode, ZoomMode::FitWidth);
    QCOMPARE(second->captureState().appearance, AppearanceMode::Normal);

    QVERIFY(copy.open(QIODevice::ReadOnly));
    QCOMPARE(
        QCryptographicHash::hash(copy.readAll(), QCryptographicHash::Sha256),
        sourceHash);
    QVERIFY2(source.open(QIODevice::ReadOnly),
             qPrintable(source.errorString()));
    QCOMPARE(
        QCryptographicHash::hash(source.readAll(), QCryptographicHash::Sha256),
        sourceHash);
}

void AdapterTest::foundation() {
    QTemporaryDir temp;
    QVERIFY(temp.isValid());
    QString path = temp.filePath("fixture.pdf");
    const QByteArray original = fixture();
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    QCOMPARE(file.write(original), original.size());
    file.close();
    QString error;
    auto revision = preparePdfDocument(path, 7, error);
    QVERIFY2(revision, qPrintable(error));
    QCOMPARE(revision->revision(), 7);
    QCOMPARE(revision->pageCount(), 4);
    QCOMPARE(revision->pageLabels(), QVector<QString>({"i", "ii", "20", "21"}));
    QCOMPARE(revision->outline().size(), 1);
    QCOMPARE(revision->outline()[0].destination->anchor.page, 3);
    QCOMPARE(revision->outline()[0].destination->zoom->factor, 1.5);

    QWidget first, second;
    resizeTestWindow(&first, 620, 500);
    resizeTestWindow(&second, 720, 550);
    auto *tabs = new QTabWidget(&first);
    auto *layout = new QVBoxLayout(&first);
    layout->addWidget(tabs);
    auto a = createPdfView(), b = createPdfView();
    tabs->addTab(a.get(), "Source");
    auto *other = new QVBoxLayout(&second);
    other->addWidget(b.get());
    QVERIFY(a->attachRevision(revision, error));
    QVERIFY(b->attachRevision(revision, error));
    QSignalSpy changes(a.get(), &PdfView::stateChanged);
    QSignalSpy ready(a.get(), &PdfView::readyForRestore);
    showTestWindow(&first);
    showTestWindow(&second);
    QTRY_VERIFY(a->isReady());
    QTRY_VERIFY(b->isReady());
    QCOMPARE(ready.count(), 1);
    QVERIFY(changes.count() > 0);
    PDFView *na = native(a.get());
    PDFView *nb = native(b.get());
    QVERIFY(na);
    QVERIFY(nb);
    QVERIFY(na.document != nb.document);
    QCOMPARE(na.displayMode, kPDFDisplaySinglePageContinuous);
    QCOMPARE(na.displayBox, kPDFDisplayBoxCropBox);
    QCOMPARE([na.document pageAtIndex:0].annotations.lastObject.isReadOnly,
             YES);

    ViewState target{
        {1, {0.1, 0.35}}, {ZoomMode::Manual, 1.5}, AppearanceMode::Inverted};
    a->restoreState(target);
    QTRY_COMPARE(a->captureState().anchor.page, 1);
    QTRY_VERIFY(std::abs(na.scaleFactor - 1.5) < .01);
    QTRY_VERIFY(std::abs(a->captureState().anchor.position.y() - 0.35) < 0.02);
    QCOMPARE(a->captureState().appearance, AppearanceMode::Inverted);
    QCOMPARE(b->captureState().anchor.page, 0);
    QVERIFY(std::abs(b->scaleFactor() - 1.5) > 0.1);
    auto captured = a->captureState();
    a->setInverted(true);
    a->setInverted(false);
    na = native(a.get());
    QCOMPARE(a->captureState().anchor.position, captured.anchor.position);
    QCOMPARE(a->scaleFactor(), captured.zoom.factor);
    a->restoreState(
        {{2, {0.2, 0.15}}, {ZoomMode::Manual, 2.0}, AppearanceMode::Normal});
    QTRY_COMPARE(a->captureState().anchor.page, 2);
    QTRY_VERIFY(std::abs(na.scaleFactor - 2.0) < .01);
    QTRY_VERIFY(std::abs(a->captureState().anchor.position.y() - 0.15) < 0.02);
    captured = a->captureState();
    a->restoreState(captured);
    QTest::qWait(30);
    QVERIFY((a->captureState().anchor.position - captured.anchor.position)
                .manhattanLength() < 0.02);

    a->fitWidth();
    QTRY_COMPARE(a->captureState().zoom.mode, ZoomMode::FitWidth);
    const double oldScale = a->scaleFactor();
    resizeTestWindow(&first, 920, 500);
    QTRY_VERIFY(a->scaleFactor() > oldScale + 0.1);
    // Stop at many intermediate widths, in both directions. A settled fit
    // must not leave the document wider than its final native viewport.
    for (int width : {919, 817, 816, 703, 702, 581, 582, 704, 818, 920}) {
        resizeTestWindow(&first, width, 500);
        QTest::qWait(30);
        auto *scroll = [na.documentView enclosingScrollView];
        QTRY_VERIFY(na.documentView.frame.size.width <=
                    scroll.contentView.bounds.size.width + 1);
        QCOMPARE(a->captureState().zoom.mode, ZoomMode::FitWidth);
    }
    const auto beforeFit = changes.count();
    a->setZoom({ZoomMode::FitPage, 1});
    QTRY_COMPARE(a->captureState().zoom.mode, ZoomMode::FitPage);
    // captureState includes queued intent for immediate checkpoints. Wait
    // for the native update before simulating a subsequent native gesture:
    // a fit still queued when the gesture arrives writes its own scale over
    // the gesture and keeps FitPage mode.
    QTRY_VERIFY(changes.count() > beforeFit);
    QTRY_VERIFY(nativeSettled(na));
    // A native gesture's scale notification must enter Manual mode.
    na.scaleFactor = 1.25;
    QTRY_COMPARE(a->captureState().zoom.mode, ZoomMode::Manual);
    QCOMPARE(a->scaleFactor(), 1.25);

    first.activateWindow();
    first.raise();
    activateNativeWindow(&first);
    QTRY_VERIFY(first.isActiveWindow());
    a->restoreState(
        {{0, {.1, .2}}, {ZoomMode::Manual, 2}, AppearanceMode::Normal});
    auto *clip = scrollSurface(na).contentView;
    QTRY_VERIFY(std::abs(na.scaleFactor - 2) < .01);
    QTRY_VERIFY(std::abs(a->captureState().anchor.position.y() - .2) < .01);
    // Native cursor/selection assertions require the demand handoff, not
    // just the logical anchor or the scale applied behind previews.
    QTRY_VERIFY(previewSurface(na).hidden);
    const NSRect beforePan = clip.bounds;
    const NSPoint panStart =
        [clip convertPoint:NSMakePoint(NSMidX(beforePan), NSMidY(beforePan))
                    toView:nil];
    const NSPoint panEnd = NSMakePoint(panStart.x - 50, panStart.y + 65);
    auto mouseEvent = [&](NSEventType type, NSPoint point) {
        const double time = NSProcessInfo.processInfo.systemUptime;
        return [NSEvent mouseEventWithType:type
                                  location:point
                             modifierFlags:0
                                 timestamp:time
                              windowNumber:na.window.windowNumber
                                   context:nil
                               eventNumber:1
                                clickCount:1
                                  pressure:1];
    };
    auto sendMouse = [&](NSEventType type, NSPoint point) {
        [na.window sendEvent:mouseEvent(type, point)];
    };
    // NSWindow routes synthetic mouseMoved through its active tracking
    // view. Put the physical pointer inside the pane first, regardless of
    // where the person running the suite left it, and restore it on exit.
    const QPoint savedCursor = QCursor::pos();
    auto restoreCursor = qScopeGuard([&] { QCursor::setPos(savedCursor); });
    const NSPoint screenPoint = [na.window convertPointToScreen:panStart];
    QCursor::setPos(qtPointFromScreenPoint(screenPoint.x, screenPoint.y));
    QTest::qWait(50);
    [NSCursor.arrowCursor set];
    sendMouse(NSEventTypeMouseMoved, panStart);
    // Browse hovers with an open hand and grabs only while panning.
    QVERIFY2(NSCursor.currentCursor == NSCursor.openHandCursor,
             "hovering the page must not show a grabbing hand");
    sendMouse(NSEventTypeLeftMouseDown, panStart);
    QVERIFY2(NSCursor.currentCursor == NSCursor.closedHandCursor,
             "a pan press must grab the page");
    sendMouse(NSEventTypeLeftMouseDragged, panEnd);
    const NSPoint afterDrag = clip.bounds.origin;
    QCOMPARE(qRound((afterDrag.x - beforePan.origin.x)), 50);
    QCOMPARE(qRound(std::abs(afterDrag.y - beforePan.origin.y)), 65);
    sendMouse(NSEventTypeLeftMouseUp, panEnd);
    QVERIFY2(NSCursor.currentCursor == NSCursor.openHandCursor,
             "releasing a pan must reopen the hand");
    QVERIFY(NSEqualPoints(clip.bounds.origin, afterDrag));
    QVERIFY(!na.currentSelection.string.length);
    // PreviewIdle keeps previews visible after a Browse pan. The next
    // press must pan immediately instead of being consumed by a demand
    // sync (which used to leave the cursor needing a second click).
    QTest::qWait(180);
    QVERIFY(!previewSurface(na).hidden);
    const NSPoint afterFirstPan = clip.bounds.origin;
    auto sendAppMouse = [&](NSEventType type, NSPoint point) {
        [NSApp sendEvent:mouseEvent(type, point)];
    };
    sendAppMouse(NSEventTypeMouseMoved, panStart);
    sendAppMouse(NSEventTypeLeftMouseDown, panStart);
    sendAppMouse(NSEventTypeLeftMouseDragged, panEnd);
    const NSPoint afterSecondPan = clip.bounds.origin;
    QCOMPARE(qRound(afterSecondPan.x - afterFirstPan.x), 50);
    QCOMPARE(qRound(std::abs(afterSecondPan.y - afterFirstPan.y)), 65);
    sendAppMouse(NSEventTypeLeftMouseUp, panEnd);
    QVERIFY(!previewSurface(na).hidden);

    a->restoreState({{0, {}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    QTRY_VERIFY(std::abs(na.scaleFactor - 1) < .01);
    QTRY_COMPARE(a->captureState().anchor.page, 0);
    QTRY_VERIFY(previewSurface(na).hidden);
    a->setPointerTool(PointerTool::SelectText);
    PDFPage *firstPage = [na.document pageAtIndex:0];
    const NSRect firstLetter = [firstPage characterBoundsAtIndex:0];
    const NSRect lastLetter = [firstPage characterBoundsAtIndex:6];
    auto textPoint = [&](NSPoint point) {
        return [na convertPoint:[na convertPoint:point fromPage:firstPage]
                         toView:nil];
    };
    const NSPoint selectStart =
        textPoint(NSMakePoint(NSMinX(firstLetter) + 1, NSMidY(firstLetter)));
    const NSPoint selectEnd =
        textPoint(NSMakePoint(NSMaxX(lastLetter) - 1, NSMidY(lastLetter)));
    sendMouse(NSEventTypeMouseMoved, selectStart);
    QVERIFY(NSCursor.currentCursor == NSCursor.IBeamCursor);
    const NSPoint beforeSelect = clip.bounds.origin;
    // PDFKit tracks the selection inside mouseDown's event loop.
    [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseDragged, selectEnd)
             atStart:NO];
    [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseUp, selectEnd) atStart:NO];
    sendMouse(NSEventTypeLeftMouseDown, selectStart);
    QTRY_VERIFY([na.currentSelection.string containsString:@"Adapter"]);
    QVERIFY(NSEqualPoints(clip.bounds.origin, beforeSelect));
    a->setPointerTool(PointerTool::Browse);

    QSignalSpy links(a.get(), &PdfView::navigationRequested);
    Destination clicked;
    Qt::KeyboardModifiers flags;
    connect(a.get(), &PdfView::navigationRequested, this,
            [&](Destination d, Qt::KeyboardModifiers f) {
                clicked = d;
                flags = f;
            });
    clickLink(na, NSEventModifierFlagCommand);
    QCOMPARE(links.count(), 1);
    QCOMPARE(clicked.anchor.page, 3);
    QVERIFY(flags.testFlag(Qt::ControlModifier));
    QCOMPARE(a->captureState().anchor.page, 0);
    // Plain click also emits intent; navigation belongs to shared code.
    clickLink(na, 0);
    QCOMPARE(links.count(), 2);
    QCOMPARE(a->captureState().anchor.page, 0);
    clickLink(na, 0, NSMakePoint(400, 625));
    QCOMPARE(links.count(), 2); // External-file action is consumed.
    QCOMPARE(a->captureState().anchor.page, 0);
    QVERIFY(a->navigate(clicked));
    QTRY_COMPARE(a->captureState().anchor.page, 3);
    QVERIFY(!a->navigate({{99, {}}, std::nullopt}));

    // Native text selection, responder focus, and Copy without
    // rasterization.
    a->setPointerTool(PointerTool::SelectText);
    a->focusDocument();
    na.currentSelection =
        [[na.document pageAtIndex:3] selectionForRange:NSMakeRange(0, 7)];
    [[NSPasteboard generalPasteboard] clearContents];
    QVERIFY([NSApp sendAction:@selector(copy:) to:nil from:nil]);
    QCOMPARE(QString::fromNSString([[NSPasteboard generalPasteboard]
                 stringForType:NSPasteboardTypeString]),
             QString("Adapter"));

    // Transfer conservatively: destroy the foreign host and recreate in
    // another tab/window from value state, never reparent a live NSView.
    captured = a->captureState();
    tabs->removeTab(0);
    a.reset();
    a = createPdfView();
    other->removeWidget(b.get());
    b->hide();
    other->addWidget(a.get());
    QVERIFY(a->attachRevision(revision, error));
    a->restoreState(captured);
    a->show();
    QTRY_VERIFY(a->isReady());
    QTRY_COMPARE(a->captureState().anchor.page, captured.anchor.page);
    QTRY_VERIFY(std::abs(a->captureState().anchor.position.y() -
                         captured.anchor.position.y()) < 0.02);
    QCOMPARE(a->scaleFactor(), captured.zoom.factor);
    QVERIFY(file.open(QIODevice::ReadOnly));
    QCOMPARE(
        QCryptographicHash::hash(file.readAll(), QCryptographicHash::Sha256),
        QCryptographicHash::hash(original, QCryptographicHash::Sha256));
    file.close();
    auto hidden = createPdfView();
    tabs->addTab(hidden.get(), "Deferred");
    // Keep another tab selected while the new native view is prepared.
    auto *placeholder = new QWidget;
    tabs->insertTab(0, placeholder, "Placeholder");
    tabs->setCurrentIndex(0);
    QVERIFY(hidden->attachRevision(revision, error));
    hidden->restoreState(target);
    QTest::qWait(20);
    QVERIFY(!hidden->isReady());
    tabs->setCurrentWidget(hidden.get());
    QTRY_VERIFY(hidden->isReady());
    QTRY_COMPARE(hidden->captureState().anchor.page, target.anchor.page);
    tabs->removeTab(tabs->indexOf(hidden.get()));
    hidden.reset();
    // Backing bytes survive source replacement, failure leaves view intact.
    QVERIFY(file.open(QIODevice::WriteOnly | QIODevice::Truncate));
    file.write("invalid");
    file.close();
    QVERIFY(!preparePdfDocument(path, 8, error));
    QVERIFY(!a->attachRevision({}, error));
    QCOMPARE(a->pageCount(), 4);
    QCOMPARE(revision->bytes(), original);
    a->restoreState(captured);
    a.reset(); // queued callbacks must not touch the destroyed view.
    QTest::qWait(30);
}
