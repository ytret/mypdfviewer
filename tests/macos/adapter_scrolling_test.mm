#include "adapter_fixture.h"
#include "adapter_test.h"
#include "platform/macos/rendering/selection_highlight.h"

using namespace adapter_test;

namespace {
const QByteArray selectPreviewLine =
    "BT /F1 24 Tf 60 430 Td (Preview selection starts here) Tj ET\n";

// Window point of an unrotated page location as the reader sees it while
// previews cover the frozen PDFView.
NSPoint displayedWindowPoint(PDFView *pdf, PDFPage *page, NSPoint pagePoint) {
    PreviewHost *preview = previewSurface(pdf);
    const NSRect frame =
        [preview frameForPageAtIndex:[pdf.document indexForPage:page]];
    const NSRect paper = [page boundsForBox:pdf.displayBox];
    const double x = (pagePoint.x - NSMinX(paper)) / NSWidth(paper);
    const double y = (NSMaxY(paper) - pagePoint.y) / NSHeight(paper);

    return [preview
        convertPoint:NSMakePoint(frame.origin.x + x * frame.size.width,
                                 frame.origin.y + y * frame.size.height)
              toView:nil];
}

// Scrolls far enough to keep the previews up, without leaving the first page.
void scrollIntoPreviewIdle(NSScrollView *surface, NSPoint location) {
    for (int run = 0; run < 2; ++run) {
        CGEventRef wheel = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -60);
        CGEventSetLocation(wheel, NSPointToCGPoint([surface.window
                                      convertPointToScreen:location]));
        [surface scrollWheel:[NSEvent eventWithCGEvent:wheel]];
        CFRelease(wheel);
    }
    QTest::qWait(300);
}
} // namespace

void AdapterTest::selectionHighlightAfterScroll_data() {
    QTest::addColumn<double>("scale");
    QTest::addColumn<int>("rotation");
    QTest::addColumn<bool>("inverted");
    QTest::newRow("actual-size") << 1.0 << 0 << false;
    QTest::newRow("zoomed") << 1.5 << 0 << false;
    QTest::newRow("rotated") << 1.0 << 90 << false;
    QTest::newRow("inverted") << 1.0 << 0 << true;
}

void AdapterTest::selectionHighlightAfterScroll() {
    QFETCH(double, scale);
    QFETCH(int, rotation);
    QFETCH(bool, inverted);
    QString error;
    auto revision = preparePdfDocumentBytes(
        fixture(false, 6, "BT /F1 24 Tf 200 400 Td (Scroll highlight) Tj ET\n",
                "Helvetica", {rotation}),
        1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 800);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    activateNativeWindow(&window);
    view->restoreState(
        {{0, {0, 0}},
         {ZoomMode::Manual, scale},
         inverted ? AppearanceMode::Inverted : AppearanceMode::Normal});
    auto *pdf = native(view.get());
    QTRY_VERIFY(previewSurface(pdf).hidden);
    view->setPointerTool(PointerTool::SelectText);
    PDFSelection *selection =
        [pdf.document findString:@"Scroll highlight" withOptions:0].firstObject;
    QVERIFY(selection);
    pdf.currentSelection = selection;
    view->focusDocument();
    PDFPage *page = [pdf.document pageAtIndex:0];
    NSScrollView *surface = scrollSurface(pdf);
    PreviewHost *preview = previewSurface(pdf);
    const NSRect original =
        [pdf convertRect:[pdf convertRect:[selection boundsForPage:page]
                                 fromPage:page]
                  toView:nil];
    const NSRect documentRect = [surface.documentView convertRect:original
                                                         fromView:nil];
    auto selectedRegion = [&] {
        const NSRect windowRect = [surface.documentView convertRect:documentRect
                                                             toView:nil];
        const NSRect rect = [preview convertRect:windowRect fromView:nil];
        const double backing = pdf.window.backingScaleFactor;
        return QRect(qRound(rect.origin.x * backing),
                     qRound(rect.origin.y * backing),
                     qRound(rect.size.width * backing),
                     qRound(rect.size.height * backing));
    };
    for (int delta : {-60, 60}) {
        CGEventRef wheel = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, delta);
        const NSPoint center = NSMakePoint(NSMidX(original), NSMidY(original));
        CGEventSetLocation(
            wheel, NSPointToCGPoint([pdf.window convertPointToScreen:center]));
        [surface scrollWheel:[NSEvent eventWithCGEvent:wheel]];
        CFRelease(wheel);
        QVERIFY(waitForPreviewIdle(pdf));
        QVERIFY(!preview.hidden);
        QTRY_VERIFY(previewRasterReady(pdf));
        QCOMPARE(QString::fromNSString(pdf.currentSelection.string),
                 QString("Scroll highlight"));
        const QImage selected = snapshot(preview);
        QVERIFY(!selected.isNull());
        const QRect region = selectedRegion();
        QVERIFY(selected.rect().contains(region));
        [pdf clearSelection];
        QVERIFY(waitForPreviewIdle(pdf));
        QVERIFY(!preview.hidden);
        const QImage cleared = snapshot(preview);
        QCOMPARE(cleared.size(), selected.size());
        int changed = 0;
        for (int y = region.top(); y <= region.bottom(); ++y)
            for (int x = region.left(); x <= region.right(); ++x) {
                const QColor a = selected.pixelColor(x, y);
                const QColor b = cleared.pixelColor(x, y);
                if (std::abs(a.red() - b.red()) +
                        std::abs(a.green() - b.green()) +
                        std::abs(a.blue() - b.blue()) >
                    30)
                    ++changed;
            }
        QVERIFY2(
            changed > region.width() * region.height() / 4,
            "the scrolling preview must visibly highlight the selected text");
        // Clearing and replacing a selection must update a visible preview.
        pdf.currentSelection = selection;
        QTest::qWait(50);
    }
    // Returning to native PDFKit keeps the same selected range.
    [pdf accessibilityHitTest:NSZeroPoint];
    QTRY_VERIFY(preview.hidden);
    QCOMPARE(QString::fromNSString(pdf.currentSelection.string),
             QString("Scroll highlight"));
}

void AdapterTest::selectionHighlightMatchesAcrossRenderingModes_data() {
    QTest::addColumn<double>("scale");
    QTest::addColumn<bool>("inverted");
    QTest::newRow("light") << 1.0 << false;
    QTest::newRow("light-zoomed") << 1.5 << false;
    QTest::newRow("inverted") << 1.0 << true;
}

void AdapterTest::selectionHighlightMatchesAcrossRenderingModes() {
    // PDFKit and the preview both paint the selection themselves. Paper
    // polarity decides the color and the blend, so both must resolve them the
    // same way: a multiply over dark paper paints nothing, which is what made
    // the native highlight disappear.
    QFETCH(double, scale);
    QFETCH(bool, inverted);
    // Normal paper keeps the light selection color in a dark window, while
    // inverted paper always uses the dark-surface color. Keep the preview and
    // native resolutions pinned to paper polarity rather than window chrome.
    NSAppearance *light = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    NSAppearance *dark =
        [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    QVERIFY(light && dark);
    QVERIFY([selectionHighlightColor(dark, NO)
        isEqualTo:selectionHighlightColor(light, NO)]);
    QVERIFY([selectionHighlightColor(light, YES)
        isEqualTo:selectionHighlightColor(dark, YES)]);
    QString error;
    auto revision = preparePdfDocumentBytes(
        fixture(false, 6,
                "BT /F1 24 Tf 200 360 Td (Matching highlight line) Tj ET\n",
                "Helvetica", {0}),
        1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 800);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    activateNativeWindow(&window);
    view->restoreState(
        {{0, {0, 0}},
         {ZoomMode::Manual, scale},
         inverted ? AppearanceMode::Inverted : AppearanceMode::Normal});
    view->setInverted(inverted);
    auto *pdf = native(view.get());
    auto *preview = previewSurface(pdf);
    QTRY_VERIFY(preview.hidden);
    view->setPointerTool(PointerTool::SelectText);
    PDFSelection *selection =
        [pdf.document findString:@"Matching highlight line" withOptions:0]
            .firstObject;
    QVERIFY(selection);
    PDFPage *page = [pdf.document pageAtIndex:0];
    const NSUInteger pageIndex = [pdf.document indexForPage:page];
    const NSRect paperBox = [page boundsForBox:pdf.displayBox];
    // Region of a window rectangle inside a snapshot of the given surface.
    auto regionIn = [&](NSView *surface, NSRect rect) {
        NSRect local = [surface convertRect:rect fromView:nil];

        if (!surface.isFlipped)
            local.origin.y = NSHeight(surface.bounds) - NSMaxY(local);
        const double backing = surface.window.backingScaleFactor;

        return QRect(qRound(NSMinX(local) * backing),
                     qRound(NSMinY(local) * backing),
                     qRound(NSWidth(local) * backing),
                     qRound(NSHeight(local) * backing));
    };
    auto selectedWindowRect = [&] {
        const NSRect selected = [selection boundsForPage:page];

        return [pdf convertRect:[pdf convertRect:selected fromPage:page]
                         toView:nil];
    };
    // The previews scroll independently of the frozen native viewport, so read
    // the selected band from the page frame the preview is showing.
    auto selectedPreviewRect = [&] {
        const NSRect frame = [preview frameForPageAtIndex:pageIndex];
        const NSRect selected = [selection boundsForPage:page];

        if (NSIsEmptyRect(frame) || NSIsEmptyRect(selected)) return NSZeroRect;
        const double x =
            (NSMinX(selected) - NSMinX(paperBox)) / NSWidth(paperBox);
        const double y =
            (NSMaxY(paperBox) - NSMaxY(selected)) / NSHeight(paperBox);

        return [preview
            convertRect:NSMakeRect(frame.origin.x + x * frame.size.width,
                                   frame.origin.y + y * frame.size.height,
                                   NSWidth(selected) / NSWidth(paperBox) *
                                       frame.size.width,
                                   NSHeight(selected) / NSHeight(paperBox) *
                                       frame.size.height)
                 toView:nil];
    };
    auto isGlyph = [&](const QColor &color) {
        // Selected text is light on inverted paper and dark on normal paper.
        if (inverted)
            return color.red() > 200 && color.green() > 200 &&
                   color.blue() > 200;

        return color.red() < 60 && color.green() < 60 && color.blue() < 60;
    };
    // The highlight must neither hide nor tint the glyphs it covers.
    auto glyphShare = [&](const QImage &paperImage, const QImage &highlighted,
                          const QRect &region) {
        int glyphs = 0, kept = 0;

        for (int y = region.top(); y <= region.bottom(); ++y) {
            for (int x = region.left(); x <= region.right(); ++x) {
                if (!isGlyph(paperImage.pixelColor(x, y))) continue;
                ++glyphs;
                if (isGlyph(highlighted.pixelColor(x, y))) ++kept;
            }
        }

        return glyphs < 50 ? 0.0 : double(kept) / glyphs;
    };
    // Most of the band has to change, and the highlight has to stand out from
    // the paper it covers.
    auto verifyVisible = [&](const QImage &paperImage,
                             const QImage &highlighted, const QRect &region) {
        QVERIFY(!region.isEmpty());
        int changed = 0;

        for (int y = region.top(); y <= region.bottom(); ++y)
            for (int x = region.left(); x <= region.right(); ++x) {
                const QColor before = paperImage.pixelColor(x, y);
                const QColor after = highlighted.pixelColor(x, y);

                if (std::abs(before.red() - after.red()) +
                        std::abs(before.green() - after.green()) +
                        std::abs(before.blue() - after.blue()) >
                    30)
                    ++changed;
            }
        QVERIFY2(changed > region.width() * region.height() / 3,
                 "the selection must be visible");
        const auto luminance = [](QRgb color) {
            return qRed(color) * .2126 + qGreen(color) * .7152 +
                   qBlue(color) * .0722;
        };

        QVERIFY2(std::abs(luminance(dominantColor(highlighted, region)) -
                          luminance(dominantColor(paperImage, region))) > 30,
                 "the highlight must stand out from the paper");
        QVERIFY2(glyphShare(paperImage, highlighted, region) >= .9,
                 "the highlight must keep the selected text readable");
    };

    [pdf clearSelection];
    QTest::qWait(100);
    const QImage nativePaper = snapshot(pdf);
    QVERIFY(!nativePaper.isNull());
    pdf.currentSelection = selection;
    QTest::qWait(150);
    const QImage nativeImage = snapshot(pdf);
    QCOMPARE(nativeImage.size(), nativePaper.size());
    const QRect nativeRegion =
        regionIn(pdf, selectedWindowRect()).intersected(nativeImage.rect());
    verifyVisible(nativePaper, nativeImage, nativeRegion);
    const QRgb nativeHighlight = dominantColor(nativeImage, nativeRegion);

    // The same band on the preview surface has to look the same.
    NSScrollView *surface = scrollSurface(pdf);
    const NSRect band = selectedWindowRect();

    scrollIntoPreviewIdle(surface, NSMakePoint(NSMidX(band), NSMidY(band)));
    QVERIFY(!preview.hidden);
    QTRY_VERIFY(previewRasterReady(pdf));
    QTest::qWait(120);
    [pdf clearSelection];
    QTest::qWait(120);
    const QImage previewPaper = snapshot(preview);
    QVERIFY(!previewPaper.isNull());
    pdf.currentSelection = selection;
    QTest::qWait(150);
    QCOMPARE(QString::fromNSString(pdf.currentSelection.string),
             QString("Matching highlight line"));
    const QImage previewImage = snapshot(preview);
    const QRect previewRegion = regionIn(preview, selectedPreviewRect())
                                    .intersected(previewImage.rect());
    verifyVisible(previewPaper, previewImage, previewRegion);
    const QRgb previewHighlight = dominantColor(previewImage, previewRegion);

    qInfo() << "Selection highlight" << inverted << scale
            << QColor(nativeHighlight) << QColor(previewHighlight);
    const auto sameColor = [](QRgb left, QRgb right) {
        return std::abs(qRed(left) - qRed(right)) <= 32 &&
               std::abs(qGreen(left) - qGreen(right)) <= 32 &&
               std::abs(qBlue(left) - qBlue(right)) <= 32;
    };

    QVERIFY2(sameColor(nativeHighlight, previewHighlight),
             "preview and native highlights must use the same color");

    // Handing the surface back to PDFKit moves the native viewport; the
    // highlight has to ride with the page.
    [pdf accessibilityHitTest:NSZeroPoint];
    QTRY_VERIFY(preview.hidden);
    QTest::qWait(100);
    const QImage handedBack = snapshot(pdf);
    QVERIFY(!handedBack.isNull());
    const QRect handoffRegion =
        regionIn(pdf, selectedWindowRect()).intersected(handedBack.rect());

    QVERIFY(!handoffRegion.isEmpty());
    QVERIFY2(
        sameColor(dominantColor(handedBack, handoffRegion), nativeHighlight),
        "the highlight must survive the handoff back to PDFKit");

    // Switching appearance swaps PDFKit's document view under the highlight.
    view->setAppearanceMode(inverted ? AppearanceMode::Normal
                                     : AppearanceMode::Inverted);
    view->setInverted(!inverted);
    QTRY_VERIFY(preview.hidden);
    QTRY_COMPARE(QString::fromNSString(pdf.currentSelection.string),
                 QString("Matching highlight line"));

    if (inverted)
        QVERIFY2(pdf.currentSelection.color == nil,
                 "normal paper keeps PDFKit's own highlight");
    else
        QVERIFY2([pdf.currentSelection.color isEqual:NSColor.whiteColor],
                 "inverted paper hands the highlight to the overlay");
}

void AdapterTest::selectTextStartsFromPreview() {
    // A Select Text press must start the selection it begins, instead of being
    // spent on the preview handoff that follows every scroll.
    QString error;
    auto revision =
        preparePdfDocumentBytes(fixture(false, 6, selectPreviewLine), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 800);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    activateNativeWindow(&window);
    view->restoreState(
        {{0, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    auto *pdf = native(view.get());
    QTRY_VERIFY(previewSurface(pdf).hidden);
    view->setPointerTool(PointerTool::SelectText);

    NSScrollView *surface = scrollSurface(pdf);
    scrollIntoPreviewIdle(surface,
                          [pdf convertPoint:NSMakePoint(NSMidX(pdf.visibleRect),
                                                        NSMidY(pdf.visibleRect))
                                     toView:nil]);
    QVERIFY(!previewSurface(pdf).hidden);
    QTRY_VERIFY(!NSIsEmptyRect([previewSurface(pdf) frameForPageAtIndex:0]));

    PDFPage *page = [pdf.document pageAtIndex:0];
    PDFSelection *line =
        [pdf.document findString:@"Preview selection starts here" withOptions:0]
            .firstObject;
    QVERIFY(line);
    const NSRect bounds = [line boundsForPage:page];
    QVERIFY(!NSIsEmptyRect(bounds));
    const NSPoint start = displayedWindowPoint(
        pdf, page, NSMakePoint(NSMinX(bounds) + 2, NSMidY(bounds)));
    const NSPoint end = displayedWindowPoint(
        pdf, page, NSMakePoint(NSMaxX(bounds) - 2, NSMidY(bounds)));
    const auto offset = surface.contentView.bounds.origin;
    const auto anchor = view->captureState().anchor;
    auto mouseEvent = [&](NSEventType type, NSPoint point) {
        return
            [NSEvent mouseEventWithType:type
                               location:point
                          modifierFlags:0
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:pdf.window.windowNumber
                                context:nil
                            eventNumber:1
                             clickCount:1
                               pressure:1];
    };
    // PDFKit tracks the selection inside mouseDown, so the rest of the gesture
    // has to be waiting for it.
    [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseDragged, end) atStart:NO];
    [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseUp, end) atStart:NO];
    [NSApp sendEvent:mouseEvent(NSEventTypeLeftMouseDown, start)];
    QVERIFY2(QString::fromNSString(pdf.currentSelection.string)
                 .contains("Preview selection starts here"),
             "the drag that starts the selection must not be swallowed");
    QVERIFY(NSEqualPoints(offset, surface.contentView.bounds.origin));
    QCOMPARE(view->captureState().anchor.page, anchor.page);
    QCOMPARE(view->captureState().anchor.position, anchor.position);
    // The usual preview handoff still completes after the gesture.
    QVERIFY(waitForPreviewHidden(pdf));
    QCOMPARE(QString::fromNSString(pdf.currentSelection.string),
             QString("Preview selection starts here"));
    QCOMPARE(view->captureState().anchor.page, anchor.page);
}

void AdapterTest::selectTextDoubleClickFromPreview() {
    // The second click of a double-click arrives while the first one's handoff
    // is still in flight. It must reach PDFKit instead of being swallowed.
    QString error;
    auto revision =
        preparePdfDocumentBytes(fixture(false, 6, selectPreviewLine), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 800);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    activateNativeWindow(&window);
    view->restoreState(
        {{0, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    auto *pdf = native(view.get());
    QTRY_VERIFY(previewSurface(pdf).hidden);
    view->setPointerTool(PointerTool::SelectText);

    NSScrollView *surface = scrollSurface(pdf);
    scrollIntoPreviewIdle(surface,
                          [pdf convertPoint:NSMakePoint(NSMidX(pdf.visibleRect),
                                                        NSMidY(pdf.visibleRect))
                                     toView:nil]);
    QVERIFY(!previewSurface(pdf).hidden);
    QTRY_VERIFY(!NSIsEmptyRect([previewSurface(pdf) frameForPageAtIndex:0]));

    PDFPage *page = [pdf.document pageAtIndex:0];
    PDFSelection *word =
        [pdf.document findString:@"selection" withOptions:0].firstObject;
    QVERIFY(word);
    const NSRect bounds = [word boundsForPage:page];
    QVERIFY(!NSIsEmptyRect(bounds));
    const NSPoint point = displayedWindowPoint(
        pdf, page, NSMakePoint(NSMidX(bounds), NSMidY(bounds)));
    auto mouseEvent = [&](NSEventType type, NSInteger clickCount) {
        return
            [NSEvent mouseEventWithType:type
                               location:point
                          modifierFlags:0
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:pdf.window.windowNumber
                                context:nil
                            eventNumber:1
                             clickCount:clickCount
                               pressure:1];
    };
    [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseUp, 1) atStart:NO];
    [NSApp sendEvent:mouseEvent(NSEventTypeLeftMouseDown, 1)];
    // No wait here: the first click's demand sync is deliberately in flight.
    [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseUp, 2) atStart:NO];
    [NSApp sendEvent:mouseEvent(NSEventTypeLeftMouseDown, 2)];
    QVERIFY2(QString::fromNSString(pdf.currentSelection.string) ==
                 QString("selection"),
             "the second click of a double-click must reach PDFKit");
    QVERIFY(waitForPreviewHidden(pdf));
}

void AdapterTest::overlayScrollLifecycle() {
    QTemporaryDir temp;
    QFile file(temp.filePath("overlay.pdf"));
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture(false, 40));
    file.close();
    auto *tab = application_->openFile(file.fileName());
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(application_->windowFor(tab));
    QVERIFY(tab->navigate({{10, {0, .25}}, ZoomState{ZoomMode::Manual, 1.2}}));
    auto *pdf = native(tab->view());
    QTRY_VERIFY(std::abs(pdf.scaleFactor - 1.2) < .001);
    QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
    NSScrollView *overlay = scrollSurface(pdf);
    QVERIFY(overlay);
    NSScrollView *frozen = pdf.documentView.enclosingScrollView;
    QCOMPARE(frozen.verticalScroller.alphaValue, 0.0);
    QVERIFY(!frozen.verticalScroller.enabled);
    const auto nativeOrigin = frozen.contentView.bounds.origin;
    const auto original = overlay.contentView.bounds.origin;
    auto wheel = [&] {
        CGEventRef cg = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -30);
        // Direct delivery verifies the overlay begins before AppKit moves
        // it.
        NSPoint point = [pdf convertPoint:NSMakePoint(100, 100) toView:nil];
        CGEventSetLocation(
            cg, NSPointToCGPoint([pdf.window convertPointToScreen:point]));
        NSEvent *event = [NSEvent eventWithCGEvent:cg];
        [overlay scrollWheel:event];
        CFRelease(cg);
    };
    wheel();
    QVERIFY(!previewSurface(pdf).hidden);
    QTRY_VERIFY_WITH_TIMEOUT(
        !NSEqualPoints(original, overlay.contentView.bounds.origin), 200);
    QVERIFY(NSEqualPoints(nativeOrigin, frozen.contentView.bounds.origin));
    QTest::qWait(80);
    wheel();
    // PreviewIdle must never synchronize simply because time passed.
    QVERIFY(waitForPreviewIdle(pdf));
    QTest::qWait(50);
    QVERIFY(!previewSurface(pdf).hidden);
    QVERIFY(NSEqualPoints(nativeOrigin, frozen.contentView.bounds.origin));
    const auto anchor = tab->captureState().anchor;

    tab->setAppearance(AppearanceMode::Inverted);
    QVERIFY(native(tab->view()) == pdf);
    QVERIFY(NSEqualPoints(nativeOrigin, frozen.contentView.bounds.origin));
    QCOMPARE(tab->captureState().anchor.position, anchor.position);
    wheel();
    QVERIFY(NSEqualPoints(nativeOrigin, frozen.contentView.bounds.origin));
    QVERIFY(waitForPreviewIdle(pdf));
    // Keyboard input reaches the router through normal AppKit dispatch.
    tab->view()->focusDocument();
    const auto beforeKey = overlay.contentView.bounds.origin;
    NSEvent *key =
        [NSEvent keyEventWithType:NSEventTypeKeyDown
                               location:NSZeroPoint
                          modifierFlags:0
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:pdf.window.windowNumber
                                context:nil
                             characters:@" "
            charactersIgnoringModifiers:@" "
                              isARepeat:NO
                                keyCode:125];
    [NSApp sendEvent:key];
    QCOMPARE(overlay.contentView.bounds.origin.y, beforeKey.y + 40);
    QVERIFY(NSEqualPoints(nativeOrigin, frozen.contentView.bounds.origin));
    QVERIFY(waitForPreviewIdle(pdf));
    // New scroll input invalidates a demand target before readiness can
    // reveal it.
    [pdf accessibilityHitTest:NSZeroPoint];
    const auto syncOrigin = frozen.contentView.bounds.origin;
    wheel();
    QVERIFY(waitForPreviewIdle(pdf));
    QVERIFY(!previewSurface(pdf).hidden);
    QVERIFY(NSEqualPoints(syncOrigin, frozen.contentView.bounds.origin));
    // Explicit navigation forces a covered sync and restores click-through.
    QVERIFY(tab->navigate({{12, {0, .25}}, std::nullopt}));
    QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
    QCOMPARE(tab->view()->captureState().anchor.page, 12);
    QVERIFY(!NSEqualPoints(nativeOrigin, frozen.contentView.bounds.origin));

    // Scrolling and a selection click must keep the same shadow-free
    // page edges across the preview-to-PDFKit handoff.
    QVERIFY(!pdf.pageShadowsEnabled);
    tab->view()->setPointerTool(PointerTool::SelectText);
    wheel();
    QVERIFY(waitForPreviewIdle(pdf));
    QVERIFY(!previewSurface(pdf).hidden);
    for (CALayer *page in previewSurface(pdf).layer.sublayers)
        QCOMPARE(page.shadowOpacity, 0.0f);
    const NSPoint point = [pdf convertPoint:NSMakePoint(100, 100) toView:nil];
    auto mouseEvent = [&](NSEventType type) {
        return
            [NSEvent mouseEventWithType:type
                               location:point
                          modifierFlags:0
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:pdf.window.windowNumber
                                context:nil
                            eventNumber:1
                             clickCount:1
                               pressure:0];
    };
    // The press reaches PDFView now, so PDFKit tracks the selection inside
    // mouseDown until the release is delivered to it.
    [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseUp) atStart:NO];
    [NSApp sendEvent:mouseEvent(NSEventTypeLeftMouseDown)];
    QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
    QVERIFY(!pdf.pageShadowsEnabled);
}

void AdapterTest::pageNumberFollowsWheelScroll() {
    QTemporaryDir temp;
    QFile file(temp.filePath("wheel-scroll.pdf"));
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture(false, 40));
    file.close();
    auto *tab = application_->openFile(file.fileName());
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(application_->windowFor(tab));
    QVERIFY(tab->navigate({{2, {0, 0}}, ZoomState{ZoomMode::Manual, 1.0}}));
    auto *pdf = native(tab->view());
    QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
    NSScrollView *overlay = scrollSurface(pdf);
    QVERIFY(overlay);
    auto wheel = [&](int delta) {
        CGEventRef cg = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, delta);
        NSPoint point = [pdf convertPoint:NSMakePoint(100, 100) toView:nil];
        CGEventSetLocation(
            cg, NSPointToCGPoint([pdf.window convertPointToScreen:point]));
        NSEvent *event = [NSEvent eventWithCGEvent:cg];
        [overlay scrollWheel:event];
        CFRelease(cg);
    };
    auto *entry =
        application_->windowFor(tab)->findChild<QLineEdit *>("pageEntry");
    QVERIFY(entry);
    auto verifyPage = [&] {
        QCOMPARE(entry->text(),
                 tab->view()
                     ->revision()
                     ->pageLabels()[tab->captureState().anchor.page]);
    };

    // Check every wheel step while input keeps the session active, before
    // the idle tick can update the toolbar.
    for (int run = 0; run < 4; ++run) {
        QSignalSpy stateChanges(tab->view(), &PdfView::stateChanged);
        const int before = tab->captureState().anchor.page;
        for (int step = 0; step < 20; ++step) {
            wheel(-60);
            QTest::qWait(12);
            verifyPage();
        }
        // PreviewIdle runs 120 ms after the last input; the toolbar updates
        // from that tick, so this only needs the idle budget plus margin.
        QTest::qWait(250);
        QVERIFY2(!stateChanges.isEmpty(),
                 "Settling never reached PreviewIdle, so the page number "
                 "stayed stale");
        QVERIFY(tab->captureState().anchor.page > before);
        for (int step = 0; step < 20; ++step) {
            wheel(60);
            QTest::qWait(12);
            verifyPage();
        }
        QTest::qWait(250);
    }

    entry->setFocus();
    QTRY_VERIFY(entry->hasFocus());
    entry->selectAll();
    QTest::keyClicks(entry, "#17");
    QSignalSpy editingChanges(tab->view(), &PdfView::stateChanged);
    const int beforeEditing = tab->captureState().anchor.page;

    for (int step = 0; step < 20; ++step) {
        wheel(-60);
        QTest::qWait(12);
        QCOMPARE(entry->text(), QString("#17"));
    }

    QVERIFY(tab->captureState().anchor.page > beforeEditing);
    QVERIFY(!editingChanges.isEmpty());
    tab->focusDocument();
    QTRY_VERIFY(!entry->hasFocus());
    verifyPage();
}

void AdapterTest::scrollingPixels() {
    auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty())
        QSKIP("Set MYPDFVIEWER_TEST_PDF for temporal rendering checks");
    auto *tab = application_->openFile(path);
    auto *window = application_->windowFor(tab);
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(window);
    const int startPage = std::min(7296, tab->view()->pageCount() - 12);
    QVERIFY(startPage >= 0);
    bool degraded = false;

    for (int run = 0; run < 12; ++run) {
        const auto mode =
            run < 6 ? AppearanceMode::Normal : AppearanceMode::Inverted;
        tab->setAppearance(mode);
        auto *pdf = native(tab->view());
        const int page = startPage + run;
        QVERIFY(tab->navigate(
            {{page, {0, .4}}, ZoomState{ZoomMode::Manual, 1.35}}));
        NSClipView *clip = pdf.documentView.enclosingScrollView.contentView;
        QSignalSpy stateChanges(tab->view(), &PdfView::stateChanged);
        auto *scrollChanges = &stateChanges;
        double __block scrolledAt = 0;
        QString error;
        auto captured = captureScroll(
            pdf, 1, pdf.window.backingScaleFactor,
            ^(int) {
              scrollChanges->clear();
              scrolledAt =
                  CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()));
              NSPoint origin = clip.bounds.origin;
              origin.y -= 850;
              [clip scrollToPoint:origin];
            },
            error);
        QVERIFY2(captured, qPrintable(error));
        QVERIFY2(!stateChanges.isEmpty(),
                 "Scrolling must still update the reader UI");
        std::lock_guard lock(captured->mutex);
        const auto &frames = captured->frames;
        QVERIFY(frames.size() >= 2);
        const QImage before =
            frames.front().convertToFormat(QImage::Format_RGB32);
        const QImage after =
            frames.back().convertToFormat(QImage::Format_RGB32);
        auto distance = [](const QImage &a, const QImage &b) {
            double sum = 0;
            for (int y = 0; y < a.height(); ++y)
                for (int x = 0; x < a.width(); ++x)
                    sum +=
                        std::abs(qGray(a.pixel(x, y)) - qGray(b.pixel(x, y)));
            return sum / (a.width() * a.height());
        };
        QVERIFY2(distance(before, after) > 1,
                 "Capture must include the scroll transition");
        double intermediateError = 0;
        for (size_t index = 0; index < frames.size(); ++index) {
            const auto &frame = frames[index];
            const auto image = frame.convertToFormat(QImage::Format_RGB32);
            QCOMPARE(image.size(), after.size());
            const double fromBefore = distance(image, before);
            const double fromAfter = distance(image, after);
            const double error = std::min(fromBefore, fromAfter);
            intermediateError = std::max(intermediateError, error);
            if (error >= 1)
                qInfo() << "Degraded frame/time/before/after" << index
                        << captured->times[index] - scrolledAt << fromBefore
                        << fromAfter;
        }
        qInfo() << "Scroll run/mode/frames/intermediate error" << run
                << (mode == AppearanceMode::Normal ? "Normal" : "Inverted")
                << frames.size() << intermediateError;
        const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
        if (!output.isEmpty()) {
            QDir().mkpath(output);
            for (size_t i = 0; i < frames.size(); ++i)
                frames[i].save(QString("%1/scroll-%2-%3.png")
                                   .arg(output)
                                   .arg(run)
                                   .arg(i, 3, 10, QChar('0')));
        }
        // A newly revealed page must match the settled native rendering.
        // The old queued-scroll path showed an intermediate error of ~3.4.
        degraded |= intermediateError >= 1;
    }

    QVERIFY2(!degraded, "Scrolling exposes a transient degraded frame");
}

void AdapterTest::fastInvertedScrolling() {
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());

    if (tab->view()->pageCount() < 750)
        QSKIP("Fast scrolling needs an extended range of uncached pages");
    activateNativeWindow(application_->windowFor(tab));
    tab->setAppearance(AppearanceMode::Inverted);
    auto *pdf = native(tab->view());
    const int startPage = std::min(7296, tab->view()->pageCount() - 750);
    bool flashed = false;
    const int deltas[] = {380, 850, -2300, 380, 850, 2300};

    for (int run = 0; run < 6; ++run) {
        const int page = startPage + 125 * run;
        const ZoomState zoom{ZoomMode::Manual, run < 3 ? 1.35 : .8};
        QVERIFY(tab->navigate({{page, {0, .4}}, zoom}));
        NSScrollView *scroll = scrollSurface(pdf);
        const int delta = deltas[run];
        constexpr int steps = 45;
        QString error;
        auto captured = captureScroll(
            pdf, steps, 1,
            ^(int) {
              CGEventRef wheel = CGEventCreateScrollWheelEvent(
                  nullptr, kCGScrollEventUnitPixel, 1, delta);
              [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
              CFRelease(wheel);
            },
            error);
        QVERIFY2(captured, qPrintable(error));
        QVERIFY(std::abs(tab->view()->captureState().anchor.page - page) > 15);

        std::lock_guard lock(captured->mutex);
        const auto &frames = captured->frames;
        QVERIFY2(frames.size() >= 20,
                 "Expected a sequence of scrolling frames");
        int longestBand = 0;
        for (const auto &frame : frames)
            longestBand = std::max(longestBand, whitePaperBand(frame));
        qInfo() << "Fast inverted scroll run/frames/white band (points)" << run
                << frames.size() << longestBand;
        flashed |= longestBand >= visibleWhitePaper;
    }

    QVERIFY2(!flashed, "Inverted scrolling exposes white paper");
}

void AdapterTest::sustainedScrolling() {
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());

    if (tab->view()->pageCount() < 4500)
        QSKIP("Sustained scrolling needs a large manual");
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1450, 980);
    activateNativeWindow(window);
    qInfo() << "Sustained scroll display maximum Hz"
            << native(tab->view()).window.screen.maximumFramesPerSecond;
    QVERIFY2(native(tab->view()).window.screen.maximumFramesPerSecond >= 120,
             "Acceptance measurements require the 120 Hz display");
    bool budgetsPassed = true;
    double firstMedian[2]{};

    for (int run = 0; run < 18; ++run) {
        const bool narrow = run >= 10;
        const bool ramped = run >= 14;
        const bool towardEnd = (run - 10) % 4 < 2;
        const bool contents = run == 8 || run == 9;
        const bool reportedSection = run >= 6;
        if (run == 6) resizeTestWindow(window, 1380, 980);
        if (run == 10) resizeTestWindow(window, 655, 832);
        const bool inverted = run % 2 != 0;
        const bool fast = run < 4;
        const bool slow = !fast && !reportedSection && !narrow;
        tab->setAppearance(inverted ? AppearanceMode::Inverted
                                    : AppearanceMode::Normal);
        PDFView *pdf = native(tab->view());
        const int originalStart = narrow            ? (towardEnd ? 8277 : 8316)
                                  : contents        ? 13
                                  : reportedSection ? 8342
                                                    : 14557 + 9 * (run % 4);
        // A64's shared-pseudocode pages 4250–4359 are populated throughout.
        // Proportional mapping lands on nearly empty instruction tails,
        // where unchanged white pixels cannot measure frame cadence.
        const int start = tab->view()->pageCount() >= 14600 ? originalStart
                          : narrow          ? (towardEnd ? 4275 : 4335)
                          : contents        ? 4260
                          : reportedSection ? 4300
                                            : 4290 + 9 * (run % 4);
        const double zoom = narrow ? .72 : reportedSection ? 1.82 : 1.76;
        QVERIFY(tab->navigate(
            {{start, {0, .25}}, ZoomState{ZoomMode::Manual, zoom}}));
        NSScrollView *scroll = scrollSurface(pdf);
        constexpr int inputRate = 120;
        // Slow runs use a small delta, so they need more events to cross
        // several pages. 330 events at 24 px cover about 5.5 pages at
        // 176%, which stays within the capture's bounded frame budget.
        const int steps = reportedSection && !narrow ? 180
                          : reportedSection          ? 150
                          : slow                     ? 330
                                                     : 120;
        const int delta = ramped            ? (towardEnd ? -240 : 240)
                          : narrow          ? (towardEnd ? -50 : 80)
                          : contents        ? -75
                          : reportedSection ? -48
                          : fast            ? (run < 2 ? 115 : -115)
                                            : (inverted ? -24 : 24);
        int __block visibilityUpdates = 0;
        NSPoint __block nativeOrigin = NSZeroPoint;
        NSUInteger __block peakCacheBytes = 0;
        id boundsObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:NSViewBoundsDidChangeNotification
                        object:pdf.documentView.enclosingScrollView.contentView
                         queue:nil
                    usingBlock:^(NSNotification *) { ++visibilityUpdates; }];
        std::vector<double> eventTimes;
        std::vector<double> handlerTimes;
        auto *times = &eventTimes;
        auto *durations = &handlerTimes;
        QString error;
        auto captured = captureScroll(
            pdf, steps, .5,
            ^(int step) {
              // Ramp past a quarter of the viewport per event so a
              // fast swipe exercises the prepared path at peak speed.
              const int ramp = 32 + 6 * std::min(step, steps - step);
              const int wheelDelta =
                  ramped ? std::clamp(delta, -ramp, ramp) : delta;
              CGEventRef wheel = CGEventCreateScrollWheelEvent(
                  nullptr, kCGScrollEventUnitPixel, 1, wheelDelta);
              times->push_back(
                  CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())));
              if (step == 0) {
                  visibilityUpdates = 0;
                  nativeOrigin = pdf.documentView.enclosingScrollView
                                     .contentView.bounds.origin;
              }
              [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
              durations->push_back(
                  CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) -
                  times->back());
              CFRelease(wheel);
              peakCacheBytes = std::max(peakCacheBytes,
                                        previewSurface(pdf).cachedRasterBytes);
            },
            error, 1.0 / inputRate, inputRate);
        [NSNotificationCenter.defaultCenter removeObserver:boundsObserver];
        QVERIFY2(captured, qPrintable(error));
        QVERIFY(!previewSurface(pdf).hidden);
        QVERIFY(NSEqualPoints(
            nativeOrigin,
            pdf.documentView.enclosingScrollView.contentView.bounds.origin));
        QCOMPARE(visibilityUpdates, 0);
        QVERIFY(peakCacheBytes <= 128 * 1024 * 1024);
        qInfo() << "ACCEPTANCE cache bytes" << tab->view()->pageCount() << run
                << peakCacheBytes;
        QVERIFY(scroll.contentView.postsBoundsChangedNotifications);
        const int finalPage = tab->view()->captureState().anchor.page;
        QVERIFY2(std::abs(finalPage - start) >= 5,
                 qPrintable(QString("Gesture must cross five pages: %1 -> %2")
                                .arg(start)
                                .arg(finalPage)));
        QCOMPARE(eventTimes.size(), size_t(steps));
        std::lock_guard lock(captured->mutex);
        double blankSince = 0, longestBlank = 0, longestEventGap = 0;
        for (size_t i = 1; i < eventTimes.size(); ++i)
            longestEventGap =
                std::max(longestEventGap, eventTimes[i] - eventTimes[i - 1]);
        int movingFrames = 0;
        int longestWhiteBand = 0;
        const QImage *previousFrame = nullptr;
        double previousFrameTime = 0;
        std::vector<double> frameGaps;
        for (size_t i = 0; i < captured->frames.size(); ++i) {
            const auto &frame = captured->frames[i];
            const double time = captured->times[i];
            if (time < eventTimes.front() || time > eventTimes.back() + .3)
                continue;
            ++movingFrames;
            if (inverted)
                longestWhiteBand =
                    std::max(longestWhiteBand, whitePaperBand(frame));
            if (time <= eventTimes.back() &&
                (!previousFrame || frame != *previousFrame)) {
                if (previousFrame)
                    frameGaps.push_back(time - previousFrameTime);
                previousFrame = &frame;
                previousFrameTime = time;
            }
            // Measure missing content during movement. After the last
            // event a short page can come to rest on its empty margin.
            if (time > eventTimes.back()) continue;
            int ink = 0;
            for (int y = frame.height() / 10; y < frame.height() * 9 / 10;
                 y += 2)
                for (int x = frame.width() / 8; x < frame.width() * 7 / 8;
                     x += 2) {
                    const auto value = qGray(frame.pixel(x, y));
                    ink += inverted ? value > 64 : value < 191;
                }
            if (ink < 30) {
                if (blankSince == 0) blankSince = time;
                longestBlank = std::max(longestBlank, time - blankSince);
            } else
                blankSince = 0;
        }
        QCOMPARE(handlerTimes.size(), size_t(steps));
        const double totalHandlerTime =
            std::accumulate(handlerTimes.begin(), handlerTimes.end(), 0.0);
        const double firstEventTime = handlerTimes.front();
        std::sort(handlerTimes.begin(), handlerTimes.end());
        const double median = handlerTimes[steps / 2];
        const double p95 = handlerTimes[(steps - 1) * 95 / 100];
        QVERIFY2(!frameGaps.empty(), "Capture must show changing content");
        std::sort(frameGaps.begin(), frameGaps.end());
        qInfo() << "Sustained scroll run/delta/pages/frames/white band/blank "
                   "seconds/event gap/handler p50 max ms/frame gaps p50 p90 "
                   "max ms/bounds notifications"
                << run << delta << start + 1 << finalPage + 1 << movingFrames
                << longestWhiteBand << longestBlank << longestEventGap
                << median * 1000 << handlerTimes.back() * 1000
                << frameGaps[frameGaps.size() / 2] * 1000
                << frameGaps[frameGaps.size() * 9 / 10] * 1000
                << frameGaps.back() * 1000 << visibilityUpdates;
        qInfo() << "Sustained scroll run/total handler ms/first event ms" << run
                << totalHandlerTime * 1000 << firstEventTime * 1000;
        qInfo() << "Sustained scroll run/frame gaps of at least 29 ms" << run
                << std::count_if(frameGaps.begin(), frameGaps.end(),
                                 [](double gap) { return gap >= .029; });
        QVERIFY2(movingFrames >= 40 &&
                     captured->times.back() >= eventTimes.back() - .15,
                 "Capture must cover the sustained scrolling sequence");
        QVERIFY2(longestBlank < .2,
                 "Page content disappears during sustained scrolling");
        QVERIFY2(longestWhiteBand < visibleWhitePaper,
                 "Inverted sustained scrolling exposes white paper");
        QVERIFY2(longestEventGap < .15,
                 "Page preparation stalls the scrolling event loop");
        qInfo() << "ACCEPTANCE pages/run/input p95 ms/frame p99 max ms"
                << tab->view()->pageCount() << run << p95 * 1000
                << frameGaps[(frameGaps.size() - 1) * 99 / 100] * 1000
                << frameGaps.back() * 1000;
        budgetsPassed &=
            p95 <= .002 &&
            frameGaps[(frameGaps.size() - 1) * 99 / 100] <= .0167 &&
            frameGaps.back() <= .0333;
        QVERIFY2(median < 1.0 / inputRate,
                 "Median scroll handling exceeds the 120 Hz frame budget");
        if (narrow)
            QVERIFY2(visibilityUpdates <= 8,
                     "PDFKit repeatedly takes over while crossing pages");
        // Compare each mode with itself to allow for hardware and
        // rendering costs that differ between appearances.
        if (run < 2)
            firstMedian[inverted] = median;
        else if (!reportedSection)
            QVERIFY2(median <= firstMedian[inverted] * 1.5 + .004,
                     "Switching appearance progressively slows scrolling");
    }

    QVERIFY2(budgetsPassed,
             "Section 13 input/frame budgets failed; see ACCEPTANCE rows");
}

void AdapterTest::scrollingBetweenSwipes() {
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());

    if (tab->view()->pageCount() < 8350)
        QSKIP("The swipe sequence needs page 8345 of the ARM manual");
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1380, 980);
    activateNativeWindow(window);
    tab->setAppearance(AppearanceMode::Inverted);
    constexpr int page = 8344;
    QVERIFY(
        tab->navigate({{page, {0, .25}}, ZoomState{ZoomMode::Manual, 1.82}}));
    PDFView *pdf = native(tab->view());
    QTRY_COMPARE(tab->view()->captureState().anchor.page, page);
    QTRY_VERIFY(std::abs(pdf.scaleFactor - 1.82) < .001);
    NSScrollView *scroll = scrollSurface(pdf);
    NSClipView *clip = scroll.contentView;
    const auto move = [scroll] {
        CGEventRef wheel = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -12);
        [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
        CFRelease(wheel);
    };
    QVERIFY(clip.postsBoundsChangedNotifications);

    // Direct delivery omits the native gesture-start notification. The
    // first movement should prepare the viewer for the next event.
    const auto initial = clip.bounds.origin.y;
    move();
    QTRY_VERIFY_WITH_TIMEOUT(clip.bounds.origin.y != initial, 200);
    QVERIFY(!previewSurface(pdf).hidden);
    [NSNotificationCenter.defaultCenter
        postNotificationName:NSScrollViewDidEndLiveScrollNotification
                      object:scroll];
    QTest::qWait(110);
    QVERIFY(!previewSurface(pdf).hidden);
    const auto before = clip.bounds.origin.y;
    move();
    QTRY_VERIFY_WITH_TIMEOUT(clip.bounds.origin.y != before, 80);
    QVERIFY(!previewSurface(pdf).hidden);
    QTest::qWait(150);
    QVERIFY(!previewSurface(pdf).hidden);
    QCOMPARE(tab->view()->captureState().anchor.page, page);
}

void AdapterTest::preparedScrollPagePixels_data() {
    QTest::addColumn<bool>("narrowWindow");
    QTest::addColumn<int>("preparedPages");
    QTest::addColumn<double>("zoom");
    QTest::addColumn<int>("jumpDelta");
    QTest::addColumn<int>("lateralDelta");

    QTest::newRow("register-tables") << false << 1 << 1.76 << 0 << 0;
    QTest::newRow("72-percent") << true << 1 << .72 << 0 << 0;
    QTest::newRow("rolling-prepared-pages") << false << 3 << 1.76 << 0 << 0;
    QTest::newRow("rolling-at-72-percent") << true << 3 << .72 << 0 << 0;
    QTest::newRow("jump-at-72-percent") << true << 1 << .72 << -1400 << 0;
    QTest::newRow("jump-at-135-percent") << true << 1 << 1.35 << -4000 << 0;
    QTest::newRow("pan-at-135-percent") << true << 1 << 1.35 << 0 << -260;
}

void AdapterTest::preparedScrollPagePixels() {
    QFETCH(bool, narrowWindow);
    QFETCH(int, preparedPages);
    QFETCH(double, zoom);
    QFETCH(int, jumpDelta);
    QFETCH(int, lateralDelta);
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());

    if (tab->view()->pageCount() < 14600)
        QSKIP("Prepared page checks use the ARM manual's register tables");
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, narrowWindow ? QSize(655, 832) : QSize(1380, 980));
    activateNativeWindow(window);
    auto *entry = window->findChild<QLineEdit *>("pageEntry");
    QVERIFY(entry);

    for (const bool inverted : {false, true}) {
        tab->setAppearance(inverted ? AppearanceMode::Inverted
                                    : AppearanceMode::Normal);
        PDFView *pdf = native(tab->view());
        const int page = narrowWindow ? (inverted ? 8316 : 8282)
                                      : (inverted ? 14566 : 14557);
        const bool singleEvent = jumpDelta || lateralDelta;
        const int delta = singleEvent ? jumpDelta : narrowWindow ? -55 : 115;
        QVERIFY(tab->navigate(
            {{page, {0, .25}}, ZoomState{ZoomMode::Manual, zoom}}));
        NSScrollView *scroll = scrollSurface(pdf);
        QString error;
        double __block installedAt = 0;
        int __block preparedAnchor = -1;
        NSMutableSet<NSString *> *__block preparedPagesSeen =
            [NSMutableSet new];
        bool __block demanded = false;
        int __block remaining = narrowWindow ? 0 : 3;
        const bool rolling = preparedPages > 1;
        const double density = pdf.window.backingScaleFactor;
        auto captured = captureScroll(
            pdf, 180, density,
            ^(int step) {
              if (installedAt) {
                  const double time = CMTimeGetSeconds(
                      CMClockGetTime(CMClockGetHostTimeClock()));
                  if (!demanded && time - installedAt > .4) {
                      demanded = true;
                      [pdf accessibilityHitTest:NSZeroPoint];
                  }
                  return;
              }
              if (singleEvent && step > 0) {
                  // Raster delivery can finish after the single wheel
                  // event.
              } else {
                  if (step == 0) {
                      if (singleEvent)
                          [NSNotificationCenter.defaultCenter
                              postNotificationName:
                                  NSScrollViewWillStartLiveScrollNotification
                                            object:scroll];
                  }
                  CGEventRef wheel = CGEventCreateScrollWheelEvent(
                      nullptr, kCGScrollEventUnitPixel, lateralDelta ? 2 : 1,
                      delta, lateralDelta);
                  [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
                  CFRelease(wheel);
              }
              bool complete = previewSurface(pdf).displayedPageCount > 0;
              for (CALayer *layer in previewSurface(pdf).layer.sublayers) {
                  complete &= layer.contents != nil;
                  if (layer.contents && layer.name)
                      [preparedPagesSeen addObject:layer.name];
              }
              if (complete &&
                  (!rolling ||
                   tab->view()->captureState().anchor.page != page) &&
                  preparedPagesSeen.count >= NSUInteger(preparedPages) &&
                  remaining-- == 0) {
                  installedAt = CMTimeGetSeconds(
                      CMClockGetTime(CMClockGetHostTimeClock()));
                  if (!previewSurface(pdf).hidden) {
                      preparedAnchor = tab->view()->captureState().anchor.page;
                  }
              }
            },
            error, 1.0 / 120.0, rolling ? 30 : 60);
        QVERIFY2(captured, qPrintable(error));
        QVERIFY(installedAt > 0);
        QVERIFY(demanded);
        QTRY_VERIFY(previewSurface(pdf).hidden);
        if (rolling) {
            QVERIFY(preparedAnchor >= 0 && preparedAnchor != page);
            QVERIFY(scroll.contentView.postsBoundsChangedNotifications);
            QCOMPARE(tab->view()->captureState().anchor.page, preparedAnchor);
            QCOMPARE(entry->text(),
                     tab->view()->revision()->pageLabels()[preparedAnchor]);
        }
        std::lock_guard lock(captured->mutex);
        QVERIFY(!captured->frames.empty());
        const QImage &settled = captured->frames.back();
        // The first presentation can still show the preceding wheel
        // event. Use the last frame before the preview hands back to
        // PDFKit.
        const QImage *preview = nullptr;
        for (size_t i = 0; i < captured->times.size(); ++i) {
            const double delay = captured->times[i] - installedAt;
            if (delay >= 0 && delay <= .39) preview = &captured->frames[i];
        }
        QVERIFY(preview);
        // The scrollbars fade independently of the page after the gesture.
        const int edge = std::ceil(
            density * [NSScroller
                          scrollerWidthForControlSize:NSControlSizeRegular
                                        scrollerStyle:scroll.scrollerStyle]);
        const int width = settled.width() - edge;
        const int height = settled.height() - edge;
        // Compare paper interiors, excluding native shadows and gutters.
        std::vector<QRect> paper;
        PreviewHost *host = previewSurface(pdf);
        for (CALayer *layer in host.layer.sublayers) {
            NSRect rect = [pdf convertRect:NSRectFromCGRect(layer.frame)
                                  fromView:host];
            if (!pdf.isFlipped)
                rect.origin.y = NSHeight(pdf.bounds) - NSMaxY(rect);
            const QRect interior =
                QRect(qCeil(rect.origin.x * density) + 3,
                      qCeil(rect.origin.y * density) + 3,
                      qFloor(rect.size.width * density) - 6,
                      qFloor(rect.size.height * density) - 6) &
                QRect(1, 1, width - 2, height - 2);
            if (!interior.isEmpty()) paper.push_back(interior);
        }
        QVERIFY(!paper.empty());
        double pixelError = 0;
        size_t pixelCount = 0;
        // Each native page rounds its backing origin independently.
        // Permit one integer pixel per page, without resampling text.
        for (const QRect &region : paper) {
            double best = std::numeric_limits<double>::infinity();
            for (int dy = -1; dy <= 1; ++dy) {
                for (int dx = -1; dx <= 1; ++dx) {
                    double error = 0;
                    for (int y = region.top(); y <= region.bottom(); ++y) {
                        for (int x = region.left(); x <= region.right(); ++x) {
                            const auto moving = preview->pixel(x, y);
                            const auto stationary =
                                settled.pixel(x + dx, y + dy);
                            error +=
                                std::abs(qRed(moving) - qRed(stationary)) +
                                std::abs(qGreen(moving) - qGreen(stationary)) +
                                std::abs(qBlue(moving) - qBlue(stationary));
                        }
                    }
                    best = std::min(best, error);
                }
            }
            pixelError += best;
            pixelCount += size_t(region.width()) * region.height();
        }
        pixelError /= 3.0 * pixelCount;
        if (pixelError >= 1) {
            const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
            if (!output.isEmpty()) {
                QDir().mkpath(output);
                preview->save(output + "/prepared-preview.png");
                settled.save(output + "/prepared-native.png");
            }
        }
        qInfo() << "Prepared page mode/error" << inverted << pixelError;
        QVERIFY(pixelError < 1);
    }
}

void AdapterTest::selectTextReplacesSelectionInBounds() {
    // PDFKit ignores a press inside the current selection's bounds, and those
    // bounds cover the unselected remainder of a multiline selection's last
    // line. Pressing there must start a new selection, not do nothing.
    QString error;
    QByteArray lines;
    const char *text[] = {"Alpha bravo charlie delta",
                          "Echo foxtrot golf hotel", "India juliet kilo lima"};
    for (int i = 0; i < 3; ++i)
        lines += "BT /F1 18 Tf 60 " + QByteArray::number(430 - 30 * i) +
                 " Td (" + text[i] + ") Tj ET\n";
    auto revision = preparePdfDocumentBytes(fixture(false, 6, lines), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 800);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    activateNativeWindow(&window);
    view->restoreState(
        {{0, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    auto *pdf = native(view.get());
    QTRY_VERIFY(previewSurface(pdf).hidden);
    view->setPointerTool(PointerTool::SelectText);

    PDFPage *page = [pdf.document pageAtIndex:0];
    auto windowPoint = [&](NSPoint pagePoint) {
        return [pdf convertPoint:[pdf convertPoint:pagePoint fromPage:page]
                          toView:nil];
    };
    // A multiline selection from the middle of the first line to the middle of
    // the second one, so its bounds reach past the selected glyphs.
    pdf.currentSelection =
        [pdf.document selectionFromPage:page
                                atPoint:NSMakePoint(200, 434)
                                 toPage:page
                                atPoint:NSMakePoint(200, 404)];
    QVERIFY(pdf.currentSelection);
    const NSString *previous = pdf.currentSelection.string;
    QVERIFY(previous.length);
    const NSRect bounds =
        [pdf convertRect:[pdf.currentSelection boundsForPage:page]
                fromPage:page];
    QVERIFY2(NSHeight(bounds) > 20,
             "the selection has to span more than one line");
    // The unselected part of the ending line, still inside those bounds.
    const NSPoint press = windowPoint(NSMakePoint(230, 404));
    QVERIFY2(NSPointInRect([pdf convertPoint:press fromView:nil], bounds),
             "the press must fall inside the selection's bounds");

    auto mouseEvent = [&](NSEventType type) {
        return
            [NSEvent mouseEventWithType:type
                               location:press
                          modifierFlags:0
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:pdf.window.windowNumber
                                context:nil
                            eventNumber:1
                             clickCount:1
                               pressure:1];
    };
    [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseUp) atStart:NO];
    [NSApp sendEvent:mouseEvent(NSEventTypeLeftMouseDown)];
    QVERIFY2(![previous isEqualToString:pdf.currentSelection.string],
             "a press inside the old selection's bounds must select anew");
    QVERIFY(waitForPreviewHidden(pdf));
}
