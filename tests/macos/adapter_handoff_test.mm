#include "adapter_fixture.h"
#include "adapter_test.h"

using namespace adapter_test;

void AdapterTest::endTextHandoff() {
    // The final partial tile must share the full tiles' pixel grid.
    // At 421% this italic footer crosses their horizontal boundary.
    QTemporaryDir temp;
    QFile file(temp.filePath("end-click.pdf"));
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture(false, 260,
                       "BT /F1 8 Tf 174 36 Td (Copyright 2006 ARM Limited. "
                       "All rights reserved.) Tj ET\n",
                       "Helvetica-Oblique", {}, QSizeF(540, 648)));
    file.close();

    const auto realDocument = qEnvironmentVariable("MYPDFVIEWER_END_DOCUMENT");
    auto *tab = application_->openFile(realDocument.isEmpty() ? file.fileName()
                                                              : realDocument);
    QVERIFY(tab);
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1095, 923);
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(window);
    auto *pdf = native(tab->view());

    auto click = [&] {
        const auto point = [pdf convertPoint:NSMakePoint(20, 20) toView:nil];
        for (NSEventType type :
             {NSEventTypeLeftMouseDown, NSEventTypeLeftMouseUp})
            [NSApp
                postEvent:[NSEvent mouseEventWithType:type
                                             location:point
                                        modifierFlags:0
                                            timestamp:NSProcessInfo.processInfo
                                                          .systemUptime
                                         windowNumber:pdf.window.windowNumber
                                              context:nil
                                          eventNumber:1
                                           clickCount:1
                                             pressure:0]
                  atStart:NO];
    };

    for (bool inverted : {false, true}) {
        tab->setAppearance(inverted ? AppearanceMode::Inverted
                                    : AppearanceMode::Normal);

        for (double zoom : {4.21, 4.37, 5.1}) {
            QVERIFY(tab->navigate(
                {{0, {.5, .5}}, ZoomState{ZoomMode::Manual, zoom}}));
            QTRY_VERIFY(std::abs(pdf.scaleFactor - zoom) < .001);
            QVERIFY(waitForPreviewHidden(pdf));
            click();
            QVERIFY(waitForPreviewHidden(pdf));

            [pdf.window makeFirstResponder:pdf];
            [NSApp postEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown
                                                    location:NSZeroPoint
                                               modifierFlags:0
                                                   timestamp:NSProcessInfo
                                                                 .processInfo
                                                                 .systemUptime
                                                windowNumber:pdf.window
                                                                 .windowNumber
                                                     context:nil
                                                  characters:@"\uf72b"
                                 charactersIgnoringModifiers:@"\uf72b"
                                                   isARepeat:NO
                                                     keyCode:119]
                     atStart:NO];
            QTRY_COMPARE(tab->view()->captureState().anchor.page, 259);
            QTRY_VERIFY(!previewSurface(pdf).hidden);
            // The overlay must draw the new page before the capture compares
            // it, so stop as soon as the raster is up.
            QVERIFY(waitFor([&] { return previewRasterReady(pdf); }));
            QTest::qWait(80);

            const auto preview = snapshot(pdf.superview);
            const auto anchor = tab->view()->captureState().anchor;
            click();
            QVERIFY(waitForPreviewHidden(pdf));
            QTest::qWait(60);

            const auto nativeImage = snapshot(pdf.superview);
            QCOMPARE(tab->view()->captureState().anchor.position,
                     anchor.position);
            NSRect footer = [pdf convertRect:NSMakeRect(150, 30, 340, 25)
                                    fromPage:[pdf.document pageAtIndex:259]];
            footer = [pdf.superview convertRect:footer fromView:pdf];
            if (!pdf.superview.isFlipped)
                footer.origin.y =
                    NSHeight(pdf.superview.bounds) - NSMaxY(footer);

            const double backing = pdf.window.backingScaleFactor;
            const QRect region = QRect(qCeil(NSMinX(footer) * backing),
                                       qCeil(NSMinY(footer) * backing),
                                       qFloor(NSWidth(footer) * backing),
                                       qFloor(NSHeight(footer) * backing))
                                     .intersected(nativeImage.rect());
            QVERIFY(!region.isEmpty());
            double error = 0;
            int ink = 0;
            for (int y = region.top(); y <= region.bottom(); ++y)
                for (int x = region.left(); x <= region.right(); ++x) {
                    const int value = qGray(nativeImage.pixel(x, y));
                    ink += inverted ? value > 128 : value < 128;
                    error += std::abs(value - qGray(preview.pixel(x, y)));
                }
            QVERIFY(ink > 100);
            error /= region.width() * region.height();
            qInfo() << "End footer mode/zoom/error" << inverted << zoom
                    << error;
            const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
            if (!output.isEmpty()) {
                QDir().mkpath(output);
                const auto prefix =
                    QString("%1/end-%2-%3").arg(output).arg(inverted).arg(zoom);
                preview.save(prefix + "-preview.png");
                nativeImage.save(prefix + "-native.png");
            }
            QVERIFY2(error < .5,
                     "Footer changes across the final tile boundary on click");
        }
    }
}

void AdapterTest::viewportEdgeHandoff_data() {
    QTest::addColumn<double>("zoom");
    QTest::addColumn<bool>("inverted");
    for (double zoom : {1.137, 1.824212271973466, 2.97})
        for (bool inverted : {false, true})
            QTest::newRow(qPrintable(QString("%1-%2").arg(zoom).arg(inverted)))
                << zoom << inverted;
}

void AdapterTest::viewportEdgeHandoff() {
    QFETCH(double, zoom);
    QFETCH(bool, inverted);
    QTemporaryDir temp;
    QFile file(temp.filePath("viewport-edge.pdf"));
    QVERIFY(file.open(QIODevice::WriteOnly));
    // Cover the viewport edge with paper content. A translated native clip
    // must not hide the first rows or expose a scroll-view border on click.
    QByteArray content = "0.4 g 0 0 600 850 re f 0 g\n";
    for (int i = 0; i < 80; ++i)
        content += "BT /F1 9 Tf 50 " + QByteArray::number(i * 10) +
                   " Td (Heading clipped by the viewport) Tj ET\n";
    const QByteArray bytes =
        fixture(false, 340, content, "Times-Roman", {}, QSizeF(595.22, 842));
    PDFDocument *document = [[PDFDocument alloc]
        initWithData:[NSData dataWithBytes:bytes.constData()
                                    length:bytes.size()]];
    QVERIFY(document);
    for (NSUInteger i = 0; i < document.pageCount; ++i)
        [[document pageAtIndex:i] setBounds:NSMakeRect(0, 25, 595, 792)
                                     forBox:kPDFDisplayBoxCropBox];
    NSData *cropped = document.dataRepresentation;
    QVERIFY(cropped);
    QCOMPARE(
        file.write(static_cast<const char *>(cropped.bytes), cropped.length),
        qint64(cropped.length));
    file.close();
    const QString realDocument = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
    auto *tab = application_->openFile(realDocument.isEmpty() ? file.fileName()
                                                              : realDocument);
    QVERIFY(tab);
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1100, 900);
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(window);
    tab->setAppearance(inverted ? AppearanceMode::Inverted
                                : AppearanceMode::Normal);
    tab->view()->setPointerTool(PointerTool::Browse);
    const int index = std::min(336, tab->view()->pageCount() - 1);
    QVERIFY(tab->navigate(
        {{index, {0, .12334825527938834}}, ZoomState{ZoomMode::Manual, zoom}}));
    auto *pdf = native(tab->view());
    QVERIFY(waitForPreviewHidden(pdf));
    CGEventRef wheel =
        CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitPixel, 1, -31);
    [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:wheel]];
    CFRelease(wheel);
    QVERIFY(waitFor([&] { return previewRasterReady(pdf); }));
    QTest::qWait(250);
    const QImage preview = snapshot(pdf.superview);
    QVERIFY(!preview.isNull());
    const NSPoint point = [pdf convertPoint:NSMakePoint(20, 20) toView:nil];
    for (NSEventType type :
         {NSEventTypeLeftMouseDown, NSEventTypeLeftMouseUp}) {
        NSEvent *event =
            [NSEvent mouseEventWithType:type
                               location:point
                          modifierFlags:0
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:pdf.window.windowNumber
                                context:nil
                            eventNumber:1
                             clickCount:1
                               pressure:0];
        if (type == NSEventTypeLeftMouseDown)
            [pdf mouseDown:event];
        else
            [pdf mouseUp:event];
    }
    QVERIFY(waitForPreviewHidden(pdf));
    QTest::qWait(100);
    const QImage nativeImage = snapshot(pdf.superview);
    QCOMPARE(nativeImage.size(), preview.size());
    double error = 0;
    const QRect top(60, 0, preview.width() - 120, 12);
    for (int y = top.top(); y <= top.bottom(); ++y)
        for (int x = top.left(); x <= top.right(); ++x) {
            const QColor a = preview.pixelColor(x, y);
            const QColor b = nativeImage.pixelColor(x, y);
            error += std::abs(a.red() - b.red()) +
                     std::abs(a.green() - b.green()) +
                     std::abs(a.blue() - b.blue());
        }
    error /= 3 * top.width() * top.height();
    qInfo() << "Viewport edge zoom/inverted/error" << zoom << inverted << error;
    const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
    if (!output.isEmpty()) {
        QDir().mkpath(output);
        const auto prefix =
            QString("%1/edge-%2-%3").arg(output).arg(zoom).arg(inverted);
        preview.save(prefix + "-preview.png");
        nativeImage.save(prefix + "-native.png");
    }
    QVERIFY2(error < 1,
             "Clicking after a scroll must preserve the viewport's top edge");
}

void AdapterTest::fractionalZoomTextHandoff_data() {
    QTest::addColumn<double>("zoom");
    QTest::addColumn<bool>("inverted");
    // Continuous zoom can display 182% while retaining a fractional factor.
    for (double zoom : {1.137, 1.82, 1.824212271973466, 2.97})
        for (bool inverted : {false, true})
            QTest::newRow(qPrintable(QString("%1-%2").arg(zoom).arg(inverted)))
                << zoom << inverted;
}

void AdapterTest::fractionalZoomTextHandoff() {
    QFETCH(double, zoom);
    QFETCH(bool, inverted);
    QTemporaryDir temp;
    QString path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
    if (path.isEmpty()) {
        path = temp.filePath("fractional-text.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        QByteArray lines;
        for (int i = 0; i < 50; ++i)
            lines += "BT /F1 9 Tf 50 " +
                     QByteArray::number(700.0 - i * 10.125, 'f', 3) +
                     " Td (Fractional baseline: thin strokes and antialiasing) "
                     "Tj ET\n";
        const QByteArray bytes = fixture(false, 340, lines, "Times-Roman", {},
                                         QSizeF(595.28, 800.125));
        PDFDocument *document = [[PDFDocument alloc]
            initWithData:[NSData dataWithBytes:bytes.constData()
                                        length:bytes.size()]];
        QVERIFY(document);
        for (NSUInteger i = 0; i < document.pageCount; ++i)
            [[document pageAtIndex:i]
                setBounds:NSMakeRect(0, 25, 595.28, 775.125)
                   forBox:kPDFDisplayBoxCropBox];
        NSData *cropped = document.dataRepresentation;
        QVERIFY(cropped);
        QCOMPARE(file.write(static_cast<const char *>(cropped.bytes),
                            cropped.length),
                 qint64(cropped.length));
    }
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1095, 923);
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(window);
    tab->setAppearance(inverted ? AppearanceMode::Inverted
                                : AppearanceMode::Normal);
    const int index = std::min(336, tab->view()->pageCount() - 2);
    QVERIFY(
        tab->navigate({{index, {0, .1}}, ZoomState{ZoomMode::Manual, zoom}}));
    auto *pdf = native(tab->view());
    QVERIFY(waitForPreviewHidden(pdf));
    QTest::qWait(100);
    CGEventRef wheel =
        CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitPixel, 1, -31);
    [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:wheel]];
    CFRelease(wheel);
    QVERIFY(waitFor([&] { return previewRasterReady(pdf); }));
    QTest::qWait(250);
    QVERIFY(!previewSurface(pdf).hidden);
    NSRect paper = [pdf.superview
        convertRect:[previewSurface(pdf) frameForPageAtIndex:index]
           fromView:previewSurface(pdf)];
    if (!pdf.superview.isFlipped)
        paper.origin.y = NSHeight(pdf.superview.bounds) - NSMaxY(paper);
    const double backing = pdf.window.backingScaleFactor;
    const QRect pageRegion(
        qCeil(NSMinX(paper) * backing), qCeil(NSMinY(paper) * backing),
        qFloor(NSWidth(paper) * backing), qFloor(NSHeight(paper) * backing));
    const QImage preview = snapshot(pdf.superview);
    [pdf accessibilityHitTest:NSZeroPoint];
    QVERIFY(waitForPreviewHidden(pdf));
    QTest::qWait(100);
    const QImage nativeImage = snapshot(pdf.superview);
    QVERIFY(!preview.isNull());
    QCOMPARE(preview.size(), nativeImage.size());
    // Neighboring PDFKit page layers snap independently; compare the page
    // used to register the handoff, excluding its paper edge and scrollers.
    const QRect region =
        pageRegion.adjusted(4, 4, -4, -4)
            .intersected(nativeImage.rect().adjusted(30, 30, -30, -30));
    double difference = 0;
    int ink = 0;
    for (int y = region.top(); y <= region.bottom(); ++y)
        for (int x = region.left(); x <= region.right(); ++x) {
            const int a = qGray(preview.pixel(x, y));
            const int b = qGray(nativeImage.pixel(x, y));
            if (inverted ? std::max(a, b) > 20 : std::min(a, b) < 235) {
                difference += std::abs(a - b);
                ++ink;
            }
        }
    QVERIFY(ink > 1000);
    const double error = difference / ink;
    qInfo() << "Fractional handoff zoom/inverted/ink error" << zoom << inverted
            << error;
    const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
    if (!output.isEmpty()) {
        QDir().mkpath(output);
        const auto prefix =
            QString("%1/fractional-%2-%3").arg(output).arg(zoom).arg(inverted);
        preview.save(prefix + "-preview.png");
        nativeImage.save(prefix + "-native.png");
    }
    QVERIFY2(error < 1,
             "Text pixels must stay consistent across the preview handoff");
}

void AdapterTest::highZoomTextHandoff() {
    // Compare fixed pane coordinates: cropping to PDFView itself would
    // hide a movement of the native surface during the handoff.
    QTemporaryDir temp;
    QFile file(temp.filePath("zoom-click.pdf"));
    QVERIFY(file.open(QIODevice::WriteOnly));

    // Fractional page dimensions and baselines exercise glyph snapping,
    // including deep pages whose converted coordinates lose precision.
    QByteArray textLines;

    for (int line = 0; line < 36; ++line)
        textLines += "BT /F1 9 Tf 50 " +
                     QByteArray::number(675.0 - line * 10.125, 'f', 3) +
                     " Td (Fractional baseline: thin strokes and "
                     "antialiasing) Tj ET\n";
    file.write(fixture(false, 28, textLines, "Times-Roman", {},
                       QSizeF(595.28, 800.125)));
    file.close();
    auto *tab = application_->openFile(file.fileName());
    QVERIFY(tab);
    auto *window = application_->windowFor(tab);
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(window);
    auto *pdf = native(tab->view());
    const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");

    if (!output.isEmpty()) QDir().mkpath(output);

    for (bool inverted : {false, true}) {
        tab->view()->setPointerTool(inverted ? PointerTool::SelectText
                                             : PointerTool::Browse);
        tab->setAppearance(inverted ? AppearanceMode::Inverted
                                    : AppearanceMode::Normal);
        const int index = inverted ? 26 : 25;
        for (QSize size :
             {QSize(750, 923), QSize(1095, 923), QSize(1095, 600)}) {
            resizeTestWindow(window, size);
            // The window must be laid out and composited at the new size, not
            // just have its handoff finished, before text pixels are compared.
            QTest::qWait(150);
            for (double zoom :
                 {2.1, 2.5, 2.97, 3.0, std::nextafter(3.0, 0.0), 4.0}) {
                QVERIFY(tab->navigate(
                    {{index, {0, 0}}, ZoomState{ZoomMode::Manual, zoom}}));
                QTest::qWait(150);
                QTRY_VERIFY(std::abs(pdf.scaleFactor - zoom) < .00001);
                QVERIFY(waitForPreviewHidden(pdf));
                // A second swipe must retain the same placement after the
                // first click has already aligned the native surface.
                for (int run = 0; run < (zoom == 2.1 ? 2 : 1); ++run) {
                    CGEventRef wheel = CGEventCreateScrollWheelEvent(
                        nullptr, kCGScrollEventUnitPixel, 1, -31);
                    [scrollSurface(pdf)
                        scrollWheel:[NSEvent eventWithCGEvent:wheel]];
                    CFRelease(wheel);
                    QTRY_VERIFY_WITH_TIMEOUT(
                        sliceLayers(previewSurface(pdf)).count > 0, 2000);
                    // Crops are placed at fractional offsets; the capture has
                    // to read a frame composed after they settled.
                    QTest::qWait(350);
                    QVERIFY(!previewSurface(pdf).hidden);
                    const QImage preview = snapshot(pdf.superview);
                    const auto anchor = tab->view()->captureState().anchor;
                    const NSPoint point = [pdf convertPoint:NSMakePoint(20, 20)
                                                     toView:nil];
                    for (NSEventType type :
                         {NSEventTypeLeftMouseDown, NSEventTypeLeftMouseUp}) {
                        [NSApp
                            postEvent:[NSEvent
                                          mouseEventWithType:type
                                                    location:point
                                               modifierFlags:0
                                                   timestamp:NSProcessInfo
                                                                 .processInfo
                                                                 .systemUptime
                                                windowNumber:pdf.window
                                                                 .windowNumber
                                                     context:nil
                                                 eventNumber:1
                                                  clickCount:1
                                                    pressure:0]
                              atStart:NO];
                    }
                    QVERIFY(waitForPreviewHidden(pdf));
                    QTest::qWait(150);
                    const QImage nativeImage = snapshot(pdf.superview);
                    QVERIFY(!preview.isNull() && !nativeImage.isNull());
                    QCOMPARE(preview.size(), nativeImage.size());
                    QCOMPARE(tab->view()->captureState().anchor.page,
                             anchor.page);
                    QCOMPARE(tab->view()->captureState().anchor.position,
                             anchor.position);
                    NSRect text =
                        [pdf convertRect:NSMakeRect(45, 380, 400, 350)
                                fromPage:[pdf.document pageAtIndex:index]];
                    text = [pdf.superview convertRect:text fromView:pdf];
                    if (!pdf.superview.isFlipped)
                        text.origin.y =
                            NSHeight(pdf.superview.bounds) - NSMaxY(text);
                    const double backing = pdf.window.backingScaleFactor;
                    const QRect region =
                        QRect(qCeil(NSMinX(text) * backing),
                              qCeil(NSMinY(text) * backing),
                              qFloor(NSWidth(text) * backing),
                              qFloor(NSHeight(text) * backing))
                            .intersected(
                                nativeImage.rect().adjusted(8, 8, -8, -8));
                    QVERIFY(!region.isEmpty());
                    QPoint displacement;
                    double best = std::numeric_limits<double>::infinity();
                    for (int dy = -3; dy <= 3; ++dy)
                        for (int dx = -3; dx <= 3; ++dx) {
                            double error = 0;
                            for (int y = region.top(); y <= region.bottom();
                                 ++y)
                                for (int x = region.left(); x <= region.right();
                                     ++x)
                                    error += std::abs(
                                        qGray(nativeImage.pixel(x, y)) -
                                        qGray(preview.pixel(x + dx, y + dy)));
                            if (error < best) {
                                best = error;
                                displacement = QPoint(dx, dy);
                            }
                        }
                    auto energy = [&](const QImage &image) {
                        double sum = 0;
                        for (int y = region.top(); y < region.bottom(); ++y)
                            for (int x = region.left(); x < region.right();
                                 ++x) {
                                const int value = qGray(image.pixel(x, y));
                                const int dx =
                                    value - qGray(image.pixel(x + 1, y));
                                const int dy =
                                    value - qGray(image.pixel(x, y + 1));
                                sum += dx * dx + dy * dy;
                            }
                        return sum;
                    };
                    const double nativeEnergy = energy(nativeImage);
                    QVERIFY(nativeEnergy > 0);
                    const double sharpness = energy(preview) / nativeEnergy;
                    const double error =
                        best / (region.width() * region.height());
                    qInfo() << "Handoff "
                               "mode/size/zoom/run/offset/sharpness/error"
                            << inverted << size << zoom << run << displacement
                            << sharpness << error;
                    if (!output.isEmpty()) {
                        const auto prefix = QString("%1/handoff-%2-%3x%4-%5-%6")
                                                .arg(output)
                                                .arg(inverted)
                                                .arg(size.width())
                                                .arg(size.height())
                                                .arg(zoom, 0, 'g', 17)
                                                .arg(run);
                        preview.save(prefix + "-preview.png");
                        nativeImage.save(prefix + "-native.png");
                    }
                    // A whole-region match can hide a single shifted line.
                    // Check each fractional baseline independently.
                    int comparedLines = 0;
                    for (int line = 0; line < 36; ++line) {
                        const double baseline = 675.0 - line * 10.125;
                        NSRect box = [pdf
                            convertRect:NSMakeRect(48, baseline - 2, 350, 9.5)
                               fromPage:[pdf.document pageAtIndex:index]];
                        box = [pdf.superview convertRect:box fromView:pdf];
                        if (!pdf.superview.isFlipped)
                            box.origin.y =
                                NSHeight(pdf.superview.bounds) - NSMaxY(box);
                        QRect band(qCeil(NSMinX(box) * backing),
                                   qCeil(NSMinY(box) * backing),
                                   qFloor(NSWidth(box) * backing),
                                   qFloor(NSHeight(box) * backing));
                        band.setLeft(std::max(band.left(), 4));
                        band.setRight(
                            std::min(band.right(), nativeImage.width() - 5));
                        if (!nativeImage.rect()
                                 .adjusted(4, 4, -4, -4)
                                 .contains(band))
                            continue;
                        ++comparedLines;
                        double bestLine =
                            std::numeric_limits<double>::infinity();
                        QPoint lineOffset;
                        for (int dy = -2; dy <= 2; ++dy)
                            for (int dx = -2; dx <= 2; ++dx) {
                                double difference = 0;
                                for (int y = band.top(); y <= band.bottom();
                                     ++y)
                                    for (int x = band.left(); x <= band.right();
                                         ++x)
                                        difference += std::abs(
                                            qGray(nativeImage.pixel(x, y)) -
                                            qGray(
                                                preview.pixel(x + dx, y + dy)));
                                if (difference < bestLine) {
                                    bestLine = difference;
                                    lineOffset = QPoint(dx, dy);
                                }
                            }
                        QVERIFY2(lineOffset == QPoint(),
                                 qPrintable(QString("Text line %1 shifted by "
                                                    "%2,%3 pixels at %4%")
                                                .arg(line)
                                                .arg(lineOffset.x())
                                                .arg(lineOffset.y())
                                                .arg(zoom * 100)));
                    }
                    QVERIFY(comparedLines > 0);
                    QCOMPARE(displacement, QPoint());
                    QVERIFY2(sharpness > .98 && sharpness < 1.05,
                             "Preview text changes sharpness when clicked");
                    QVERIFY2(error < 2, "Preview text differs from PDFKit");
                }
            }
        }
    }
}

void AdapterTest::highZoomScrollPreviews() {
    QTemporaryDir temp;
    QFile file(temp.filePath("large.pdf"));
    QVERIFY(file.open(QIODevice::WriteOnly));
    QVERIFY(file.write(fixture(false, 4000)) > 0);
    file.close();

    auto *tab = application_->openFile(file.fileName());
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(application_->windowFor(tab));
    auto *center = NSNotificationCenter.defaultCenter;
    constexpr int start = 1000;

    for (bool inverted : {true, false}) {
        tab->setAppearance(inverted ? AppearanceMode::Inverted
                                    : AppearanceMode::Normal);
        PDFView *pdf = native(tab->view());

        for (int target : {start + 1, start - 1}) {
            QSignalSpy changed(tab->view(), &PdfView::stateChanged);
            QVERIFY(tab->navigate(
                {{start, {0, .25}}, ZoomState{ZoomMode::Manual, 2.22}}));
            QTRY_VERIFY(!changed.isEmpty());
            QTRY_VERIFY(std::abs(pdf.scaleFactor - 2.22) < .001);
            QCOMPARE(tab->view()->captureState().anchor.page, start);
            NSScrollView *scroll = scrollSurface(pdf);
            NSClipView *clip = scroll.contentView;
            const NSRect rect = logicalPageRect(pdf, target);

            [center
                postNotificationName:NSScrollViewWillStartLiveScrollNotification
                              object:scroll];
            NSPoint origin = clip.bounds.origin;
            origin.y = NSMidY(rect) - NSHeight(clip.bounds) / 2;
            [clip scrollToPoint:origin];
            CALayer *preview = nil;
            auto fill = [&] {
                [center
                    postNotificationName:NSScrollViewDidLiveScrollNotification
                                  object:scroll];
                for (CALayer *layer in previewSurface(pdf).layer.sublayers) {
                    // Page rasters, not the sharp tiles above them.
                    if (layer.contents && ![layer.name hasPrefix:@"T:"]) {
                        preview = layer;
                        return true;
                    }
                }
                return false;
            };

            QTRY_VERIFY_WITH_TIMEOUT(fill(), 2000);
            if (pdf.window.backingScaleFactor >= 2)
                QVERIFY([preview.contentsGravity isEqual:kCAGravityResize]);
            QTest::qWait(60);
            QVERIFY(!previewSurface(pdf).hidden);
            QCOMPARE(tab->view()->captureState().anchor.page, target);
        }
    }
}

void AdapterTest::zoomedCropsStaySharp() {
    // A whole page at high zoom cannot fit the raster budget, so previews
    // refine the reading area with a device-resolution crop. It has to sit
    // at the reading position and be drawn 1:1, not stretched.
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
        {{0, {0, .3}}, {ZoomMode::Manual, 6.0}, AppearanceMode::Normal});
    QTRY_VERIFY(!changed.isEmpty());
    auto *pdf = native(view.get());
    QVERIFY(pdf);
    QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
    NSView *host = pdf.superview;
    NSScrollView *overlay = scrollSurface(pdf);
    QVERIFY(overlay);
    PreviewHost *surface = previewSurface(pdf);
    const double backing = pdf.window.backingScaleFactor;

    // Scroll a little so previews take over from PDFKit's own sharp tiles.
    const NSPoint at = [overlay convertPoint:NSMakePoint(100, 100) toView:nil];
    CGEventRef wheel =
        CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitPixel, 1, -40);
    CGEventSetLocation(wheel,
                       NSPointToCGPoint([pdf.window convertPointToScreen:at]));
    [overlay scrollWheel:[NSEvent eventWithCGEvent:wheel]];
    CFRelease(wheel);
    QCoreApplication::processEvents();
    QTRY_VERIFY_WITH_TIMEOUT(!surface.hidden, 2000);
    QTRY_VERIFY_WITH_TIMEOUT(sliceLayers(surface).count > 0, 3000);
    QTest::qWait(200);
    QVERIFY(!surface.hidden);

    const NSArray<CALayer *> *slices = sliceLayers(surface);
    QVERIFY(slices.count > 0);
    const CGRect viewport =
        CGRectMake(0, 0, NSWidth(host.bounds), NSHeight(host.bounds));
    bool coversViewport = false;
    for (CALayer *slice in slices) {
        // 1:1 with the frame, so bilinear placement cannot soften it.
        QVERIFY2(std::abs(double(bitmapExtent(slice.contents, true)) -
                          NSWidth(slice.frame) * backing) <= 2,
                 qPrintable(QString("crop width %1 vs frame %2")
                                .arg(bitmapExtent(slice.contents, true))
                                .arg(NSWidth(slice.frame) * backing)));
        QVERIFY2(std::abs(double(bitmapExtent(slice.contents, false)) -
                          NSHeight(slice.frame) * backing) <= 2,
                 qPrintable(QString("crop height %1 vs frame %2")
                                .arg(bitmapExtent(slice.contents, false))
                                .arg(NSHeight(slice.frame) * backing)));
        const CGPoint middle =
            CGPointMake(CGRectGetMidX(slice.frame), CGRectGetMidY(slice.frame));
        if (CGRectContainsPoint(viewport, middle)) coversViewport = true;
    }
    QVERIFY(coversViewport);
    // Tiles are page anchored: none may spill into the gap between pages,
    // which is what a tile placed with a stale scroll offset looks like.
    bool foundPage = false;
    CGFloat pageTop = 0, pageBottom = 0;
    for (CALayer *layer in surface.layer.sublayers)
        if (![layer.name hasPrefix:@"T:"]) {
            pageTop = NSMinY(layer.frame);
            pageBottom = NSMaxY(layer.frame);
            foundPage = true;
        }
    QVERIFY2(foundPage, "no page layer found");
    for (CALayer *tile in slices)
        QVERIFY2(NSMinY(tile.frame) >= pageTop - 1 &&
                     NSMaxY(tile.frame) <= pageBottom + 1,
                 qPrintable(QString("tile at %1..%2 outside page %3..%4")
                                .arg(NSMinY(tile.frame))
                                .arg(NSMaxY(tile.frame))
                                .arg(pageTop)
                                .arg(pageBottom)));

    // The page raster underneath is still the bounded one.
    bool stretched = false;
    for (CALayer *layer in surface.layer.sublayers)
        if (layer.contents && [layer.contentsGravity isEqual:kCAGravityResize])
            stretched = true;
    QVERIFY(stretched);

    // Position and edge sharpness of a known band.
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
    const QImage image = snapshot(host);
    QVERIFY(!image.isNull());
    const auto anchor = view->captureState().anchor;
    QCOMPARE(anchor.page, 0);
    const double expected =
        (288.0 - anchor.position.y() * 800.0) * 6.0 * backing;
    const int row = markerRow(image);
    QVERIFY2(row >= 0, "band is not on screen");
    QVERIFY2(
        std::abs(row - expected) <= 3,
        qPrintable(QString("Band at %1 expected %2").arg(row).arg(expected)));
    // A stretched crop smears the band edge over several rows.
    const int x = image.width() / 2;
    int soft = 0;
    for (int y = std::max(0, row - 8); y < std::min(image.height(), row); ++y) {
        const QRgb color = image.pixel(x, y);
        if (qRed(color) < 200 && qGreen(color) > 120) ++soft;
    }
    QVERIFY2(soft <= 2,
             qPrintable(QString("Edge smeared over %1 rows").arg(soft)));
}

void AdapterTest::pageImageBudget() {
    QTemporaryDir temp;
    const auto path = temp.filePath("budget.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture());
    file.close();

    auto *tab = application_->openFile(path);
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(application_->windowFor(tab));

    // Repeated mode/zoom changes exercise replacement invalidation, layer
    // reuse and the high-zoom allocation bound on ordinary/rotated pages.
    for (int index : {0, 2, 0}) {
        for (auto mode : {AppearanceMode::Normal, AppearanceMode::Inverted}) {
            tab->setAppearance(mode);
            auto *pdf = native(tab->view());

            QVERIFY(tab->navigate(
                {{index, {.5, .3}}, ZoomState{ZoomMode::Manual, 10}}));
            QTRY_VERIFY(std::abs(pdf.scaleFactor - 10) < .001);

            CGEventRef wheel = CGEventCreateScrollWheelEvent(
                nullptr, kCGScrollEventUnitPixel, 1, 0);
            [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:wheel]];
            CFRelease(wheel);
            QTRY_VERIFY(
                previewSurface(pdf).layer.sublayers.firstObject.contents);

            int images = 0;
            auto inspect = [&](auto &&self, CALayer *layer) -> bool {
                id contents = layer.contents;
                if (contents && ![contents isKindOfClass:NSImage.class] &&
                    (CFGetTypeID((__bridge CFTypeRef)contents) ==
                         CGImageGetTypeID() ||
                     CFGetTypeID((__bridge CFTypeRef)contents) ==
                         IOSurfaceGetTypeID())) {
                    auto image = (__bridge CGImageRef)contents;
                    const bool surface =
                        CFGetTypeID((__bridge CFTypeRef)contents) ==
                        IOSurfaceGetTypeID();
                    const auto w = surface
                                       ? IOSurfaceGetWidth((IOSurfaceRef)image)
                                       : CGImageGetWidth(image),
                               h = surface
                                       ? IOSurfaceGetHeight((IOSurfaceRef)image)
                                       : CGImageGetHeight(image);
                    if (w > 4096 || h > 4096 || w * h > 8 * 1024 * 1024)
                        return false;
                    ++images;
                }
                for (CALayer *child in layer.sublayers)
                    if (!self(self, child)) return false;
                return true;
            };

            QVERIFY2(inspect(inspect, previewSurface(pdf).layer),
                     "Temporary image exceeds 32 MiB");
            QVERIFY2(images > 0,
                     "High-zoom capture must exercise temporary page images");
        }
    }
}

void AdapterTest::lateThumbnail_data() {
    QTest::addColumn<bool>("inverted");
    QTest::newRow("normal") << false;
    QTest::newRow("inverted") << true;
}

void AdapterTest::lateThumbnail() {
    QFETCH(bool, inverted);
    QTemporaryDir temp;
    const auto path = temp.filePath("late-thumbnail.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    QVERIFY(file.write(fixture()) > 0);
    file.close();

    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1095, 923);
    activateNativeWindow(window);
    QTRY_VERIFY(tab->view()->isReady());

    tab->setAppearance(inverted ? AppearanceMode::Inverted
                                : AppearanceMode::Normal);
    QVERIFY(tab->navigate({{0, {0, 0}}, ZoomState{ZoomMode::Manual, .72}}));
    PDFView *pdf = native(tab->view());

    const auto findPaper = [pdf]() -> CALayer * {
        PDFPage *page = [pdf.document pageAtIndex:0];
        const NSRect expected =
            [pdf convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                    fromPage:page];
        for (CALayer *group in pdf.documentView.layer.sublayers) {
            CALayer *paper = group.sublayers.firstObject;
            if (!paper || !paper.backgroundColor) continue;
            const CGRect rect = [pdf.layer convertRect:paper.bounds
                                             fromLayer:paper];
            if (std::abs(rect.origin.y - expected.origin.y) < 1 &&
                std::abs(rect.size.height - expected.size.height) < 1 &&
                std::abs(rect.size.width - expected.size.width) < 1)
                return paper;
        }
        return nil;
    };

    QTRY_VERIFY(findPaper());
    CALayer *paper = findPaper();
    CALayer *thumbnail = [CALayer layer];
    QImage raw(320, 800, QImage::Format_ARGB32);
    raw.fill(Qt::magenta);
    id rawPixels = CFBridgingRelease(raw.toCGImage());
    QString error;

    auto captured = captureScroll(
        pdf, 1, 1,
        ^(int) {
          // Model a native preview that becomes visible and receives a
          // smaller, normal-color bitmap after entering the layer tree.
          [CATransaction begin];
          [CATransaction setDisableActions:YES];
          NSRect frame = paper.frame;
          frame.size.width *= .6;
          frame.size.height *= .6;
          thumbnail.frame = frame;
          thumbnail.zPosition = 10;
          [paper.superlayer addSublayer:thumbnail];
          thumbnail.backgroundColor = CGColorGetConstantColor(kCGColorWhite);
          thumbnail.contentsScale = 1;
          thumbnail.contentsGravity = kCAGravityTopLeft;
          thumbnail.contents = rawPixels;
          thumbnail.opacity = 1;
          [CATransaction commit];
          CGEventRef wheel = CGEventCreateScrollWheelEvent(
              nullptr, kCGScrollEventUnitPixel, 1, 0);
          [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:wheel]];
          CFRelease(wheel);
        },
        error);
    QVERIFY2(captured, qPrintable(error));
    QVERIFY(thumbnail.contents == rawPixels);
    QCOMPARE(thumbnail.opacity, 1.0f); // No mutation of PDFKit's page tree.
    QVERIFY(!previewSurface(pdf).hidden);

    [thumbnail removeFromSuperlayer];
    std::lock_guard lock(captured->mutex);
    QVERIFY(captured->frames.size() >= 2);

    for (const auto &frame : captured->frames) {
        int thumbnailPixels = 0;
        for (int y = 0; y < frame.height(); y += 4)
            for (int x = 0; x < frame.width(); x += 4) {
                const auto pixel = frame.pixel(x, y);
                thumbnailPixels += qRed(pixel) > 230 && qBlue(pixel) > 230 &&
                                   qGreen(pixel) < 25;
            }
        QVERIFY2(thumbnailPixels == 0,
                 "A late native thumbnail overlays the page at its old size");

        if (inverted)
            QVERIFY2(whitePaperBand(frame, .25, .4) < visibleWhitePaper,
                     "A late native thumbnail exposes white paper");
    }
}

void AdapterTest::lowZoomNativeHandoff_data() {
    QTest::addColumn<double>("zoom");
    for (double zoom : {.25, .22, .21, .20, .15, .10})
        QTest::newRow(qPrintable(QString::number(zoom))) << zoom;
}

void AdapterTest::lowZoomNativeHandoff() {
    QFETCH(double, zoom);
    QTemporaryDir temp;
    QString path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) {
        path = temp.filePath("low-zoom.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        // Fractional page dimensions expose PDFKit's pixel snapping in
        // document coordinates, as in the ARM architecture manual.
        file.write(
            fixture(false, 40, {}, "Helvetica", {}, QSizeF(595.28, 792)));
    }

    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 950, 850);
    activateNativeWindow(window);
    const int middle = tab->view()->pageCount() > 8350 ? 8344 : 10;

    for (int page : {middle, 0, tab->view()->pageCount() - 1}) {
        QVERIFY(tab->navigate(
            {{page, {0, .25}}, ZoomState{ZoomMode::Manual, zoom}}));
        auto *pdf = native(tab->view());
        QVERIFY(waitForPreviewHidden(pdf));
        // Drain deferred native layout notifications.
        QCoreApplication::processEvents();
        QTest::qWait(20);
        NSScrollView *overlay = scrollSurface(pdf);
        const auto origin = overlay.contentView.bounds.origin;
        CGEventRef wheel = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, page == 0 ? -30 : 30);
        [overlay scrollWheel:[NSEvent eventWithCGEvent:wheel]];
        CFRelease(wheel);
        QVERIFY(!previewSurface(pdf).hidden);
        QTRY_VERIFY(!NSEqualPoints(origin, overlay.contentView.bounds.origin));
        [pdf accessibilityHitTest:NSZeroPoint];
        QVERIFY(waitForPreviewHidden(pdf));
    }
}

void AdapterTest::darkPageEdges_data() {
    QTest::addColumn<double>("zoom");
    QTest::addColumn<QSizeF>("pageSize");
    for (const QSizeF size : {QSizeF(595.28, 792), QSizeF(1023.31, 595.276)})
        for (double zoom : {.52, .72, .913, .96, 1.13, 1.137, 1.25, 3.95})
            QTest::newRow(
                qPrintable(QString("%1-%2").arg(size.width()).arg(zoom)))
                << zoom << size;
}

void AdapterTest::darkPageEdges() {
    QFETCH(double, zoom);
    QFETCH(QSizeF, pageSize);
    auto *hints = qApp->styleHints();
    const auto originalScheme = hints->colorScheme();
    const auto restore =
        qScopeGuard([&] { hints->setColorScheme(originalScheme); });
    hints->setColorScheme(Qt::ColorScheme::Dark);
    QTRY_COMPARE(hints->colorScheme(), Qt::ColorScheme::Dark);

    QTemporaryDir temp;
    QFile file(temp.filePath("blank.pdf"));
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture(false, 4, "1 1 1 rg 0 0 2000 2000 re f\n", "Helvetica",
                       {}, pageSize));
    file.close();

    auto *tab = application_->openFile(file.fileName());
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    auto *window = application_->windowFor(tab);
    // Each data row opens a full document. Keep the suite's memory and
    // PDFKit work bounded instead of accumulating one tab per zoom.
    const auto close = qScopeGuard([window, tab] { window->closeTab(tab); });
    resizeTestWindow(window, 1250, 800);
    activateNativeWindow(window);
    tab->setAppearance(AppearanceMode::Inverted);
    QVERIFY(tab->navigate({{1, {0, .25}}, ZoomState{ZoomMode::Manual, zoom}}));

    auto *pdf = native(tab->view());
    QVERIFY(waitForPreviewHidden(pdf));
    for (PDFPage *page in pdf.visiblePages)
        page.displaysAnnotations = NO;
    QTest::qWait(150);
    const auto still = snapshot(pdf.superview);
    QVERIFY(!still.isNull());
    // The paper fills are separate from the raster tiles. They must be dark
    // even before a tile arrives or where its fractional edge leaves a gap.
    auto checkPaper = [&](bool inverted) {
        int checked = 0;
        for (CALayer *page in pdf.documentView.layer.sublayers) {
            if (![NSStringFromClass(page.class)
                    isEqualToString:@"PDFPageLayer"])
                continue;
            if (!NSIntersectsRect(
                    page.frame,
                    pdf.documentView.enclosingScrollView.documentVisibleRect))
                continue;
            for (CALayer *child in page.sublayers) {
                if (child.hidden || child.opacity == 0 ||
                    !child.backgroundColor ||
                    std::abs(NSWidth(child.bounds) - NSWidth(page.bounds)) >
                        .01 ||
                    std::abs(NSHeight(child.bounds) - NSHeight(page.bounds)) >
                        .01)
                    continue;
                NSColor *color =
                    [[NSColor colorWithCGColor:child.backgroundColor]
                        colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
                if (!color ||
                    std::abs(color.redComponent - (inverted ? 0 : 1)) > .01)
                    return false;
                ++checked;
            }
        }
        return checked > 0;
    };
    QVERIFY(checkPaper(true));

    NSScrollView *overlay = scrollSurface(pdf);
    CGEventRef cg =
        CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitPixel, 1, -30);
    [overlay scrollWheel:[NSEvent eventWithCGEvent:cg]];
    CFRelease(cg);
    QTRY_VERIFY(!previewSurface(pdf).hidden);
    QTest::qWait(300);

    const auto moving = snapshot(pdf.superview);
    QVERIFY(!moving.isNull());
    QCOMPARE(moving.pixelColor(moving.width() - 60, moving.height() / 2),
             still.pixelColor(still.width() - 60, still.height() / 2));

    for (const auto &image : {still, moving}) {
        const auto background =
            qGray(image.pixel(image.width() - 60, image.height() / 2));
        for (int y = 24; y < image.height() - 24; ++y)
            for (int x = 24; x < image.width() - 40; ++x)
                QVERIFY2(qGray(image.pixel(x, y)) <=
                             std::max(64, background + 2),
                         qPrintable(QString("Bright page edge at %1,%2: %3")
                                        .arg(x)
                                        .arg(y)
                                        .arg(qGray(image.pixel(x, y)))));
    }
    tab->setAppearance(AppearanceMode::Normal);
    [pdf accessibilityHitTest:NSZeroPoint];
    QVERIFY(waitForPreviewHidden(pdf));
    QVERIFY(checkPaper(false));
}

void AdapterTest::siblingPreviewHost() {
    QString error;
    auto revision = preparePdfDocumentBytes(fixture(), 1, error);
    QVERIFY2(revision, qPrintable(error));
    PreviewHost *host =
        [[PreviewHost alloc] initWithFrame:NSMakeRect(0, 0, 600, 800)
                                  revision:revision];
    [host setPageLayouts:{{0, {{0, 0}, {600, 800}}, 0, 2},
                          {1, {{0, 820}, {600, 800}}, 0, 2}}];
    auto update = [&](double y, bool inverted, unsigned generation) {
        [host updateOffset:{0, y}
                  viewport:{600, 800}
                     scale:1
                colorSpace:NSColorSpace.sRGBColorSpace
                  inverted:inverted
                generation:generation
               towardFirst:NO];
    };
    update(0, false, 1);
    QCOMPARE(host.displayedPageCount, NSUInteger(1));
    QTRY_VERIFY(host.layer.sublayers.firstObject.contents != nil);
    update(820, true, 2);
    QTRY_VERIFY(host.layer.sublayers.firstObject.contents != nil);
    QVERIFY(
        CGColorEqualToColor(host.layer.sublayers.firstObject.backgroundColor,
                            NSColor.blackColor.CGColor));
    update(0, false, 3);
    [host setPageLayouts:{}]; // A queued old-generation result cannot
                              // resurrect a page.
    QTest::qWait(100);
    QCOMPARE(host.displayedPageCount, NSUInteger(0));

    // Exercise the worker's nonzero crop origin and rotated output
    // dimensions.
    NSData *bytes = [NSData dataWithBytes:revision->bytes().constData()
                                   length:revision->bytes().size()];
    PDFDocument *document = [[PDFDocument alloc] initWithData:bytes];
    PDFPage *page = [document pageAtIndex:0];
    [page setBounds:NSMakeRect(10, 20, 120, 200) forBox:kPDFDisplayBoxCropBox];
    page.rotation = 90;
    NSData *rotated = document.dataRepresentation;
    auto rotatedRevision = preparePdfDocumentBytes(
        QByteArray(static_cast<const char *>(rotated.bytes), rotated.length), 2,
        error);
    QVERIFY(rotatedRevision);
    PreviewHost *rotatedHost =
        [[PreviewHost alloc] initWithFrame:NSMakeRect(0, 0, 200, 120)
                                  revision:rotatedRevision];
    [rotatedHost setPageLayouts:{{0, {{0, 0}, {200, 120}}, 90, 2}}];
    [rotatedHost updateOffset:{0, 0}
                     viewport:{200, 120}
                        scale:1
                   colorSpace:NSColorSpace.sRGBColorSpace
                     inverted:NO
                   generation:1
                  towardFirst:NO];
    QTRY_VERIFY(rotatedHost.layer.sublayers.firstObject.contents != nil);
    CFTypeRef pixels =
        (__bridge CFTypeRef)rotatedHost.layer.sublayers.firstObject.contents;

    if (CFGetTypeID(pixels) == IOSurfaceGetTypeID()) {
        QCOMPARE(IOSurfaceGetWidth((IOSurfaceRef)pixels), size_t(200));
        QCOMPARE(IOSurfaceGetHeight((IOSurfaceRef)pixels), size_t(120));
    } else {
        QCOMPARE(CGImageGetWidth((CGImageRef)pixels), size_t(200));
        QCOMPARE(CGImageGetHeight((CGImageRef)pixels), size_t(120));
    }

    [host purgeRasterCache];
    [host setPageLayouts:{{99999, {{0, 0}, {600, 800}}, 0, 2}}];
    update(0, false, 4);
    [host setHandoffFailed:YES];
    QCOMPARE(host.layer.sublayers.firstObject.sublayers.count, NSUInteger(1));
    QVERIFY(host.layer.sublayers.firstObject.contents == nil);
}
