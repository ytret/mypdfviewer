#include "adapter_fixture.h"
#include "adapter_test.h"
#include "platform/macos/rendering/resize_preview.h"
#include "platform/macos/view/read_only_pdf_view.h"

#include <limits>

using namespace adapter_test;

void AdapterTest::resizePixelHandoff() {
    QTemporaryDir temp;
    QFile file(temp.filePath("resize-pixels.pdf"));
    QVERIFY(file.open(QIODevice::WriteOnly));
    QByteArray text;
    for (int line = 0; line < 60; ++line)
        text += "BT /F1 9 Tf 50 " +
                QByteArray::number(750.0 - line * 10.125, 'f', 3) +
                " Td (Resize: fractional baselines and thin strokes) Tj ET\n";
    file.write(
        fixture(false, 28, text, "Times-Roman", {}, QSizeF(595.28, 800.125)));
    file.close();
    auto *tab = application_->openFile(file.fileName());
    QVERIFY(tab);
    // A document that failed to load has no native view; report that instead
    // of dereferencing the null pointer.
    QVERIFY2(tab->view(), qPrintable(tab->document()->error));
    QTRY_VERIFY(tab->view()->isReady());
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1095, 923);
    activateNativeWindow(window);
    auto *pdf = static_cast<ReadOnlyPDFView *>(native(tab->view()));
    NSView *host = pdf.superview;
    auto displacement = [](const QImage &before, const QImage &after) {
        const QRect region = after.rect().adjusted(80, 80, -80, -80);
        QPoint best;
        double minimum = std::numeric_limits<double>::infinity();
        for (int dy = -3; dy <= 3; ++dy)
            for (int dx = -3; dx <= 3; ++dx) {
                double error = 0;
                for (int y = region.top(); y <= region.bottom(); y += 2)
                    for (int x = region.left(); x <= region.right(); x += 2)
                        error += std::abs(qGray(after.pixel(x, y)) -
                                          qGray(before.pixel(x + dx, y + dy)));
                if (error < minimum) {
                    minimum = error;
                    best = QPoint(dx, dy);
                }
            }
        return best;
    };
    for (bool inverted : {false, true}) {
        tab->setAppearance(inverted ? AppearanceMode::Inverted
                                    : AppearanceMode::Normal);
        for (const ZoomState zoom : {ZoomState{ZoomMode::Manual, 1.137},
                                     ZoomState{ZoomMode::Manual, 1.82},
                                     ZoomState{ZoomMode::FitWidth, 1},
                                     ZoomState{ZoomMode::FitPage, 1}}) {
            resizeTestWindow(window, 1095, 923);
            QVERIFY(tab->navigate({{25, {.1, .2}}, zoom}));
            QVERIFY(waitForPreviewHidden(pdf));
            QTest::qWait(100);
            const QImage original = snapshot(host);
            // Switch to the resize raster at unchanged geometry, so any
            // displacement is introduced by the rendering path itself.
            ResizePreview *preview = [[ResizePreview alloc]
                initWithPDFView:pdf
                          state:tab->view()->captureState()];
            [host addSubview:preview positioned:NSWindowAbove relativeTo:nil];
            [preview resizeTo:pdf.frame.size];
            QTest::qWait(50);
            const QPoint start = displacement(original, snapshot(host));
            [preview removeFromSuperview];
            qInfo() << "Resize start" << int(zoom.mode) << pdf.scaleFactor
                    << inverted << start;
            QCOMPARE(start, QPoint());
            for (bool roundTrip : {false, true}) {
                [pdf viewWillStartLiveResize];
                resizeTestWindow(window, window->width() + 21,
                                 window->height() - 17);
                if (roundTrip)
                    resizeTestWindow(window, window->width() - 21,
                                     window->height() + 17);
                QTest::qWait(50);
                const QImage frozen = snapshot(host);
                [pdf viewDidEndLiveResize];
                QVERIFY(waitForPreviewHidden(pdf));
                QTest::qWait(100);
                const QImage settled = snapshot(host);
                QCOMPARE(frozen.size(), settled.size());
                const QPoint end = displacement(frozen, settled);
                qInfo() << "Resize end" << int(zoom.mode) << pdf.scaleFactor
                        << inverted << roundTrip << end;
                QCOMPARE(end, QPoint());
            }
        }
    }
}

void AdapterTest::reloadBannerLayout() {
    QTemporaryDir temp;
    const auto path = temp.filePath("reload.pdf");
    const auto replacement = temp.filePath("replacement.pdf");

    for (const auto &location : {path, replacement}) {
        QFile file(location);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture());
    }

    auto *tab = application_->openFile(path);
    auto *window = application_->windowFor(tab);
    QTRY_VERIFY(tab->view()->isReady());
    const auto revision = tab->view()->revision();
    // Scoped: the layout check below skips on a display too short for its
    // window, which must not leave the veto armed for later slots.
    auto reject = vetoRevisionStaging(*application_, this);
    QVERIFY(!application_->registry().relocate(tab->document(), replacement));
    QLabel *message = nullptr;

    for (auto *label : tab->findChildren<QLabel *>())
        if (label->text().startsWith("Could not update")) message = label;
    QVERIFY(message);

    for (const QSize size : {QSize(700, 450), QSize(1100, 900)}) {
        resizeTestWindow(window, size);
        QTest::qWait(30);
        QVERIFY(message->isVisible());
        QVERIFY(message->parentWidget()->height() < tab->height() / 4);
        QVERIFY(tab->view()->height() > tab->height() * .7);
        for (auto *button :
             message->parentWidget()->findChildren<QPushButton *>()) {
            QVERIFY(button->isVisible());
            QVERIFY(
                message->parentWidget()->rect().contains(button->geometry()));
        }
        QCOMPARE(tab->view()->revision(), revision);
    }

    reject.reset();
    tab->retry();
    QTRY_VERIFY(tab->document()->error.isEmpty());
    QTRY_VERIFY(!message->isVisible());
}

// A slot can abandon itself before its trailing cleanup: QSKIP under
// QTEST_THROW_ON_SKIP, or a failed comparison that returns. A revision veto
// armed for that slot must die with it, because the shared registry would
// otherwise reject every later load and leave the next tab without a native
// view.
void AdapterTest::reloadVetoStopsWithItsSlot() {
    QTemporaryDir temp;
    const auto vetoed = temp.filePath("vetoed.pdf");
    const auto next = temp.filePath("next.pdf");
    for (const auto &path : {vetoed, next}) {
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture());
    }

    {
        const auto reject = vetoRevisionStaging(*application_, this);
        // The veto applies while its slot is still running.
        QVERIFY(!application_->registry().resolve(vetoed)->revision);
    }

    auto *tab = application_->openFile(next);
    QVERIFY(tab);
    QVERIFY2(tab->view(), qPrintable(tab->document()->error));
    QTRY_VERIFY(tab->view()->isReady());
}

void AdapterTest::resizeReadingAnchor() {
    QString error;
    auto revision = preparePdfDocumentBytes(fixture(), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 1100, 700);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    auto *pdf = native(view.get());

    for (int page : {1, 2}) { // Ordinary and rotated/cropped pages.
        view->restoreState({{page, {0, .35}},
                            {ZoomMode::FitWidth, 1},
                            AppearanceMode::Normal});
        QTest::qWait(50);
        const auto anchor = view->captureState().anchor;
        PDFPage *nativePage = [pdf.document pageAtIndex:page];
        NSView *document = pdf.documentView;
        NSClipView *clip = document.enclosingScrollView.contentView;
        const NSRect box = [nativePage boundsForBox:kPDFDisplayBoxCropBox];
        const auto pageRect = [&] {
            return [document convertRect:[pdf convertRect:box
                                                 fromPage:nativePage]
                                fromView:pdf];
        };
        const double widthFraction =
            pageRect().size.width / clip.bounds.size.width;

        for (int cycle = 0; cycle < 6; ++cycle) {
            for (int width : {950, 850, 750, 920, 1100}) {
                resizeTestWindow(&window, width, 700);
                // The opaque preview covers native layout until the
                // controlled resize handoff confirms drawable pages.
                QTRY_VERIFY(previewSurface(pdf).hidden);
                const NSRect rect = pageRect();
                const NSRect visible = clip.documentVisibleRect;
                const double top = document.isFlipped
                                       ? NSMinY(visible) - NSMinY(rect)
                                       : NSMaxY(rect) - NSMaxY(visible);
                QVERIFY2(std::abs(rect.size.width -
                                  widthFraction * clip.bounds.size.width) < 2,
                         qPrintable(QString("Page width %1 at viewport %2")
                                        .arg(rect.size.width)
                                        .arg(clip.bounds.size.width)));
                QVERIFY2(
                    std::abs(top / rect.size.height - anchor.position.y()) <
                        .002,
                    qPrintable(
                        QString("Native anchor %1 expected %2 "
                                "at width %3 logical %4")
                            .arg(top / rect.size.height)
                            .arg(anchor.position.y())
                            .arg(width)
                            .arg(view->captureState().anchor.position.y())));
                QTest::qWait(20);
                const auto actual = view->captureState();
                QCOMPARE(actual.anchor.page, anchor.page);
                // At most roughly 1.6 PDF points on the 800-point page.
                QVERIFY2(std::abs(actual.anchor.position.y() -
                                  anchor.position.y()) < .002,
                         qPrintable(QString("Resize drift: %1 -> %2")
                                        .arg(anchor.position.y())
                                        .arg(actual.anchor.position.y())));
                QCOMPARE(actual.zoom.mode, ZoomMode::FitWidth);
                QVERIFY(pdf.documentView.frame.size.width <=
                        [pdf.documentView enclosingScrollView]
                                .contentView.bounds.size.width +
                            1);
            }
        }
    }
}

void AdapterTest::liveResizeFitWidth() {
    // A colored page gives us its edges and two reference marks in a
    // real window capture, including any stale page drawn over it.
    const auto drawing = "0.8 0.85 1 rg 0 0 600 800 re f\n"
                         "0.1 0.8 0.1 rg 0 455 600 10 re f\n"
                         "0.9 0.1 0.1 rg 70 0 18 800 re f\n";
    QString error;
    auto revision =
        preparePdfDocumentBytes(fixture(false, 2, drawing), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 580);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    NSView *host = native(view.get()).superview;

    for (bool inverted : {false, true}) {
        resizeTestWindow(&window, 880, 580);
        view->setInverted(inverted);
        auto *pdf = native(view.get());
        view->restoreState(
            {{0, {0, .35}},
             {ZoomMode::FitWidth, 1},
             inverted ? AppearanceMode::Inverted : AppearanceMode::Normal});
        QTest::qWait(150);
        const NSSize startSize = pdf.frame.size;
        const auto anchor = view->captureState().anchor;
        double topFraction = 0;

        auto verifyImage = [&](bool baseline) {
            const QImage image = snapshot(host);
            QVERIFY(!image.isNull());
            const auto pixel = [&](int x, int y) {
                return image.pixel(x, y) ^ (inverted ? 0xffffff : 0);
            };
            int left = image.width(), right = -1, redRuns = 0;
            bool lastRed = false;
            for (int x = 0; x < image.width(); ++x) {
                const QRgb color = pixel(x, 20);
                const bool red = qRed(color) - qBlue(color) > 80;
                if (red && !lastRed) ++redRuns;
                lastRed = red;
                if (red || qBlue(color) - qRed(color) > 25) {
                    left = std::min(left, x);
                    right = x;
                }
            }
            QCOMPARE(redRuns, 1);
            const int pageWidth = right - left + 1;
            const auto scale = pdf.window.backingScaleFactor;
            QVERIFY2(pageWidth >= image.width() * .97 - 16 * scale,
                     qPrintable(QString("Page width %1 in %2-pixel view")
                                    .arg(pageWidth)
                                    .arg(image.width())));
            int greenTop = -1;
            for (int y = 20; y < image.height(); ++y) {
                const QRgb color = pixel((left + right) / 2, y);
                if (qGreen(color) - qRed(color) > 80) {
                    greenTop = y;
                    break;
                }
            }
            QVERIFY(greenTop > 20);
            if (baseline) topFraction = double(greenTop) / pageWidth;
            QVERIFY2(std::abs(greenTop - topFraction * pageWidth) <= 3,
                     qPrintable(QString("Marker %1 expected %2")
                                    .arg(greenTop)
                                    .arg(topFraction * pageWidth)));
        };
        verifyImage(true);

        [pdf viewWillStartLiveResize];
        for (int width : {883, 1050, 1047, 760, 880, 1020}) {
            resizeTestWindow(&window, width, 580);
            QVERIFY(NSEqualSizes(pdf.frame.size, startSize));
            verifyImage(false);
        }
        [pdf viewDidEndLiveResize];
        QVERIFY(NSEqualSizes(pdf.frame.size, host.bounds.size));
        QCOMPARE(view->captureState().zoom.mode, ZoomMode::FitWidth);
        QVERIFY(std::abs(view->captureState().anchor.position.y() -
                         anchor.position.y()) < .002);
        verifyImage(false);
    }
}

void AdapterTest::liveResizeManualZoom() {
    QString error;
    auto revision = preparePdfDocumentBytes(fixture(false, 4000), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 580);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    QVERIFY(!view->testAttribute(Qt::WA_NativeWindow));
    PDFView *pdf = native(view.get());
    NSView *host = pdf.superview;

    for (double scale : {.75, 2.22}) {
        resizeTestWindow(&window, 880, 580);
        QSignalSpy changed(view.get(), &PdfView::stateChanged);
        constexpr int index = 1000;
        view->restoreState({{index, {.3, .35}},
                            {ZoomMode::Manual, scale},
                            AppearanceMode::Normal});
        QTRY_VERIFY(!changed.isEmpty());
        QTRY_COMPARE(pdf.scaleFactor, scale);
        const auto initialSize = pdf.frame.size;
        const auto anchor = view->captureState().anchor;
        QCOMPARE(anchor.page, index);
        PDFPage *page = [pdf.document pageAtIndex:index];
        const auto bounds = [page boundsForBox:kPDFDisplayBoxCropBox];
        const auto initialRect = [pdf convertRect:bounds fromPage:page];

        [pdf viewWillStartLiveResize];
        NSRect previewRect = NSZeroRect;
        for (const auto size : {QSize(880, 510), QSize(420, 510),
                                QSize(930, 545), QSize(1050, 670)}) {
            resizeTestWindow(&window, size);
            QVERIFY(NSEqualSizes(pdf.frame.size, initialSize));
            QCOMPARE(pdf.scaleFactor, scale);
            const auto pane = [host convertRect:host.bounds toView:nil];
            const auto frozen = [pdf convertRect:pdf.bounds toView:nil];
            QCOMPARE(NSMaxY(frozen), NSMaxY(pane));
            NSView *preview = host.subviews.lastObject;
            QVERIFY(preview != pdf);
            QVERIFY(NSEqualSizes(preview.frame.size, host.bounds.size));
            CALayer *first = preview.layer.sublayers.firstObject;
            QVERIFY(first.contents);
            previewRect = first.frame;
            QVERIFY(std::abs(NSWidth(previewRect) - bounds.size.width * scale) <
                    1);
            if (scale == 2.22 && size.width() == 420)
                QVERIFY(std::abs(NSMinX(previewRect) - NSMinX(initialRect)) <
                        2);
        }
        [pdf viewDidEndLiveResize];
        QVERIFY(NSEqualSizes(pdf.frame.size, host.bounds.size));
        QCOMPARE(pdf.scaleFactor, scale);
        const auto state = view->captureState();
        QCOMPARE(state.zoom.mode, ZoomMode::Manual);
        QCOMPARE(state.anchor.page, index);
        QVERIFY(std::abs(state.anchor.position.y() - anchor.position.y()) <
                .002);
        const NSRect rect = [pdf convertRect:bounds fromPage:page];
        const auto bottom =
            pdf.isFlipped ? NSHeight(pdf.bounds) - NSMaxY(rect) : NSMinY(rect);
        QVERIFY(std::abs(NSMinX(previewRect) - NSMinX(rect)) < 2);
        QVERIFY(std::abs(NSMinY(previewRect) - bottom) < 2);
    }
}

void AdapterTest::liveResizeContentsDivider() {
    QTemporaryDir temp;
    const auto path = temp.filePath("divider.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    QVERIFY(file.write(fixture(true, 200)) > 0);
    file.close();
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1100, 700);
    QTRY_VERIFY(tab->view()->isReady());

    if (!tab->sidebarVisible()) tab->toggleSidebar();
    auto *splitter = tab->findChild<QSplitter *>();
    QVERIFY(splitter);
    auto *handle = splitter->handle(1);
    QVERIFY(handle->isVisible());
    QVERIFY(splitter->opaqueResize());
    auto *pdf = native(tab->view());
    auto *host = pdf.superview;

    for (const auto mode : {ZoomMode::Manual, ZoomMode::FitWidth}) {
        splitter->setSizes({260, 840});
        QSignalSpy changed(tab->view(), &PdfView::stateChanged);
        QVERIFY(tab->navigate({{100, {0, .35}}, ZoomState{mode, 2.22}}));
        QTRY_VERIFY(!changed.isEmpty());
        // The queued zoom reaches PDFKit on a later run-loop turn. A drag that
        // starts before then has no state to freeze into a resize preview, so
        // AppKit resizes the native surface instead.
        QTRY_VERIFY(nativeSettled(pdf));
        const auto anchor = tab->view()->captureState().anchor;
        const double scale = pdf.scaleFactor;
        const auto original = pdf.frame.size;
        const int sidebar = splitter->sizes().first();
        const QPoint start = handle->mapToGlobal(handle->rect().center());
        QTest::mousePress(handle, Qt::LeftButton, {}, handle->rect().center());
        for (int delta : {40, 90, 60}) {
            const QPoint position = start + QPoint(delta, 0);
            QMouseEvent move(QEvent::MouseMove, handle->mapFromGlobal(position),
                             position, Qt::NoButton, Qt::LeftButton,
                             Qt::NoModifier);
            QApplication::sendEvent(handle, &move);
            QCoreApplication::processEvents();
            QCOMPARE(splitter->sizes().first(), sidebar + delta);
            QVERIFY(NSWidth(host.bounds) < original.width);
            QVERIFY(NSEqualSizes(pdf.frame.size, original));
            QCOMPARE(pdf.scaleFactor, scale);
            auto *preview = host.subviews.lastObject;
            QVERIFY(preview != pdf);
            QVERIFY(NSEqualSizes(preview.frame.size, host.bounds.size));
            QVERIFY(preview.layer.sublayers.firstObject.contents);
        }
        if (mode == ZoomMode::FitWidth) {
            QEvent lostGrab(QEvent::UngrabMouse);
            QApplication::sendEvent(handle, &lostGrab);
            QVERIFY(NSEqualSizes(pdf.frame.size, host.bounds.size));
        }
        QTest::mouseRelease(handle, Qt::LeftButton, {},
                            handle->rect().center());
        QVERIFY(NSEqualSizes(pdf.frame.size, host.bounds.size));
        QTRY_VERIFY([NSStringFromClass(host.subviews.lastObject.class)
            isEqualToString:@"OverlayScrollView"]);
        QCOMPARE(tab->view()->captureState().zoom.mode, mode);
        if (mode == ZoomMode::Manual)
            QCOMPARE(pdf.scaleFactor, scale);
        else
            QVERIFY(pdf.scaleFactor < scale);
        const auto after = tab->view()->captureState().anchor;
        QCOMPARE(after.page, anchor.page);
        QVERIFY(std::abs(after.position.y() - anchor.position.y()) < .002);
    }
}

void AdapterTest::tocResizeDoesNotScanTheWholeOutline() {
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
    if (path.isEmpty())
        QSKIP("Set MYPDFVIEWER_TEST_PDF to the supplied ARM manual.");
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1100, 700);
    QTRY_VERIFY(tab->view()->isReady());
    if (!tab->sidebarVisible()) tab->toggleSidebar();
    auto *tree = tab->findChild<QTreeView *>();
    auto *splitter = tab->findChild<QSplitter *>();
    auto *filter = tree ? static_cast<OutlineFilter *>(tree->model()) : nullptr;
    auto *model = tab->document()->outline.get();
    QVERIFY(tree && splitter && filter && model);

    // Expanding the largest section lays out hundreds of rows below the
    // viewport. Measuring them is proportional to the whole outline, so
    // the header must not do it once per drag step.
    QModelIndex largest;
    int mostChildren = 0;
    std::function<void(QModelIndex)> walk = [&](QModelIndex parent) {
        for (int row = 0; row < model->rowCount(parent); ++row) {
            const auto index = model->index(row, 0, parent);
            if (model->rowCount(index) > mostChildren) {
                mostChildren = model->rowCount(index);
                largest = index;
            }
            walk(index);
        }
    };
    walk({});
    QVERIFY(mostChildren > 50);
    for (auto parent = largest.parent(); parent.isValid();
         parent = parent.parent())
        tree->expand(filter->mapFromSource(parent));
    tree->expand(filter->mapFromSource(largest));
    QCoreApplication::processEvents();
    QVERIFY(tree->horizontalScrollBar()->maximum() > 0);

    QElapsedTimer elapsed;
    elapsed.start();
    for (int i = 0; i < 24; ++i) {
        tree->resize(240 + i * 5, tree->height());
        QCoreApplication::processEvents();
    }
    const qint64 perStep = elapsed.elapsed() / 24;
    qInfo() << "TOC resize per step ms:" << perStep
            << "expanded rows:" << mostChildren;
    // Resizing the sidebar used to rescan every laid-out row from the
    // header's size hint: ~40 ms per step with this outline.
    QVERIFY2(perStep < 10,
             qPrintable(QString("TOC resize step took %1 ms").arg(perStep)));
    QVERIFY(tree->horizontalScrollBar()->maximum() > 0);
}

void AdapterTest::liveResizeFitPage() {
    QString error;
    auto revision = preparePdfDocumentBytes(fixture(false, 2), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 580);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    QSignalSpy changed(view.get(), &PdfView::stateChanged);
    view->restoreState(
        {{0, {}}, {ZoomMode::FitPage, 1}, AppearanceMode::Normal});
    QTRY_VERIFY(!changed.isEmpty());
    PDFView *pdf = native(view.get());
    NSView *host = pdf.superview;
    const auto initialSize = pdf.frame.size;
    const double initialScale = pdf.scaleFactor;
    [pdf viewWillStartLiveResize];
    NSRect previewPage = NSZeroRect;

    for (const auto size :
         {QSize(405, 780), QSize(960, 530), QSize(830, 620)}) {
        resizeTestWindow(&window, size);
        QVERIFY(NSEqualSizes(pdf.frame.size, initialSize));
        QCOMPARE(pdf.scaleFactor, initialScale);
        NSView *preview = host.subviews.lastObject;
        CALayer *layer = preview.layer.sublayers.firstObject;
        QVERIFY(layer.contents);
        previewPage = layer.frame;
        QVERIFY(NSWidth(previewPage) <= NSWidth(preview.bounds));
        QVERIFY(NSHeight(previewPage) <= NSHeight(preview.bounds));
    }

    [pdf viewDidEndLiveResize];
    QVERIFY(NSEqualSizes(pdf.frame.size, host.bounds.size));
    QCOMPARE(view->captureState().zoom.mode, ZoomMode::FitPage);
    QCOMPARE(view->captureState().anchor.page, 0);
    PDFPage *page = [pdf.document pageAtIndex:0];
    const auto rect = [pdf convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                              fromPage:page];
    QVERIFY(std::abs(NSWidth(previewPage) - NSWidth(rect)) < 2);
    QVERIFY(std::abs(NSHeight(previewPage) - NSHeight(rect)) < 2);
}

void AdapterTest::liveResizeAfterScroll_data() {
    QTest::addColumn<int>("finalHeight");
    QTest::newRow("original-size") << 700;
    QTest::newRow("changed-size") << 720;
}

void AdapterTest::liveResizeAfterScroll() {
    QFETCH(int, finalHeight);
    // A colored band gives the page's on-screen position from a real
    // window capture. Resizing after scrolling must compose from the
    // reading position, not from PDFKit's last synchronized position.
    const auto drawing = "0.1 0.8 0.1 rg 0 500 600 12 re f\n";
    QString error;
    auto revision =
        preparePdfDocumentBytes(fixture(false, 6, drawing), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 700);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    QSignalSpy changed(view.get(), &PdfView::stateChanged);
    view->restoreState(
        {{0, {0, .2}}, {ZoomMode::Manual, 1.0}, AppearanceMode::Normal});
    QTRY_VERIFY(!changed.isEmpty());
    auto *pdf = native(view.get());
    QVERIFY(pdf);
    QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
    NSView *host = pdf.superview;
    NSScrollView *overlay = scrollSurface(pdf);
    NSClipView *clip = [pdf.documentView enclosingScrollView].contentView;
    QVERIFY(overlay);
    QVERIFY(clip);
    auto markerRow = [](const QImage &image) {
        const int x = image.width() / 2;
        for (int y = 0; y < image.height(); ++y) {
            const QRgb color = image.pixel(x, y);
            if (qGreen(color) - qRed(color) > 80 &&
                qGreen(color) - qBlue(color) > 80)
                return y;
        }
        return -1;
    };
    // WindowServer captures can arrive before the first frame is presented.
    auto visibleMarker = [&] {
        int row = -1;
        waitFor(
            [&] {
                row = markerRow(snapshot(host));
                return row >= 0;
            },
            3000);
        return row;
    };
    const int resting = visibleMarker();
    QVERIFY(resting >= 0);

    // Scroll within the page. Previews cover the view and PDFView stays
    // frozen until a demand sync.
    const NSPoint frozen = clip.bounds.origin;
    const NSPoint start = overlay.contentView.bounds.origin;
    const NSPoint at = [overlay convertPoint:NSMakePoint(100, 100) toView:nil];
    for (int step = 0; step < 4; ++step) {
        CGEventRef wheel = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -30);
        CGEventSetLocation(
            wheel, NSPointToCGPoint([pdf.window convertPointToScreen:at]));
        [overlay scrollWheel:[NSEvent eventWithCGEvent:wheel]];
        CFRelease(wheel);
        QCoreApplication::processEvents();
    }
    QTRY_VERIFY(!NSEqualPoints(start, overlay.contentView.bounds.origin));
    QTRY_VERIFY_WITH_TIMEOUT(!previewSurface(pdf).hidden, 2000);
    QTRY_VERIFY_WITH_TIMEOUT(
        ([&] {
            for (CALayer *layer in previewSurface(pdf).layer.sublayers)
                if (layer.contents) return true;
            return false;
        })(),
        3000);
    // PreviewIdle; stopping never starts a handoff.
    QVERIFY(waitForPreviewIdle(pdf));
    QVERIFY(NSEqualPoints(frozen, clip.bounds.origin));
    // The clip can keep nudging while AppKit finishes the scroll; wait for
    // the preview and the logical offset to settle before measuring.
    NSPoint settled = overlay.contentView.bounds.origin;
    for (int stable = 0; stable < 3;) {
        QTest::qWait(40);
        const NSPoint now = overlay.contentView.bounds.origin;
        stable = NSEqualPoints(now, settled) ? stable + 1 : 0;
        settled = now;
    }
    const int scrolled = visibleMarker();
    QVERIFY(scrolled >= 0);
    QVERIFY(std::abs(scrolled - resting) > 100);

    // The resize preview composes the page position implied by the
    // reader's anchor. AppKit also nudges the hidden overlay while it
    // flashes scroller knobs, so compare against the captured state
    // rather than against a second window capture.
    const NSSize initialFrame = pdf.frame.size;
    const double scale = pdf.window.backingScaleFactor;
    [pdf viewWillStartLiveResize];
    resizeTestWindow(&window, 880, 640);
    QVERIFY(NSEqualSizes(pdf.frame.size, initialFrame));
    const auto anchor = view->captureState().anchor;
    QCOMPARE(anchor.page, 0);
    // The green band starts 288 points below the crop-box top.
    const double expected = (288.0 - anchor.position.y() * 800.0) * scale;
    for (const int height : {760, finalHeight}) {
        resizeTestWindow(&window, 880, height);
        QVERIFY(NSEqualSizes(pdf.frame.size, initialFrame));
        // AppKit can nudge the hidden overlay while it flashes scroller
        // knobs, so allow one knob-flash step of slack.
        const auto live = view->captureState().anchor;
        QCOMPARE(live.page, 0);
        const double want = (288.0 - live.position.y() * 800.0) * scale;
        const int row = visibleMarker();
        QVERIFY2(std::abs(row - want) <= 20,
                 qPrintable(QString("Marker %1 expected %2 at height %3")
                                .arg(row)
                                .arg(want)
                                .arg(height)));
        QVERIFY2(
            std::abs(row - expected) <= 20,
            qPrintable(
                QString("Marker %1 drifted from %2").arg(row).arg(expected)));
        QVERIFY(std::abs(row - scrolled) <= 24);
    }
    const auto handoff = view->captureState().anchor;
    NSView *cover = host.subviews.lastObject;
    [pdf viewDidEndLiveResize];
    // The cover can be released immediately when cached rasters satisfy
    // the new layout; otherwise it must cover the asynchronous render.
    QVERIFY(NSEqualSizes(pdf.frame.size, host.bounds.size));
    QCOMPARE(view->captureState().anchor.page, anchor.page);
    QVERIFY(std::abs(view->captureState().anchor.position.y() -
                     handoff.position.y()) < .002);
    QVERIFY(std::abs(visibleMarker() -
                     (288.0 - handoff.position.y() * 800.0) * scale) <= 3);
    QTRY_VERIFY_WITH_TIMEOUT(cover.superview == nil, 5000);
}

void AdapterTest::scrollingPastPrefetchedPages() {
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());

    if (tab->view()->pageCount() < 8350)
        QSKIP("The jump uses pages around 8300 of the ARM manual");
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 655, 832);
    activateNativeWindow(window);
    auto *center = NSNotificationCenter.defaultCenter;

    for (bool inverted : {false, true}) {
        tab->setAppearance(inverted ? AppearanceMode::Inverted
                                    : AppearanceMode::Normal);
        constexpr int startPage = 8277;
        constexpr int targetPage = 8340;
        QVERIFY(tab->navigate(
            {{startPage, {0, .25}}, ZoomState{ZoomMode::Manual, 1.35}}));
        PDFView *pdf = native(tab->view());
        NSScrollView *scroll = scrollSurface(pdf);
        NSClipView *clip = scroll.contentView;
        QTRY_VERIFY(std::abs(pdf.scaleFactor - 1.35) < .001);
        QTest::qWait(1); // Deliver a same-scale queued navigation before
                         // synthetic input.
        QTRY_VERIFY(previewSurface(pdf).hidden);
        const NSRect rect = logicalPageRect(pdf, targetPage);
        const auto visible = clip.documentVisibleRect;
        QVERIFY(NSHeight(rect) > NSHeight(visible));
        [center postNotificationName:NSScrollViewWillStartLiveScrollNotification
                              object:scroll];
        NSPoint origin = clip.bounds.origin;
        origin.y = NSMidY(rect) - NSHeight(clip.bounds) / 2;
        [clip scrollToPoint:origin];
        [center postNotificationName:NSScrollViewDidLiveScrollNotification
                              object:scroll];
        QVERIFY(!previewSurface(pdf).hidden);
        CALayer *paper = nil;
        for (CALayer *layer in previewSurface(pdf).layer.sublayers) {
            if (std::abs(NSHeight(layer.frame) - NSHeight(rect)) < 1) {
                paper = layer;
                break;
            }
        }
        QVERIFY(paper);
        QVERIFY(!paper.contents);
        QVERIFY(CGColorEqualToColor(
            paper.backgroundColor,
            CGColorGetConstantColor(inverted ? kCGColorBlack : kCGColorWhite)));
        // Keep the gesture active while the worker fills the visible page.
        auto fill = [&] {
            [center postNotificationName:NSScrollViewDidLiveScrollNotification
                                  object:scroll];
            for (CALayer *layer in previewSurface(pdf).layer.sublayers)
                if ([layer.name
                        hasPrefix:[NSString
                                      stringWithFormat:@"%d:", targetPage]])
                    return layer.contents != nil;
            return false;
        };
        QTRY_VERIFY_WITH_TIMEOUT(fill(), 2000);
        QVERIFY(!previewSurface(pdf).hidden);
        QTest::qWait(150);
        QVERIFY(!previewSurface(pdf).hidden);
        QCOMPARE(tab->view()->captureState().anchor.page, targetPage);
    }
}

void AdapterTest::scrollingAcrossPageGap() {
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());

    if (tab->view()->pageCount() < 4000)
        QSKIP("Bounds coalescing is for large documents");
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1380, 980);
    activateNativeWindow(window);
    tab->setAppearance(AppearanceMode::Inverted);
    constexpr int page = 15;
    QVERIFY(
        tab->navigate({{page, {0, .25}}, ZoomState{ZoomMode::Manual, 1.82}}));
    PDFView *pdf = native(tab->view());
    QTRY_COMPARE(tab->view()->captureState().anchor.page, page);
    QTRY_VERIFY(std::abs(pdf.scaleFactor - 1.82) < .001);
    NSScrollView *scroll = scrollSurface(pdf);
    NSClipView *clip = scroll.contentView;
    auto pageRect = [pdf](int index) { return logicalPageRect(pdf, index); };
    const auto current = pageRect(page);
    const auto next = pageRect(page + 1);
    const bool flipped = true;
    const double gap = flipped ? NSMinY(next) - NSMaxY(current)
                               : NSMinY(current) - NSMaxY(next);
    QVERIFY(gap > 6);
    const double offset =
        1 - (clip.documentVisibleRect.size.height + 20) / current.size.height;
    QVERIFY(tab->navigate({{page, {0, offset}}, std::nullopt}));
    auto gapEntry = [clip, current] {
        const auto visible = clip.documentVisibleRect;
        return flipped ? NSMaxY(visible) - NSMaxY(current)
                       : NSMinY(current) - NSMinY(visible);
    };
    QTRY_VERIFY(std::abs(gapEntry() + 20) < 1);

    bool sawGap = false;

    for (int step = 0; step < 12; ++step) {
        CGEventRef wheel = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -6);
        [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
        CFRelease(wheel);
        QTest::qWait(3);
        const double distance = gapEntry();
        if (distance > 1 && distance < gap - 1) {
            sawGap = true;
            QVERIFY2(!previewSurface(pdf).hidden,
                     "The empty gap requires no PDFKit visibility check");
            break;
        }
    }

    QVERIFY(sawGap);
    QTest::qWait(150);
    QVERIFY(!previewSurface(pdf).hidden);
}

void AdapterTest::readingSnapshotLatency() {
    QString error;
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
    auto revision = path.isEmpty()
                        ? preparePdfDocumentBytes(fixture(), 1, error)
                        : preparePdfDocument(path, 1, error);
    QVERIFY2(revision, qPrintable(error));

    if (path.isEmpty()) {
        QVector<OutlineNode> outline;
        for (int i = 0; i < 16000; ++i)
            outline.append({quint64(i + 1),
                            QString("Section %1").arg(i),
                            Destination{{i % 4, {0, 0}}, {}},
                            {}});
        revision = std::make_shared<PdfDocument>(
            1, revision->bytes(), revision->pageLabels(), std::move(outline));
    }

    auto document = std::make_shared<DocumentRecord>();
    document->revision = revision;
    document->outline = std::make_shared<OutlineModel>(revision);
    DocumentRegistry registry;

    // Keep this diagnostic hidden; no physical scroll input is needed.
    TabController tab(document, registry);
    auto *tree = tab.findChild<QTreeView *>();
    QVERIFY(tree);
    tree->expand(tree->model()->index(0, 0));
    QElapsedTimer timer;
    timer.start();
    auto reading = tab.captureReading();
    const double elapsed = timer.nsecsElapsed() / 1e6;
    qInfo() << "Reading snapshot milliseconds" << elapsed;
    QVERIFY(!reading.sidebar["expanded"].toArray().isEmpty());
    QVERIFY2(elapsed < 16.7,
             "Reading-state checkpoint blocked a display frame");

    // A checkpoint captures each tab for both its window and its document
    // resume record. Repeated scroll-only saves must reuse expansion data.
    timer.restart();

    for (int i = 0; i < 10; ++i)
        QCOMPARE(tab.captureReading().sidebar, reading.sidebar);
    const double repeated = timer.nsecsElapsed() / 1e6;
    qInfo() << "Ten unchanged snapshots milliseconds" << repeated;
    QVERIFY2(repeated < 16.7,
             "Repeated checkpoints walked an unchanged outline");

    auto *search = tab.findChild<QLineEdit *>();
    QVERIFY(search);
    search->setText(tree->model()->index(0, 0).data().toString());
    const auto filtered = tab.captureReading();
    QCOMPARE(filtered.sidebar["baseline"], reading.sidebar["expanded"]);
    search->clear();
    QCOMPARE(tab.captureReading().sidebar["expanded"],
             reading.sidebar["expanded"]);
    tree->collapse(tree->model()->index(0, 0));
    QVERIFY(tab.captureReading().sidebar["expanded"].toArray().isEmpty());
    tab.restoreReading(reading);
    QCOMPARE(tab.captureReading().sidebar["expanded"],
             reading.sidebar["expanded"]);
}
