#include "adapter_fixture.h"
#include "adapter_test.h"
#include "platform/macos/document/page_labels.h"
#include "platform/macos/document/read_only_pdf_document.h"
#include <QCheckBox>

using namespace adapter_test;

void AdapterTest::pageLabelMetadata() {
    const QList<QByteArray> trees = {
        QByteArray(""), // No PageLabels: physical numbers.
        "<< /Nums [0 << /S /r >> 12 << /S /D /St 20 >>] >>",
        "<< /Nums [0 << /S /R /St 38 >> "
        "15 << /S /A /St 25 /P (Appendix-) >> "
        "30 << /S /a /St 51 >> 45 << /P <FEFF03A9> >> "
        "60 << >> 65 << /S /D /P (Section-) /St 7 >>] >>"};

    for (const auto &tree : trees) {
        const auto bytes =
            fixture(false, 80, {}, "Helvetica", {}, QSizeF(600, 800), tree);
        PDFDocument *native = makeDocument(bytes);
        QVERIFY(native);
        const auto labels = readPageLabels(native.documentRef);
        QVERIFY(labels);
        QCOMPARE(labels->size(), 80);
        QString error;
        const auto revision = preparePdfDocumentBytes(bytes, 1, error);
        QVERIFY2(revision, qPrintable(error));
        QCOMPARE(revision->pageLabels(), *labels);
        for (int i = 0; i < labels->size(); ++i) {
            NSString *label = [native pageAtIndex:i].label;
            QCOMPARE(labels->at(i), QString::fromNSString(label ? label : @""));
        }
    }

    // Unknown styles and incomplete number trees retain PDFKit's behavior.
    for (const auto &tree :
         {"<< /Nums [0 << /S /Unknown >>] >>", "<< /Nums [2 << /S /D >>] >>",
          "<< /Limits [0 2] /Nums [0 << /S /r >> 2 << /S /D >>] >>",
          "<< /Kids [<< /Limits [0 2] /Nums [0 << /S /r >> "
          "2 << /S /D /St 20 >>] >>] >>"}) {
        const auto bytes =
            fixture(false, 4, {}, "Helvetica", {}, QSizeF(600, 800), tree);
        PDFDocument *native = makeDocument(bytes);
        QVERIFY(!readPageLabels(native.documentRef));
        QString error;
        const auto revision = preparePdfDocumentBytes(bytes, 1, error);
        QVERIFY2(revision, qPrintable(error));
        for (int i = 0; i < revision->pageCount(); ++i) {
            NSString *label = [native pageAtIndex:i].label;
            QCOMPARE(revision->pageLabels().at(i),
                     QString::fromNSString(label ? label : @""));
        }
    }
}

void AdapterTest::nativeDocumentBackingLifetime() {
    ReadOnlyPDFDocument *document;
    @autoreleasepool {
        auto bytes = fixture();
        document = makeDocument(bytes);
        // Detach the caller's QByteArray and then destroy it before PDFKit
        // lazily loads pages, streams and annotations from the shared data.
        bytes.fill('x');
    }

    QCOMPARE(document.pageCount, 4ul);
    QVERIFY([[document pageAtIndex:3].string
        containsString:@"Adapter fixture text"]);
    QVERIFY([document pageAtIndex:0].annotations.count > 0);
}

void AdapterTest::outlineMetadata() {
    for (const auto &rotations :
         {QList<int>{0, 90, 180, 270}, QList<int>{270, 180, 90, 0}}) {
        auto bytes = fixture(true, 4, {}, "Helvetica", rotations);

        // The replacement has the same length, preserving the xref table.
        // Target the cropped page as well as all four page rotations.
        bytes.replace("/Dest [6 0 R /XYZ 70 650 1.5]",
                      "/Dest [5 0 R /XYZ 70 650 1.5]");

        QString error;
        const auto revision = preparePdfDocumentBytes(bytes, 1, error);
        QVERIFY2(revision, qPrintable(error));
        compareRevisionMetadata(revision, makeDocument(bytes));
    }
}

void AdapterTest::pdfkitReadiness() {
    // Validate a PDFKit readiness signal against captured native handoff
    // frames (docs/architecture/macos/scrolling.md). Each scenario writes a
    // clip origin and checks which candidate signal was true before the
    // presented frames were complete. Keep overlays settled before this probe.
    QString error;
    auto revision = preparePdfDocumentBytes(readinessFixture(200), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 900, 760);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    activateNativeWindow(&window);
    PDFView *pdf = native(view.get());
    QVERIFY(pdf);
    auto *probe = [PdfReadinessProbe probeWithView:pdf];
    QVERIFY(probe);
    QVERIFY([PdfReadinessProbe probeWithView:pdf] == probe);
    QVERIFY(probe.reportsTileDraws);
    QCOMPARE([probe visiblePageIndexes].count, 1ul);
    auto flicker = startFlicker(pdf.superview, pdf);

    view->restoreState(
        {{0, {0, 0}}, {ZoomMode::Manual, 1.0}, AppearanceMode::Normal});
    // Settle through the handoff instead of waiting a fixed budget.
    QTRY_VERIFY(std::abs(pdf.scaleFactor - 1.0) < .001);
    QVERIFY(waitForPreviewHidden(pdf));

    // A page that was never laid out at this zoom and document viewport.
    const auto cold = runHandoff(pdf, probe, 150, 0, "cold jump", error);
    QVERIFY2(error.isEmpty(), qPrintable(error));
    QVERIFY2(cold.framesAfterAction >= 5, qPrintable(describeHandoff(cold)));
    qInfo().noquote() << describeHandoff(cold);

    // Return to pages PDFKit already drew earlier in the session. The overlay
    // only reveals native pages once PDFKit has drawn them, so the reveal is
    // the signal that the page is cached.
    QVERIFY(view->navigate({{150, {0, 0}}, std::nullopt}));
    QVERIFY(waitForPreviewHidden(pdf));
    QVERIFY(view->navigate({{40, {0, 0}}, std::nullopt}));
    QVERIFY(waitForPreviewHidden(pdf));
    const auto cached = runHandoff(pdf, probe, 150, 0, "cached return", error);
    QVERIFY2(error.isEmpty(), qPrintable(error));
    QVERIFY2(cached.framesAfterAction >= 5,
             qPrintable(describeHandoff(cached)));
    qInfo().noquote() << describeHandoff(cached);

    // A viewport that spans a page boundary.
    view->setScaleFactor(.55);
    QTRY_VERIFY(std::abs(pdf.scaleFactor - .55) < .001);
    QVERIFY(waitForPreviewHidden(pdf));
    const auto spanning =
        runHandoff(pdf, probe, 100, .25, "two-page viewport", error);
    QVERIFY2(error.isEmpty(), qPrintable(error));
    QVERIFY2(spanning.framesAfterAction >= 5,
             qPrintable(describeHandoff(spanning)));
    qInfo().noquote() << describeHandoff(spanning);
    QCOMPARE(spanning.pages.size(), qsizetype(2));

    for (const HandoffRun &run : {cold, cached, spanning}) {
        // The 250 ms readiness wait from section 9 must cover the gap
        // between writing the clip origin and PDFKit drawing the target.
        QVERIFY2(run.convergence > 0 && run.convergence <= .25,
                 qPrintable(describeHandoff(run)));
        // Every visible page has retained contents or completed a draw in
        // this attempt (docs/architecture/macos/scrolling.md). The signal must
        // fire inside the same budget, and no presented frame may stay
        // incomplete once it fires.
        QVERIFY2(run.fires.value("drawablePages") >= 0 &&
                     run.fires.value("drawablePages") <= .25,
                 qPrintable(describeHandoff(run)));
        QVERIFY2(run.falsePositives.value("drawablePages") == 0,
                 qPrintable(describeHandoff(run)));
    }

    // A completed draw is valid evidence even if PDFKit does not expose its
    // backing store as layer.contents. Require evidence for every visible
    // page, and discard it when a new viewport attempt begins.
    CALayer *root = pdf.documentView.layer;
    NSArray<CALayer *> *layers = root.sublayers;
    auto restoreLayers = qScopeGuard([&] { root.sublayers = layers; });
    root.sublayers = @[];
    const auto visible = [probe visiblePageIndexes];
    QCOMPARE(visible.count, 2ul);
    [probe resetAtCurrentViewport];
    const auto report = ((id<PdfTileDrawReporting>)pdf).pageTileDrawn;
    QVERIFY(report);
    report([pdf.document pageAtIndex:0]); // An offscreen page is insufficient.
    QVERIFY(![probe isReadyForSignal:PdfReadinessSignalDrawablePages]);
    report([pdf.document pageAtIndex:visible[0].unsignedIntegerValue]);
    QVERIFY(![probe isReadyForSignal:PdfReadinessSignalDrawablePages]);
    report([pdf.document pageAtIndex:visible[1].unsignedIntegerValue]);
    QVERIFY(![probe isReadyForSignal:PdfReadinessSignalPageContents]);
    QVERIFY([probe isReadyForSignal:PdfReadinessSignalDrawablePages]);
    [probe resetAtCurrentViewport];
    QVERIFY(![probe isReadyForSignal:PdfReadinessSignalDrawablePages]);
}

void AdapterTest::renderingPixels() {
    QTemporaryDir temp;
    const auto path = temp.filePath("pixels.pdf");
    const QByteArray bytes =
        fixture(true, 4,
                "BT /F1 9 Tf 50 675 Td (Small serif text: thin strokes and "
                "antialiasing) Tj ET\n"
                "BT /F1 12 Tf 50 655 Td (Regular serif text: readable "
                "edges) Tj ET\n"
                "0.25 g 50 570 45 30 re f 0.5 g 100 570 45 30 re f "
                "0.75 g 150 570 45 30 re f 0 g\n"
                "1 0 0 rg 220 570 30 30 re f 0 1 0 rg 260 570 30 30 re f "
                "0 0 1 rg 300 570 30 30 re f 0 0 0 rg\n"
                "q 30 0 0 30 350 570 cm BI /W 2 /H 2 /CS /RGB /BPC 8 "
                "/F /AHx ID FF000000FF000000FFFFFFFF> EI Q\n",
                "Times-Roman", {0, 180, 90, 270});
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    QCOMPARE(file.write(bytes), bytes.size());
    file.close();
    auto *tab = application_->openFile(path);
    auto *window = application_->windowFor(tab);
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(window);
    auto *pdf = native(tab->view());
    PDFDocument *document = pdf.document;
    bool withinTolerance = true;
    auto settle = [] {
        // Deliver native idle notifications as in the running application.
        // The capture reads the presented frame, which lags the layer tree by
        // a frame or two after a handoff.
        QEventLoop loop;
        QTimer::singleShot(350, &loop, &QEventLoop::quit);
        loop.exec();
    };

    for (double zoom : {1.0, 1.35, 1.8}) {
        for (int index : {0, 2, 1, 3}) {
            tab->setAppearance(AppearanceMode::Normal);
            pdf = native(tab->view());
            const QPointF anchor = index == 2   ? QPointF(.5, 0)
                                   : index == 1 ? QPointF(.25, .35)
                                   : index == 3 ? QPointF(0, .15)
                                                : QPointF();
            QVERIFY(tab->navigate(
                {{index, anchor}, ZoomState{ZoomMode::Manual, zoom}}));
            settle();
            PDFPage *page = [document pageAtIndex:index];
            // Native tiles normally cover the temporary image. Exercise
            // each path explicitly so a settled screenshot cannot hide a
            // blank, low-resolution or uninverted temporary image.
            int temporaryImages = 0;
            bool correctDensity = true;
            auto capturePath = [&](bool temporary) {
                if (temporary) {
                    CGEventRef wheel = CGEventCreateScrollWheelEvent(
                        nullptr, kCGScrollEventUnitPixel, 1, 0);
                    [scrollSurface(pdf)
                        scrollWheel:[NSEvent eventWithCGEvent:wheel]];
                    CFRelease(wheel);
                } else if (!previewSurface(pdf).hidden) {
                    [pdf accessibilityHitTest:NSZeroPoint];
                }
                settle();
                PreviewHost *host = previewSurface(pdf);
                temporaryImages = host.displayedPageCount;
                correctDensity = true;
                for (CALayer *layer in host.layer.sublayers) {
                    id contents = layer.contents;
                    if (!contents) {
                        correctDensity = false;
                        continue;
                    }
                    CFTypeRef pixels = (__bridge CFTypeRef)contents;
                    const size_t width =
                        CFGetTypeID(pixels) == IOSurfaceGetTypeID()
                            ? IOSurfaceGetWidth((IOSurfaceRef)pixels)
                            : CGImageGetWidth((CGImageRef)pixels);
                    const size_t height =
                        CFGetTypeID(pixels) == IOSurfaceGetTypeID()
                            ? IOSurfaceGetHeight((IOSurfaceRef)pixels)
                            : CGImageGetHeight((CGImageRef)pixels);
                    correctDensity &= width <= 4096 && height <= 4096 &&
                                      width * height <= 8 * 1024 * 1024;
                }
                return snapshot(pdf);
            };
            const auto normal = capturePath(false);
            QVERIFY2(temporaryImages > 0,
                     "Capture must exercise the page's temporary image");
            const auto temporaryNormal = capturePath(true);
            QVERIFY2(temporaryImages > 0 && correctDensity,
                     "Temporary image must use the current zoom's display "
                     "density");
            QVERIFY(!temporaryNormal.isNull());
            QVERIFY(!normal.isNull());
            const auto beforeState = tab->captureState();
            // Include 9/12/24-point serif glyphs, grayscale patches, RGB
            // vector fills, and an inline color image. Stay within the
            // page.
            NSRect content = [pdf convertRect:NSMakeRect(45, 560, 400, 165)
                                     fromPage:page];
            if (!pdf.isFlipped)
                content.origin.y = pdf.bounds.size.height - NSMaxY(content);
            const double scale = normal.width() / pdf.bounds.size.width;
            QRect region(qCeil(content.origin.x * scale),
                         qCeil(content.origin.y * scale),
                         qFloor(content.size.width * scale),
                         qFloor(content.size.height * scale));
            NSClipView *clip =
                [pdf.documentView enclosingScrollView].contentView;
            NSRect viewport = [pdf convertRect:clip.bounds fromView:clip];
            if (!pdf.isFlipped)
                viewport.origin.y = pdf.bounds.size.height - NSMaxY(viewport);
            region =
                region
                    .intersected(QRect(qCeil(viewport.origin.x * scale),
                                       qCeil(viewport.origin.y * scale),
                                       qFloor(viewport.size.width * scale),
                                       qFloor(viewport.size.height * scale)))
                    .intersected(normal.rect());
            QVERIFY(region.width() > 100 && region.height() > 100);
            NSRect glyph = [pdf
                convertRect:NSInsetRect(
                                [[page
                                    selectionForRange:NSMakeRange(
                                                          0,
                                                          page.string.length)]
                                    boundsForPage:page],
                                -3, -3)
                   fromPage:page];
            if (!pdf.isFlipped)
                glyph.origin.y = pdf.bounds.size.height - NSMaxY(glyph);
            const QRect glyphs = QRect(qCeil(glyph.origin.x * scale),
                                       qCeil(glyph.origin.y * scale),
                                       qFloor(glyph.size.width * scale),
                                       qFloor(glyph.size.height * scale))
                                     .intersected(region);
            QVERIFY(!glyphs.isEmpty());
            tab->setAppearance(AppearanceMode::Inverted);
            pdf = native(tab->view());
            settle();
            QVERIFY(pdf.document == document);
            QVERIFY([pdf.document pageAtIndex:index] == page);
            const auto inverted = capturePath(false);
            const auto temporaryInverted = capturePath(true);
            QVERIFY2(correctDensity, "Inverted temporary image must use "
                                     "the current display density");
            QVERIFY2(temporaryImages > 0,
                     "Inverted capture must exercise the temporary image");
            QVERIFY(!temporaryInverted.isNull());
            NSRect invertedContent =
                [pdf convertRect:NSMakeRect(45, 560, 400, 165) fromPage:page];
            if (!pdf.isFlipped)
                invertedContent.origin.y =
                    pdf.bounds.size.height - NSMaxY(invertedContent);
            // Reattaching the document can round the restored clip origin
            // by one physical pixel. Start from the same PDF coordinates;
            // capture/compositor rounding is checked below without
            // resampling.
            const QPoint offset(
                qRound((invertedContent.origin.x - content.origin.x) * scale),
                qRound((invertedContent.origin.y - content.origin.y) * scale));
            QVERIFY(std::abs(offset.x()) <= 1 && std::abs(offset.y()) <= 1);
            const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
            if (!output.isEmpty()) {
                QDir().mkpath(output);
                const auto prefix = QString("%1/inversion-%2-%3")
                                        .arg(output)
                                        .arg(index)
                                        .arg(zoom);
                normal.save(prefix + "-normal.png");
                inverted.save(prefix + "-inverted.png");
                temporaryNormal.save(prefix + "-temporary-normal.png");
                temporaryInverted.save(prefix + "-temporary-inverted.png");
            }
            const auto afterState = tab->captureState();
            QCOMPARE(afterState.anchor.page, beforeState.anchor.page);
            QVERIFY(
                QLineF(afterState.anchor.position, beforeState.anchor.position)
                    .length() < .002);
            QCOMPARE(inverted.size(), normal.size());
            auto compare = [&](const char *label, const QImage &reference,
                               const QImage &candidate, bool complement,
                               QPoint displacement = {}) {
                if (candidate.size() != reference.size()) return false;
                auto colorError = [&](QPoint delta) {
                    if (!candidate.rect().contains(region.translated(delta)))
                        return std::numeric_limits<double>::infinity();
                    double error = 0;
                    for (int y = region.top(); y <= region.bottom(); ++y)
                        for (int x = region.left(); x <= region.right(); ++x) {
                            const auto n = reference.pixelColor(x, y);
                            const auto v = candidate.pixelColor(x + delta.x(),
                                                                y + delta.y());
                            error +=
                                std::abs(n.red() - (complement ? 255 - v.red()
                                                               : v.red())) +
                                std::abs(n.green() - (complement
                                                          ? 255 - v.green()
                                                          : v.green())) +
                                std::abs(n.blue() - (complement ? 255 - v.blue()
                                                                : v.blue()));
                        }
                    return error;
                };
                // Native capture can differ by one physical pixel after
                // a mode change even when PDFKit reports the same geometry.
                // Register integer pixels only, with the reading-position
                // assertion above independently bounding actual movement.
                {
                    double best = colorError(displacement);
                    for (int dy = -1; dy <= 1; ++dy)
                        for (int dx = -1; dx <= 1; ++dx) {
                            const QPoint delta(dx, dy);
                            const double error = colorError(delta);
                            if (error < best) {
                                best = error;
                                displacement = delta;
                            }
                        }
                }
                if (!candidate.rect().contains(region.translated(displacement)))
                    return false;
                double expectedInk = 0, actualInk = 0, error = 0;
                double expectedEdge = 0, actualEdge = 0;
                auto gray = [&](int x, int y) {
                    const int value = qGray(candidate.pixel(
                        x + displacement.x(), y + displacement.y()));
                    return complement ? 255 - value : value;
                };
                for (int y = region.top(); y <= region.bottom(); ++y)
                    for (int x = region.left(); x <= region.right(); ++x) {
                        const QColor n = reference.pixelColor(x, y);
                        const QColor v = candidate.pixelColor(
                            x + displacement.x(), y + displacement.y());
                        error +=
                            std::abs(n.red() -
                                     (complement ? 255 - v.red() : v.red())) +
                            std::abs(n.green() - (complement ? 255 - v.green()
                                                             : v.green())) +
                            std::abs(n.blue() -
                                     (complement ? 255 - v.blue() : v.blue()));
                        if (!glyphs.contains(x, y)) continue;
                        const int value = qGray(n.rgb());
                        const int other = gray(x, y);
                        expectedInk += 255 - value;
                        actualInk += 255 - other;
                        if (x < glyphs.right()) {
                            expectedEdge += std::abs(
                                value - qGray(reference.pixel(x + 1, y)));
                            actualEdge += std::abs(other - gray(x + 1, y));
                        }
                        if (y < glyphs.bottom()) {
                            expectedEdge += std::abs(
                                value - qGray(reference.pixel(x, y + 1)));
                            actualEdge += std::abs(other - gray(x, y + 1));
                        }
                    }
                const double meanError =
                    error / (3 * region.width() * region.height());
                qInfo() << label << "page/zoom/error/ink/edge" << index << zoom
                        << meanError << actualInk / expectedInk
                        << actualEdge / expectedEdge << "pixel offset"
                        << displacement;
                // Both rendering paths must preserve weight and sharpness,
                // including the transition from temporary image to tiles.
                return expectedInk > 0 && expectedEdge > 0 && meanError < 2 &&
                       actualInk / expectedInk > .98 &&
                       actualInk / expectedInk < 1.02 &&
                       actualEdge / expectedEdge > .98 &&
                       actualEdge / expectedEdge < 1.02;
            };
            withinTolerance &=
                compare("Native inversion", normal, inverted, true, offset);
            withinTolerance &= compare("Temporary inversion", temporaryNormal,
                                       temporaryInverted, true, offset);
            withinTolerance &=
                compare("Temporary sharpness", normal, temporaryNormal, false);
            // Selection and copy survive invalidating the native tile
            // cache.
            pdf.currentSelection = [page selectionForRange:NSMakeRange(0, 20)];
            const QString selected =
                QString::fromNSString(pdf.currentSelection.string);
            QVERIFY(!selected.isEmpty());
            tab->setAppearance(AppearanceMode::Normal);
            pdf = native(tab->view());
            QTest::qWait(50);
            QCOMPARE(QString::fromNSString(pdf.currentSelection.string),
                     selected);
            tab->view()->copySelection();
            QCOMPARE(QString::fromNSString([NSPasteboard.generalPasteboard
                         stringForType:NSPasteboardTypeString]),
                     selected);
            pdf.currentSelection = nil;
        }
    }

    QVERIFY(file.open(QIODevice::ReadOnly));
    QCOMPARE(file.readAll(), bytes);
    QVERIFY2(withinTolerance,
             "Inversion must preserve native color and antialiasing");
}

void AdapterTest::invertedPageTransitions() {
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());

    if (tab->view()->pageCount() < 13100)
        QSKIP("Page transitions need the contents and SIMD instruction "
              "descriptions");
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1095, 923);
    activateNativeWindow(window);
    tab->setAppearance(AppearanceMode::Inverted);
    auto *pdf = native(tab->view());
    const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
    int longestBand = 0;
    const int pages[] = {15, 20, 13009, 13020};

    for (int run = 0; run < 4; ++run) {
        const int page = pages[run];
        QVERIFY(tab->navigate(
            {{page, {0, .35}}, ZoomState{ZoomMode::Manual, 1.35}}));
        NSScrollView *scroll = scrollSurface(pdf);
        QString error;
        auto captured = captureScroll(
            pdf, 100, 1,
            ^(int step) {
              const int delta = (45 + (step % 50) * 3) * (run == 3 ? 1 : -1);
              CGEventRef wheel = CGEventCreateScrollWheelEvent(
                  nullptr, kCGScrollEventUnitPixel, 1, delta);
              [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
              CFRelease(wheel);
            },
            error, 1.0 / 120, 120);
        QVERIFY2(captured, qPrintable(error));
        QVERIFY(std::abs(tab->view()->captureState().anchor.page - page) >= 5);
        std::lock_guard lock(captured->mutex);
        QVERIFY(captured->frames.size() >= 35);
        int runBand = 0;
        for (size_t i = 0; i < captured->frames.size(); ++i) {
            const auto &frame = captured->frames[i];
            // A smaller page image can cover the left half of a page.
            const int band = std::max(whitePaperBand(frame),
                                      whitePaperBand(frame, .04, .25));
            runBand = std::max(runBand, band);
            if (band >= visibleWhitePaper && !output.isEmpty()) {
                QDir().mkpath(output);
                frame.save(QString("%1/inverted-%2-%3.png")
                               .arg(output)
                               .arg(run)
                               .arg(i));
            }
        }
        qInfo() << "Inverted transition start page/frames/white band"
                << page + 1 << captured->frames.size() << runBand;
        longestBand = std::max(longestBand, runBand);
    }

    QVERIFY2(longestBand < visibleWhitePaper,
             "Inverted page transitions expose white paper or a white image");
}

void AdapterTest::outlineExpansionMenu() {
    QString error;
    auto source = preparePdfDocumentBytes(fixture(), 1, error);
    QVERIFY2(source, qPrintable(error));
    QVector<OutlineNode> outline{
        {1,
         "Root",
         {},
         {{2, "Child", {}, {{3, "Grandchild", {}, {{4, "Leaf", {}, {}}}}}}}},
        {5, "Other", {}, {{6, "Other leaf", {}, {}}}}};
    auto document = std::make_shared<DocumentRecord>();
    document->revision = std::make_shared<PdfDocument>(
        1, source->bytes(), source->pageLabels(), std::move(outline));
    document->outline = std::make_shared<OutlineModel>(document->revision);
    DocumentRegistry registry;
    TabController tab(document, registry);
    resizeTestWindow(&tab, 900, 700);
    showTestWindow(&tab);

    if (!tab.sidebarVisible()) tab.toggleSidebar();
    auto *tree = tab.findChild<QTreeView *>();
    QVERIFY(tree);
    QTRY_VERIFY(tab.view()->isReady());
    const auto root = tree->model()->index(0, 0);
    const auto child = tree->model()->index(0, 0, root);
    const auto grandchild = tree->model()->index(0, 0, child);
    const auto other = tree->model()->index(1, 0);
    tree->collapseAll();
    const auto point = tree->visualRect(root).center();

    for (bool expanded : {false, true}) {
        tree->setExpanded(root, expanded);
        QTest::mouseClick(tree->viewport(), Qt::RightButton, {}, point);
        QTest::mouseDClick(tree->viewport(), Qt::RightButton, {}, point);
        QCOMPARE(tree->isExpanded(root), expanded);
    }

    QTest::mouseClick(tree->viewport(), Qt::LeftButton, {}, point);
    QTest::mouseDClick(tree->viewport(), Qt::LeftButton, {}, point);
    QVERIFY(!tree->isExpanded(root));
    auto openMenu = [&](const QModelIndex &index) {
        const auto at = tree->visualRect(index).center();
        QContextMenuEvent event(QContextMenuEvent::Mouse, at,
                                tree->viewport()->mapToGlobal(at));
        QApplication::sendEvent(tree->viewport(), &event);
        return tree->findChild<QMenu *>();
    };
    auto trigger = [](QMenu *menu, int action) {
        menu->actions()[action]->trigger();
        menu->close();
        QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
    };
    auto *menu = openMenu(root);
    QVERIFY(menu);
    QCOMPARE(menu->actions()[0]->text(), QString("Expand section"));
    trigger(menu, 0);
    QVERIFY(tree->isExpanded(root));
    QVERIFY(!tree->isExpanded(child));
    menu = openMenu(root);
    QCOMPARE(menu->actions()[0]->text(), QString("Collapse section"));
    QCOMPARE(menu->actions()[1]->text(), QString("Expand subsections"));
    QCOMPARE(menu->actions()[2]->text(), QString("Collapse subsections"));
    tree->setExpanded(root, false);
    QVERIFY(!tree->isExpanded(root));
    trigger(menu, 1);
    QVERIFY(tree->isExpanded(root));
    QVERIFY(tree->isExpanded(child));
    QVERIFY(tree->isExpanded(grandchild));
    QVERIFY(!tree->isExpanded(other));
    trigger(openMenu(root), 2);
    QVERIFY(tree->isExpanded(root));
    QVERIFY(!tree->isExpanded(child));
    QVERIFY(!tree->isExpanded(grandchild));
    menu = openMenu(child);
    QVERIFY(menu->actions()[0]->isEnabled());
    trigger(menu, 0);
    const auto leaf = tree->model()->index(0, 0, grandchild);
    tree->expand(grandchild);
    menu = openMenu(leaf);
    QVERIFY(menu);

    for (int action = 0; action < 3; ++action)
        QVERIFY(!menu->actions()[action]->isEnabled());
    QCOMPARE(menu->actions()[3]->text(), QString("Collapse parent"));
    QVERIFY(menu->actions()[3]->isEnabled());
    QVERIFY(menu->actions()[4]->isSeparator());
    QCOMPARE(menu->actions()[5]->text(), QString("Expand all"));
    QCOMPARE(menu->actions()[6]->text(), QString("Collapse all"));
    QVERIFY(menu->actions()[5]->isEnabled());
    QVERIFY(menu->actions()[6]->isEnabled());
    trigger(menu, 5);

    for (const auto &index : {root, child, grandchild, other})
        QVERIFY(tree->isExpanded(index));
    trigger(openMenu(leaf), 6);

    for (const auto &index : {root, child, grandchild, other})
        QVERIFY(!tree->isExpanded(index));
    auto *pdf = native(tab.view());
    QVERIFY(pdf);
    const auto at = [pdf convertPoint:NSMakePoint(100, 100) toView:nil];

    for (const auto type : {NSEventTypeLeftMouseDown, NSEventTypeRightMouseDown,
                            NSEventTypeOtherMouseDown}) {
        menu = openMenu(root);
        QVERIFY(menu);
        QTRY_VERIFY(menu->isVisible());
        QVERIFY(QApplication::activePopupWidget() == menu);
        NSEvent *press =
            [NSEvent mouseEventWithType:type
                               location:at
                          modifierFlags:0
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:pdf.window.windowNumber
                                context:nil
                            eventNumber:1
                             clickCount:1
                               pressure:1];
        QPointer<QMenu> popup(menu);
        [NSApp sendEvent:press];
        QTRY_VERIFY(!popup || !popup->isVisible());
        QVERIFY(!QApplication::activePopupWidget());
        QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
    }
}

void AdapterTest::largeOutlineExpansion() {
    QTemporaryDir temp;
    QString error;
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
    auto revision = path.isEmpty()
                        ? preparePdfDocumentBytes(fixture(), 1, error)
                        : preparePdfDocument(path, 1, error);
    QVERIFY2(revision, qPrintable(error));
    if (path.isEmpty()) {
        QVector<OutlineNode> instructions;
        quint64 id = 10;
        for (int i = 0; i < 1500; ++i) {
            QVector<OutlineNode> variants;
            for (int j = 0; j < 5; ++j)
                variants.append({id++, QString("Variant %1").arg(j), {}, {}});
            instructions.append({id++,
                                 QString("Instruction %1").arg(i),
                                 {},
                                 std::move(variants)});
        }
        QVector<OutlineNode> outline{
            {1, "Preface", {}, {}},
            {2,
             "Instructions",
             {},
             {{3,
               "A64 -- SVE Instructions (alphabetic order)",
               {},
               std::move(instructions)},
              {4, "Other section", {}, {{5, "Other leaf", {}, {}}}}}}};
        revision = std::make_shared<PdfDocument>(
            1, revision->bytes(), revision->pageLabels(), std::move(outline));
    }
    auto document = std::make_shared<DocumentRecord>();
    document->path = path;
    if (path.isEmpty()) {
        document->path = temp.filePath("Large A64 instruction outline.pdf");
        QFile file(document->path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        QCOMPARE(file.write(revision->bytes()), revision->bytes().size());
    }
    document->revision = revision;
    document->outline = std::make_shared<OutlineModel>(revision);
    document->loadAttempted = true;
    auto *window = application_->createWindow();
    resizeTestWindow(window, 1000, 700);
    auto &tab = *new TabController(document, application_->registry());
    window->insertTab(&tab);
    window->selectTab(&tab);
    activateNativeWindow(window);
    QTRY_VERIFY(window->isActiveWindow());
    if (!tab.sidebarVisible()) tab.toggleSidebar();
    QTRY_VERIFY(tab.view()->isReady());
    auto *tree = tab.findChild<QTreeView *>();
    QVERIFY(tree);
    tree->collapseAll();
    auto chapter = tree->model()->index(1, 0);
    tree->expand(chapter);
    QModelIndex section;
    for (int row = 0; row < tree->model()->rowCount(chapter); ++row) {
        const auto index = tree->model()->index(row, 0, chapter);
        if (index.data().toString().contains("SVE Instructions"))
            section = index;
    }
    QVERIFY(section.isValid());
    QVERIFY(!tree->isExpanded(section));
    tree->scrollTo(section);
    QCoreApplication::processEvents();
    QCOMPARE(tab.captureReading().sidebar["expanded"].toArray().size(), 1);
    const auto at = tree->visualRect(section).center();
    QContextMenuEvent event(QContextMenuEvent::Mouse, at,
                            tree->viewport()->mapToGlobal(at));
    QApplication::sendEvent(tree->viewport(), &event);
    auto *menu = tree->findChild<QMenu *>();
    QVERIFY(menu);
    QElapsedTimer elapsed;
    elapsed.start();
    menu->actions()[1]->trigger();
    menu->close();
    QCoreApplication::processEvents();
    const auto milliseconds = elapsed.elapsed();
    qInfo() << "Expand SVE subsections milliseconds:" << milliseconds;
    QVERIFY2(milliseconds < 1000,
             "Expanding a large TOC section blocked the UI for a second");
    int expandedSections = 0;
    std::function<void(QModelIndex)> verify = [&](QModelIndex parent) {
        QVERIFY(tree->isExpanded(parent));
        ++expandedSections;
        for (int row = 0; row < tree->model()->rowCount(parent); ++row) {
            const auto child = tree->model()->index(row, 0, parent);
            if (tree->model()->hasChildren(child))
                verify(child);
            else if (tree->isExpanded(child))
                // Qt's bulk operation also records expansion for leaf rows.
                ++expandedSections;
        }
    };
    verify(section);
    for (int row = 0; row < tree->model()->rowCount(chapter); ++row) {
        const auto sibling = tree->model()->index(row, 0, chapter);
        if (sibling != section) QVERIFY(!tree->isExpanded(sibling));
    }
    QCOMPARE(tab.captureReading().sidebar["expanded"].toArray().size(),
             expandedSections + 1);
    const auto reading = tab.captureReading();
    tree->collapseAll();
    elapsed.restart();
    tab.restoreReading(reading);
    QCoreApplication::processEvents();
    const auto restoredMilliseconds = elapsed.elapsed();
    qInfo() << "Restore expanded TOC milliseconds:" << restoredMilliseconds;
    QVERIFY2(restoredMilliseconds < 1000,
             "Restoring a large expanded TOC blocked document opening");
    verify(section);
    QCOMPARE(tab.captureReading().sidebar["expanded"],
             reading.sidebar["expanded"]);

    auto *search = tab.findChild<QLineEdit *>();
    QVERIFY(search);
    const int sectionRow = section.row();
    search->setText(section.data().toString());
    elapsed.restart();
    search->clear();
    QCoreApplication::processEvents();
    const auto clearedMilliseconds = elapsed.elapsed();
    qInfo() << "Restore TOC after filtering milliseconds:"
            << clearedMilliseconds;
    QVERIFY2(clearedMilliseconds < 1000,
             "Clearing a filter blocked while restoring expanded sections");
    // Filtering rebuilds proxy mappings, invalidating the earlier indexes.
    chapter = tree->model()->index(1, 0);
    section = tree->model()->index(sectionRow, 0, chapter);
    verify(section);

    tree->collapseAll();
    tree->expand(chapter);
    tree->scrollTo(section);
    QCoreApplication::processEvents();
    const auto again = tree->visualRect(section).center();
    QContextMenuEvent repeat(QContextMenuEvent::Mouse, again,
                             tree->viewport()->mapToGlobal(again));
    QApplication::sendEvent(tree->viewport(), &repeat);
    menu = tree->findChild<QMenu *>();
    QVERIFY(menu);
    elapsed.restart();
    menu->actions()[1]->trigger();
    menu->close();
    QCoreApplication::processEvents();
    qInfo() << "Repeat SVE expansion milliseconds:" << elapsed.elapsed();

    QModelIndex sibling;
    for (int row = 0; row < tree->model()->rowCount(chapter); ++row) {
        const auto candidate = tree->model()->index(row, 0, chapter);
        if (candidate != section && tree->model()->hasChildren(candidate)) {
            sibling = candidate;
            break;
        }
    }
    QVERIFY(sibling.isValid());
    tree->expand(sibling);
    std::function<void(QModelIndex)> verifyCollapsed = [&](QModelIndex parent) {
        for (int row = 0; row < tree->model()->rowCount(parent); ++row) {
            const auto child = tree->model()->index(row, 0, parent);
            QVERIFY(!tree->isExpanded(child));
            verifyCollapsed(child);
        }
    };
    for (const bool open : {true, false}) {
        tree->expandRecursively(section);
        tree->setExpanded(section, open);
        tree->scrollTo(section);
        QCoreApplication::processEvents();
        // Populate the persistence cache before changing expansion states.
        tab.captureReading();
        const auto point = tree->visualRect(section).center();
        QContextMenuEvent collapse(QContextMenuEvent::Mouse, point,
                                   tree->viewport()->mapToGlobal(point));
        QApplication::sendEvent(tree->viewport(), &collapse);
        menu = tree->findChild<QMenu *>();
        QVERIFY(menu);
        elapsed.restart();
        menu->actions()[2]->trigger();
        menu->close();
        QCoreApplication::processEvents();
        const auto collapsedMilliseconds = elapsed.elapsed();
        qInfo() << "Collapse SVE subsections milliseconds:"
                << collapsedMilliseconds << "section open:" << open;
        QVERIFY2(collapsedMilliseconds < 1000,
                 "Collapsing a large TOC section blocked the UI for a second");
        QCOMPARE(tree->isExpanded(section), open);
        QVERIFY(tree->isExpanded(sibling));
        verifyCollapsed(section);
        QCOMPARE(tab.captureReading().sidebar["expanded"].toArray().size(),
                 open ? 3 : 2); // Chapter, sibling, and optionally the section.
    }

    QSignalSpy changes(&tab, &TabController::changed);
    for (int cycle = 0; cycle < 10; ++cycle) {
        for (const int action : {1, 2}) {
            tree->scrollTo(section);
            QCoreApplication::processEvents();
            QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
            changes.clear();
            elapsed.restart();
            const auto point = tree->visualRect(section).center();
            QContextMenuEvent context(QContextMenuEvent::Mouse, point,
                                      tree->viewport()->mapToGlobal(point));
            QApplication::sendEvent(tree->viewport(), &context);
            menu = tree->findChild<QMenu *>();
            QVERIFY(menu);
            menu->actions()[action]->trigger();
            menu->close();
            QCoreApplication::processEvents();
            QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
            tree->viewport()->repaint();
            const auto actionMilliseconds = elapsed.elapsed();
            qInfo() << "Repeated TOC cycle/action/ms/notifications:" << cycle
                    << action << actionMilliseconds << changes.size();
            QVERIFY2(changes.size() <= 8,
                     "Bulk TOC changes refreshed window controls per row");
            QVERIFY2(actionMilliseconds < 250,
                     "Repeated TOC action blocked the application window");
            QCOMPARE(tree->isExpanded(section), true);
            if (action == 2) verifyCollapsed(section);
            QTest::qWait(25);
        }
    }
}

void AdapterTest::outlineFollowsReading() {
    // The contents panel selects the section at the reading position and
    // reveals it: a matching section nested under a collapsed branch is
    // invisible until its ancestors open, and QTreeView cannot scroll to
    // it.
    QTemporaryDir temp;
    auto path = temp.filePath("outline.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    // Six pages, so the reading position can pass the last section.
    file.write(fixture(true, 6));
    file.close();
    auto &app = *application_;
    auto *window = app.createWindow();
    auto *tab = app.openFile(path, window);
    auto *view = tab->view();
    QTRY_VERIFY(view->isReady());
    activateNativeWindow(window);
    QTRY_VERIFY(window->isActiveWindow());
    if (!tab->sidebarVisible()) tab->toggleSidebar();
    auto *tree = tab->findChild<QTreeView *>();
    QVERIFY(tree);
    // The fixture's sections start at page 1, nested under a collapsed
    // branch, and the first page belongs to none of them.
    const auto branch = tree->model()->index(0, 0);
    QVERIFY(branch.isValid());
    QCOMPARE(branch.data().toString(), QString("Last section"));
    QVERIFY(!tree->isExpanded(branch));
    QVERIFY(!tree->currentIndex().isValid());

    tab->restoreState(
        {{1, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    QTRY_COMPARE_WITH_TIMEOUT(tab->captureState().anchor.page, 1, 5000);
    QTRY_VERIFY_WITH_TIMEOUT(tree->currentIndex().isValid(), 5000);
    const auto nested = tree->currentIndex();
    QCOMPARE(nested.data().toString(), QString("Second section"));
    QVERIFY2(tree->isExpanded(tree->model()->index(0, 0)),
             "the matching branch must be revealed");
    QVERIFY2(!tree->visualRect(nested).isEmpty(),
             "the matching section must be visible in the sidebar");

    // A wheel scroll moves the selection with the page.
    auto *pdf = native(view);
    const NSPoint center =
        [pdf convertPoint:NSMakePoint(NSMidX(pdf.visibleRect),
                                      NSMidY(pdf.visibleRect))
                   toView:nil];
    auto wheel = [&](int pixels) {
        CGEventRef event = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, pixels);
        CGEventSetLocation(
            event, NSPointToCGPoint([pdf.window convertPointToScreen:center]));
        [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:event]];
        CFRelease(event);
    };
    for (int i = 0; i < 12; ++i) {
        wheel(-800);
        QTest::qWait(12);
    }
    QTRY_VERIFY_WITH_TIMEOUT(tab->captureState().anchor.page > 3, 5000);
    QTRY_COMPARE_WITH_TIMEOUT(tree->currentIndex().data().toString(),
                              QString("Last section"), 5000);
    QVERIFY(!tree->visualRect(tree->currentIndex()).isEmpty());

    for (int i = 0; i < 12; ++i) {
        wheel(800);
        QTest::qWait(12);
    }
    QTRY_COMPARE_WITH_TIMEOUT(tab->captureState().anchor.page, 0, 5000);
    QTRY_VERIFY_WITH_TIMEOUT(!tree->currentIndex().isValid(), 5000);
}

void AdapterTest::toggleOutlineFollowing() {
    QTemporaryDir temp;
    const auto path = temp.filePath("following.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture(true, 6));
    file.close();
    auto &app = *application_;
    auto *window = app.createWindow();
    auto *tab = app.openFile(path, window);
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(window);
    QTRY_VERIFY(window->isActiveWindow());
    auto *tree = tab->findChild<QTreeView *>();
    auto *follow = tab->findChild<QCheckBox *>();
    QVERIFY(tree && follow);
    QAction *action = nullptr;
    for (auto *candidate : window->findChildren<QAction *>())
        if (candidate->text() == "Follow Reading in Contents")
            action = candidate;
    QVERIFY(action);
    QVERIFY(action->isChecked());
    QVERIFY(follow->isChecked());

    tab->restoreState(
        {{1, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    QTRY_COMPARE(tree->currentIndex().data().toString(),
                 QString("Second section"));
    // The shortcut must work while the native PDF pane has focus.
    tab->focusDocument();
    QTRY_COMPARE(QGuiApplication::focusWindow(), window->windowHandle());
    QTest::qWait(30);
    sendKey(native(tab->view()), @"F", @"F", 3,
            NSEventModifierFlagCommand | NSEventModifierFlagShift);
    QTRY_VERIFY(!tab->outlineFollowsReading());
    QVERIFY(!action->isChecked());
    QVERIFY(!follow->isChecked());
    QVERIFY(tab->highlightsCurrentSection());
    tree->collapseAll();
    const int scroll = tree->verticalScrollBar()->value();
    tab->restoreState(
        {{4, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    QTRY_COMPARE(tab->captureState().anchor.page, 4);
    // Highlighting is independent of following: the selection moves with the
    // reading position without expanding the branch or scrolling the panel.
    QTRY_COMPARE(tree->currentIndex().data().toString(),
                 QString("Last section"));
    QVERIFY(!tree->isExpanded(tree->model()->index(0, 0)));
    QCOMPARE(tree->verticalScrollBar()->value(), scroll);

    const auto saved = tab->captureReading();
    QVERIFY(!saved.sidebar["followReading"].toBool(true));
    auto *duplicate = app.duplicateTab(tab);
    QTRY_VERIFY(duplicate->view()->isReady());
    QVERIFY(!duplicate->outlineFollowsReading());
    window->selectTab(tab);
    QVERIFY(!action->isChecked());
    // Restoring an older session defaults to following; saved sessions retain
    // the disabled setting and the manually collapsed branch.
    auto legacy = saved;
    legacy.sidebar.remove("followReading");
    duplicate->restoreReading(legacy);
    QVERIFY(duplicate->outlineFollowsReading());
    duplicate->restoreReading(saved);
    QVERIFY(!duplicate->outlineFollowsReading());
    auto *duplicateTree = duplicate->findChild<QTreeView *>();
    QVERIFY(!duplicateTree->isExpanded(duplicateTree->model()->index(0, 0)));

    follow->click();
    QVERIFY(action->isChecked());
    QCOMPARE(tree->currentIndex().data().toString(), QString("Last section"));
    // Re-enabling also reveals a collapsed branch when the current section
    // has not changed since following was disabled.
    tab->restoreState(
        {{1, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    QTRY_COMPARE(tree->currentIndex().data().toString(),
                 QString("Second section"));
    action->trigger();
    tree->collapseAll();
    action->trigger();
    QVERIFY(tree->isExpanded(tree->currentIndex().parent()));
}

void AdapterTest::outlineHighlightSetting() {
    // The Settings preference controls only the highlight. Follow reading
    // controls revealing and scrolling to the selected section.
    QTemporaryDir temp;
    const auto path = temp.filePath("highlight.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture(true, 6));
    file.close();
    auto &app = *application_;
    auto *window = app.createWindow();
    auto *tab = app.openFile(path, window);
    auto *view = tab->view();
    QTRY_VERIFY(view->isReady());
    activateNativeWindow(window);
    QTRY_VERIFY(window->isActiveWindow());
    if (!tab->sidebarVisible()) tab->toggleSidebar();
    auto *tree = tab->findChild<QTreeView *>();
    QVERIFY(tree);
    QVERIFY(tab->highlightsCurrentSection());
    tab->setOutlineFollowsReading(false);

    const auto branch = tree->model()->index(0, 0);
    QVERIFY(branch.isValid());
    QVERIFY(!tree->isExpanded(branch));
    const int scroll = tree->verticalScrollBar()->value();
    tab->restoreState(
        {{1, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    QTRY_COMPARE_WITH_TIMEOUT(tab->captureState().anchor.page, 1, 5000);
    // The section is hidden inside a collapsed branch, so its deepest visible
    // ancestor is highlighted without revealing the branch.
    QTRY_COMPARE_WITH_TIMEOUT(tree->currentIndex().data().toString(),
                              QString("Last section"), 5000);
    QVERIFY2(!tree->isExpanded(branch),
             "highlighting must not reveal a collapsed branch");
    QCOMPARE(tree->verticalScrollBar()->value(), scroll);

    // Expanding the branch makes the section visible, so it takes over the
    // highlight.
    tree->expand(branch);
    QTRY_COMPARE_WITH_TIMEOUT(tree->currentIndex().data().toString(),
                              QString("Second section"), 5000);
    const int expandedScroll = tree->verticalScrollBar()->value();

    // Turning the Settings preference off leaves the selection alone while
    // the reading position moves. Re-enabling restores it immediately.
    tab->setHighlightCurrentSection(false);
    QVERIFY(!tab->highlightsCurrentSection());
    tab->restoreState(
        {{4, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    QTRY_COMPARE_WITH_TIMEOUT(tab->captureState().anchor.page, 4, 5000);
    QTest::qWait(50);
    QCOMPARE(tree->currentIndex().data().toString(), QString("Second section"));
    QVERIFY(tree->isExpanded(branch));
    QCOMPARE(tree->verticalScrollBar()->value(), expandedScroll);

    // Following reveals the current section without selecting it when the
    // highlight preference is off. Take manual control of the selection
    // first, then move to a section nested under a collapsed branch.
    tree->setCurrentIndex(branch);
    tree->collapseAll();
    tab->setOutlineFollowsReading(true);
    QVERIFY(tab->outlineFollowsReading());
    tab->restoreState(
        {{1, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    QTRY_COMPARE_WITH_TIMEOUT(tab->captureState().anchor.page, 1, 5000);
    QTRY_VERIFY_WITH_TIMEOUT(tree->isExpanded(branch), 5000);
    QCOMPARE(tree->currentIndex(), branch);

    tab->setHighlightCurrentSection(true);
    QTRY_COMPARE_WITH_TIMEOUT(tree->currentIndex().data().toString(),
                              QString("Second section"), 5000);
}

void AdapterTest::readingNavigation() {
    QTemporaryDir temp;
    auto path = temp.filePath("reading.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture());
    file.close();
    const auto hash =
        QCryptographicHash::hash(fixture(), QCryptographicHash::Sha256);
    auto &app = *application_;
    auto *window = app.createWindow();
    auto *tab = app.openFile(path, window);
    auto *view = tab->view();
    QTRY_VERIFY(view->isReady());
    activateNativeWindow(window);
    QTRY_VERIFY(window->isActiveWindow());
    auto *search = tab->findChild<QLineEdit *>();
    auto *tree = tab->findChild<QTreeView *>();
    auto *entry = window->findChild<QLineEdit *>("pageEntry");
    auto action = [window](const QString &title) -> QAction * {
        for (auto *a : window->findChildren<QAction *>())
            if (a->text() == title) return a;
        return nullptr;
    };
    view->setScaleFactor(1.6);
    QTRY_COMPARE(view->scaleFactor(), 1.6);
    tab->restoreState(
        {{0, {0, .25}}, {ZoomMode::Manual, 1.6}, AppearanceMode::Normal});
    QTRY_VERIFY(std::abs(tab->captureState().anchor.position.y() - .25) < .02);
    const auto departure = tab->captureState();

    // Native ordinary links go through application history.
    clickLink(native(view), 0);
    QTRY_COMPARE(view->currentPage(), 4);
    QVERIFY(tab->canBack());
    sendKey(native(view),
            [NSString stringWithFormat:@"%C", (unichar)NSLeftArrowFunctionKey],
            [NSString stringWithFormat:@"%C", (unichar)NSLeftArrowFunctionKey],
            123, NSEventModifierFlagCommand | NSEventModifierFlagOption);
    QTRY_COMPARE(view->currentPage(), 1);
    QTRY_VERIFY(std::abs(tab->captureState().anchor.position.y() -
                         departure.anchor.position.y()) < .02);
    sendKey(native(view),
            [NSString stringWithFormat:@"%C", (unichar)NSRightArrowFunctionKey],
            [NSString stringWithFormat:@"%C", (unichar)NSRightArrowFunctionKey],
            124, NSEventModifierFlagCommand | NSEventModifierFlagOption);
    QTRY_COMPARE(view->currentPage(), 4);
    view->setAppearanceMode(AppearanceMode::Inverted);
    view->setInverted(true);
    tab->back();
    QTRY_COMPARE(view->currentPage(), 1);
    QCOMPARE(tab->captureState().appearance, AppearanceMode::Inverted);

    // The Contents filter is click-only now; Cmd+F opens full-text search.
    // Filtering selects without navigating. Keyboard Enter activates.
    tab->focusOutlineSearch();
    QTRY_VERIFY(search->hasFocus());
    QTest::keyClicks(search, "last");
    QTRY_COMPARE(tree->model()->rowCount(), 1);
    QCOMPARE(view->currentPage(), 1);
    QTest::keyClick(search, Qt::Key_Down);
    QVERIFY(tree->hasFocus());
    QTest::keyClick(tree, Qt::Key_Return);
    QTRY_COMPARE(view->currentPage(), 4);
    QVERIFY(!tab->canForward());
    QTest::keyClick(tree, Qt::Key_Escape);
    QVERIFY(search->text().isEmpty());
    const auto searchTop = search->geometry().top();
    const auto searchHeight = search->height();
    tab->focusOutlineSearch();
    QTRY_VERIFY(search->hasFocus());
    search->setText("section unwanted suffix");
    search->setCursorPosition(7);
    sendKey(native(view), @"k", @"k", 40, NSEventModifierFlagControl);
    QTRY_COMPARE(search->text(), QString("section"));
    QTest::keyClick(search, Qt::Key_Z, Qt::ControlModifier);
    QCOMPARE(search->text(), QString("section unwanted suffix"));
    search->setText("no matching entry");
    QCOMPARE(tree->model()->rowCount(), 0);
    QCoreApplication::processEvents();
    QCOMPARE(search->geometry().top(), searchTop);
    QCOMPARE(search->height(), searchHeight);
    QLabel *emptyMessage = nullptr;

    for (auto *label : tab->findChildren<QLabel *>())
        if (label->text() == "No matching contents") emptyMessage = label;
    QVERIFY(emptyMessage && emptyMessage->isVisible());
    QVERIFY(emptyMessage->geometry().top() <= 1);
    QVERIFY(!tree->isVisible());
    search->clear();
    search->setText("section");
    tab->focusOutlineSearch();
    auto down =
        [NSString stringWithFormat:@"%C", (unichar)NSDownArrowFunctionKey];
    auto postKey = [&](NSString *text, unsigned short code) {
        auto event = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                      location:NSZeroPoint
                                 modifierFlags:0
                                     timestamp:0
                                  windowNumber:native(view).window.windowNumber
                                       context:nil
                                    characters:text
                   charactersIgnoringModifiers:text
                                     isARepeat:NO
                                       keyCode:code];
        [NSApp postEvent:event atStart:NO];
        QCoreApplication::processEvents();
    };
    postKey(down, 125);
    postKey(down, 125);
    postKey(@"\r", 36);
    QTRY_COMPARE(view->currentPage(), 2);
    search->clear();

    // Page field accepts labels and explicit physical pages; invalid input
    // stays put.
    entry->setFocus();
    entry->setText("ii");
    QTest::keyClick(entry, Qt::Key_Return);
    QTRY_COMPARE(view->currentPage(), 2);
    entry->setFocus();
    entry->setText("#3");
    QTest::keyClick(entry, Qt::Key_Return);
    QTRY_COMPARE(view->currentPage(), 3);
    entry->setFocus();
    entry->setText("missing");
    QTest::keyClick(entry, Qt::Key_Return);
    QCOMPARE(view->currentPage(), 3);
    QCOMPARE(entry->text(), QString("missing"));
    view->focusDocument();

    // Fit modes survive a resize; native zoom turns the mode into Manual.
    action("Fit page")->trigger();
    QTRY_COMPARE(view->captureState().zoom.mode, ZoomMode::FitPage);
    auto scale = view->scaleFactor();
    resizeTestWindow(window, 900, 650);
    QTRY_VERIFY(std::abs(view->scaleFactor() - scale) > .01);
    QCOMPARE(view->captureState().zoom.mode, ZoomMode::FitPage);
    action("Fit width")->trigger();
    QTRY_COMPARE(view->captureState().zoom.mode, ZoomMode::FitWidth);
    scale = view->scaleFactor();
    resizeTestWindow(window, 1200, 850);
    QTRY_VERIFY(std::abs(view->scaleFactor() - scale) > .01);
    QCOMPARE(view->captureState().zoom.mode, ZoomMode::FitWidth);
    native(view).scaleFactor = 1.33;
    QTRY_COMPARE(view->captureState().zoom.mode, ZoomMode::Manual);

    // Duplicates start with independent history; transfers retain it and
    // the filter.
    search->setText("section");
    tree->collapseAll();
    auto *duplicate = app.duplicateTab(tab);
    QVERIFY(!duplicate->canBack());
    QVERIFY(tab->canBack());
    auto id = tab->id();
    auto *other = app.createWindow();
    QVERIFY(app.transferTab(tab, other));
    tab = other->activeTab();
    QCOMPARE(tab->id(), id);
    QVERIFY(tab->canBack());
    QCOMPARE(tab->findChild<QLineEdit *>()->text(), QString("section"));
    auto *transferredTree = tab->findChild<QTreeView *>();
    QVERIFY(
        !transferredTree->isExpanded(transferredTree->model()->index(0, 0)));
    auto noOutlinePath = temp.filePath("no-outline.pdf");
    QFile noOutlineFile(noOutlinePath);
    QVERIFY(noOutlineFile.open(QIODevice::WriteOnly));
    noOutlineFile.write(fixture(false));
    noOutlineFile.close();
    auto *emptyOutline = app.openFile(noOutlinePath, other);
    QTRY_VERIFY(emptyOutline->view()->isReady());
    QVERIFY(emptyOutline->document()->revision->outline().isEmpty());
    bool showsEmpty = false;

    for (auto *label : emptyOutline->findChildren<QLabel *>())
        if (label->text() == "This PDF has no table of contents" &&
            label->isVisible())
            showsEmpty = true;
    QVERIFY(showsEmpty);
    QVERIFY(file.open(QIODevice::ReadOnly));
    QCOMPARE(
        QCryptographicHash::hash(file.readAll(), QCryptographicHash::Sha256),
        hash);
}
