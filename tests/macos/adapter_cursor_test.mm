#include "adapter_fixture.h"
#include "adapter_test.h"

using namespace adapter_test;

void AdapterTest::browseCursorOnFirstOpen() {
    QTemporaryDir temp;
    const auto path = temp.filePath("cursor-first-open.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture(false, 6));
    file.close();
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 880, 700);
    // Do not use activateNativeWindow: a second activation can repair the
    // cursor tracking that this test needs to exercise on the first open.
    // Let AppKit process the initial activation in its native event loop.
    QEventLoop startup;
    QTimer::singleShot(0, &startup, [window] {
        [NSApp activateIgnoringOtherApps:YES];
        auto *host =
            (__bridge NSView *)(reinterpret_cast<void *>(window->winId()));
        // Model the disabled cursor rectangles left by the initial native
        // embedding/layout handoff before the window becomes key.
        [host.window disableCursorRects];
        [host.window makeKeyAndOrderFront:nil];
    });
    QTimer::singleShot(500, &startup, &QEventLoop::quit);
    startup.exec();
    QTRY_VERIFY(tab->view()->isReady());
    auto *pdf = native(tab->view());
    QTRY_VERIFY(pdf.window.isKeyWindow);
    QTRY_VERIFY(NSApp.isActive);
    tab->view()->setPointerTool(PointerTool::Browse);
    tab->view()->restoreState(
        {{0, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    QTRY_VERIFY(previewSurface(pdf).hidden);
    QTRY_VERIFY(pdf.window.areCursorRectsEnabled);

    const QPoint savedCursor = QCursor::pos();
    auto restoreCursor = qScopeGuard([&] { QCursor::setPos(savedCursor); });
    auto hover = [&](NSPoint pagePoint) {
        PDFPage *page = [pdf.document pageAtIndex:0];
        const NSPoint point = [pdf convertPoint:[pdf convertPoint:pagePoint
                                                         fromPage:page]
                                         toView:nil];
        const NSPoint screen = [pdf.window convertPointToScreen:point];
        QCursor::setPos(qtPointFromScreenPoint(screen.x, screen.y));
        QTest::qWait(20);
        [pdf.window
            sendEvent:[NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                         location:point
                                    modifierFlags:0
                                        timestamp:NSProcessInfo.processInfo
                                                      .systemUptime
                                     windowNumber:pdf.window.windowNumber
                                          context:nil
                                      eventNumber:1
                                       clickCount:0
                                         pressure:0]];
        QTest::qWait(100);
    };
    hover(NSMakePoint(450, 700));
    QTRY_VERIFY(NSCursor.currentCursor == NSCursor.openHandCursor);
    hover(NSMakePoint(100, 625));
    QTRY_VERIFY(NSCursor.currentCursor == NSCursor.pointingHandCursor);
    hover(NSMakePoint(450, 700));
    QTRY_VERIFY(NSCursor.currentCursor == NSCursor.openHandCursor);

    // Native views can attach after the window is already key on CLI startup.
    // Keep the pointer stationary: no later activation or mouse move should
    // be necessary to initialize its tracking and cursor.
    NSView *host = pdf.superview;
    [pdf removeFromSuperview];
    [host addSubview:pdf positioned:NSWindowBelow relativeTo:nil];
    [NSCursor.arrowCursor set];
    QTest::qWait(100);
    QTRY_VERIFY(NSCursor.currentCursor == NSCursor.openHandCursor);
}

void AdapterTest::browseCursorAfterFill() {
    QTemporaryDir temp;
    const auto path = temp.filePath("cursor-fill.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture(false, 6));
    file.close();
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 880, 700);
    activateNativeWindow(window);
    QTRY_VERIFY(tab->view()->isReady());
    auto *pdf = native(tab->view());
    tab->view()->setPointerTool(PointerTool::Browse);
    tab->view()->restoreState(
        {{0, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    QTRY_VERIFY(previewSurface(pdf).hidden);

    const QPoint savedCursor = QCursor::pos();
    auto restoreCursor = qScopeGuard([&] { QCursor::setPos(savedCursor); });
    auto sendMouse = [&](NSEventType type, NSPoint pagePoint) {
        PDFPage *page = [pdf.document pageAtIndex:0];
        const NSPoint point = [pdf convertPoint:[pdf convertPoint:pagePoint
                                                         fromPage:page]
                                         toView:nil];
        const NSPoint screen = [pdf.window convertPointToScreen:point];
        QCursor::setPos(qtPointFromScreenPoint(screen.x, screen.y));
        [NSApp sendEvent:[NSEvent mouseEventWithType:type
                                            location:point
                                       modifierFlags:0
                                           timestamp:NSProcessInfo.processInfo
                                                         .systemUptime
                                        windowNumber:pdf.window.windowNumber
                                             context:nil
                                         eventNumber:1
                                          clickCount:1
                                            pressure:1]];
        // Check the settled cursor: a direct set can flash the right hand
        // before AppKit replaces it when cursor rectangles are disabled.
        QTest::qWait(100);
    };

    // Exercise the native menu resize action in both directions. The
    // application shell matters: a bare adapter window does not reproduce
    // the disabled cursor rectangles left after the live resize handoff.
    for (int cycle = 0; cycle < 2; ++cycle) {
        const NSRect before = pdf.window.frame;
        [pdf.window performZoom:nil];
        QTRY_VERIFY(!NSEqualRects(before, pdf.window.frame));
        QTRY_VERIFY(!pdf.window.inLiveResize);
        QTRY_VERIFY(pdf.window.areCursorRectsEnabled);
        sendMouse(NSEventTypeMouseMoved, NSMakePoint(450, 700));
        QVERIFY(NSCursor.currentCursor == NSCursor.openHandCursor);
        sendMouse(NSEventTypeLeftMouseDown, NSMakePoint(450, 700));
        QVERIFY(NSCursor.currentCursor == NSCursor.closedHandCursor);
        sendMouse(NSEventTypeLeftMouseUp, NSMakePoint(450, 700));
        QVERIFY(NSCursor.currentCursor == NSCursor.openHandCursor);
        sendMouse(NSEventTypeMouseMoved, NSMakePoint(100, 625));
        QVERIFY(NSCursor.currentCursor == NSCursor.pointingHandCursor);
    }

    tab->view()->setPointerTool(PointerTool::SelectText);
    PDFPage *page = [pdf.document pageAtIndex:0];
    const NSRect letter = [page characterBoundsAtIndex:0];
    sendMouse(NSEventTypeMouseMoved,
              NSMakePoint(NSMidX(letter), NSMidY(letter)));
    QVERIFY(NSCursor.currentCursor == NSCursor.IBeamCursor);
}

void AdapterTest::selectTextCursorAfterScroll_data() {
    QTest::addColumn<double>("scale");
    QTest::newRow("actual-size") << 1.0;
    QTest::newRow("zoomed") << 1.5;
}

void AdapterTest::selectTextCursorAfterScroll() {
    QFETCH(double, scale);
    QString error;
    auto revision = preparePdfDocumentBytes(fixture(false, 6), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 700);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    activateNativeWindow(&window);
    view->restoreState(
        {{0, {0, 0}}, {ZoomMode::Manual, scale}, AppearanceMode::Normal});
    auto *pdf = native(view.get());
    QTRY_VERIFY(previewSurface(pdf).hidden);
    view->setPointerTool(PointerTool::SelectText);

    const QPoint savedCursor = QCursor::pos();
    auto restoreCursor = qScopeGuard([&] { QCursor::setPos(savedCursor); });
    auto event = [&](NSEventType type, NSPoint point) {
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
    auto hover = [&](NSPoint point) {
        const NSPoint screen = [pdf.window convertPointToScreen:point];
        QCursor::setPos(qtPointFromScreenPoint(screen.x, screen.y));
        QTest::qWait(20);
        [pdf.window sendEvent:event(NSEventTypeMouseMoved, point)];
        QTest::qWait(30);
    };
    PDFPage *page = [pdf.document pageAtIndex:0];
    const NSRect letter = [page characterBoundsAtIndex:0];
    const NSPoint original =
        [pdf convertPoint:[pdf convertPoint:NSMakePoint(NSMidX(letter),
                                                        NSMidY(letter))
                                   fromPage:page]
                   toView:nil];
    hover(original);
    QVERIFY(NSCursor.currentCursor == NSCursor.IBeamCursor);
    // PDFKit can track a selection in a nested mouseDown event loop.
    [NSApp postEvent:event(NSEventTypeLeftMouseUp, original) atStart:YES];
    [NSApp sendEvent:event(NSEventTypeLeftMouseDown, original)];

    NSScrollView *surface = scrollSurface(pdf);
    NSView *document = surface.documentView;
    const NSPoint documentPoint = [document convertPoint:original fromView:nil];
    const double initialOffset = surface.contentView.bounds.origin.y;
    for (int delta : {-60, 60}) {
        const NSPoint screen = [pdf.window convertPointToScreen:original];
        CGEventRef wheel = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, delta);
        CGEventSetLocation(wheel, NSPointToCGPoint(screen));
        [surface scrollWheel:[NSEvent eventWithCGEvent:wheel]];
        CFRelease(wheel);
        QTest::qWait(300);
        QVERIFY(!previewSurface(pdf).hidden);
        const NSPoint displayed = [document convertPoint:documentPoint
                                                  toView:nil];
        if (delta < 0) {
            QVERIFY(std::abs(displayed.y - original.y) > 30);
            QVERIFY2(NSCursor.currentCursor != NSCursor.IBeamCursor,
                     "scrolling must refresh the stationary pointer's cursor");
            hover(original);
            QVERIFY2(NSCursor.currentCursor != NSCursor.IBeamCursor,
                     "the old text position must lose the I-beam");
        }
        hover(displayed);
        QVERIFY2(
            NSCursor.currentCursor == NSCursor.IBeamCursor,
            "the I-beam must follow the displayed text in both directions");
    }
    QVERIFY(std::abs(surface.contentView.bounds.origin.y - initialOffset) < 1);
}

void AdapterTest::browseLinkCursor() {
    // Browse hovers with an open hand, a pointing hand over a link, and
    // grabs the page only while panning. Form fields are not links.
    QString error;
    auto revision = preparePdfDocumentBytes(fixture(false, 6), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 700);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    view->restoreState(
        {{0, {0.1, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    auto *pdf = native(view.get());
    QVERIFY(pdf);
    QVERIFY(pdf.window.acceptsMouseMovedEvents);
    QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 3000);
    activateNativeWindow(&window);
    view->setPointerTool(PointerTool::Browse);

    PDFPage *page = [pdf.document pageAtIndex:0];
    auto hoverPoint = [&](NSPoint pagePoint) {
        return [pdf convertPoint:[pdf convertPoint:pagePoint fromPage:page]
                          toView:nil];
    };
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
    // Keep the physical pointer on the event location: the cursor is
    // re-tested from it, because PDFKit's own hit test describes the frozen
    // viewport rather than the preview drawn over it.
    auto sendMouse = [&](NSEventType type, NSPoint point) {
        const NSPoint screen = [pdf.window convertPointToScreen:point];
        QCursor::setPos(qtPointFromScreenPoint(screen.x, screen.y));
        QTest::qWait(20);
        [pdf.window sendEvent:mouseEvent(type, point)];
    };
    // Synthetic mouse events are routed through the tracking view, so put
    // the physical pointer inside the pane first, and restore it on exit.
    const NSPoint paneCenter =
        [pdf convertPoint:NSMakePoint(NSMidX(pdf.visibleRect),
                                      NSMidY(pdf.visibleRect))
                   toView:nil];
    const QPoint savedCursor = QCursor::pos();
    auto restoreCursor = qScopeGuard([&] { QCursor::setPos(savedCursor); });
    const NSPoint centerScreen = [pdf.window convertPointToScreen:paneCenter];
    QCursor::setPos(qtPointFromScreenPoint(centerScreen.x, centerScreen.y));
    QTest::qWait(50);

    // /Dest link, then the read-only form widget, then bare paper.
    const NSPoint link = hoverPoint(NSMakePoint(100, 625));
    sendMouse(NSEventTypeMouseMoved, link);
    QVERIFY2(NSCursor.currentCursor == NSCursor.pointingHandCursor,
             "a link must show the pointing hand");
    sendMouse(NSEventTypeMouseMoved, hoverPoint(NSMakePoint(100, 525)));
    QVERIFY2(NSCursor.currentCursor == NSCursor.openHandCursor,
             "a form field must not show the pointing hand");
    sendMouse(NSEventTypeMouseMoved, hoverPoint(NSMakePoint(450, 300)));
    QVERIFY2(NSCursor.currentCursor == NSCursor.openHandCursor,
             "bare paper must not show the pointing hand");

    // A delayed preview handoff must not reclaim the cursor after leaving
    // the PDF pane, even if the last delivered move was over a link.
    const NSRect frame = pdf.window.frame;
    QCursor::setPos(qtPointFromScreenPoint(NSMidX(frame), NSMaxY(frame) - 10));
    QTest::qWait(30);
    [NSCursor.arrowCursor set];
    [pdf refreshHoverArea];
    QVERIFY2(NSCursor.currentCursor == NSCursor.arrowCursor,
             "a viewport refresh outside the pane must preserve the arrow");
    sendMouse(NSEventTypeMouseMoved, link);
    QVERIFY(NSCursor.currentCursor == NSCursor.pointingHandCursor);

    // No intermediate mouse-move is required to retest the release point.
    const NSPoint paper = hoverPoint(NSMakePoint(450, 300));
    sendMouse(NSEventTypeLeftMouseDown, paper);
    sendMouse(NSEventTypeLeftMouseUp, paper);
    QVERIFY2(NSCursor.currentCursor == NSCursor.openHandCursor,
             "releasing on paper must clear a stale link cursor");

    // Pressing anywhere in Browse mode grabs the page.
    sendMouse(NSEventTypeMouseMoved, link);
    sendMouse(NSEventTypeLeftMouseDown, link);
    QVERIFY2(NSCursor.currentCursor == NSCursor.closedHandCursor,
             "a pan press on a link must grab the page");
    sendMouse(NSEventTypeLeftMouseUp, link);
    QVERIFY2(NSCursor.currentCursor == NSCursor.pointingHandCursor,
             "the link must reopen the finger after the press");

    // Hovering straight after a scroll, with previews still on screen, is
    // the everyday case: the native viewport is frozen elsewhere and the
    // link is where the preview draws it.
    for (int i = 0; i < 3; ++i) {
        CGEventRef step = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -40);
        CGEventSetLocation(step, NSPointToCGPoint([pdf.window
                                     convertPointToScreen:paneCenter]));
        [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:step]];
        CFRelease(step);
        QTest::qWait(15);
    }
    QTest::qWait(300);
    QVERIFY(!previewSurface(pdf).hidden);
    // The link has travelled up with the page, so the old position must
    // lose the finger and wherever the page draws it must gain one.
    sendMouse(NSEventTypeMouseMoved, link);
    QVERIFY2(NSCursor.currentCursor == NSCursor.openHandCursor,
             "the finger must follow the page, not stay behind");
    auto sweepLink = [&]() -> int {
        for (int y = 20; y <= 650; y += 10) {
            sendMouse(NSEventTypeMouseMoved, NSMakePoint(link.x, y));
            if (NSCursor.currentCursor == NSCursor.pointingHandCursor) return y;
        }
        return -1;
    };
    const int beforePan = sweepLink();
    QVERIFY2(beforePan >= 0,
             "a link must show the pointing hand while previews are up, "
             "without touching the page first");

    // A Browse pan moves the page under the pointer by the drag distance,
    // so the link region has to travel with it.
    NSClipView *clip = scrollSurface(pdf).contentView;
    const NSRect bounds = clip.bounds;
    const NSPoint from =
        [clip convertPoint:NSMakePoint(NSMidX(bounds), NSMidY(bounds))
                    toView:nil];
    const NSPoint to = NSMakePoint(from.x, from.y - 60);
    sendMouse(NSEventTypeLeftMouseDown, from);
    sendMouse(NSEventTypeLeftMouseDragged, to);
    sendMouse(NSEventTypeLeftMouseUp, to);
    QVERIFY(!previewSurface(pdf).hidden);
    const int afterPan = sweepLink();
    QVERIFY2(afterPan >= 0, "the link must keep its finger after a pan");
    // The page follows the hand: dragging down in window coordinates
    // moves the visible link down by the same distance.
    QVERIFY2(std::abs((afterPan - beforePan) + 60) <= 2,
             qPrintable(QString("Link region moved %1 points for a 60 "
                                "point pan")
                            .arg(afterPan - beforePan)));

    view->focusDocument();
    sendKey(pdf, @"\uF701", @"\uF701", 125, 0);
    const int afterKey = sweepLink();
    QVERIFY2(afterKey >= 0 && std::abs(afterKey - afterPan - 40) <= 2,
             "Down must move the visible link and its hover region up 40 "
             "points");

    // A wheel scroll moves the page under a stationary pointer too.
    const auto anchorBefore = view->captureState().anchor;
    CGEventRef wheel = CGEventCreateScrollWheelEvent(
        nullptr, kCGScrollEventUnitPixel, 1, -600);
    CGEventSetLocation(
        wheel, NSPointToCGPoint([pdf.window convertPointToScreen:link]));
    [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:wheel]];
    CFRelease(wheel);
    QTRY_VERIFY_WITH_TIMEOUT(std::abs(view->captureState().anchor.position.y() -
                                      anchorBefore.position.y()) > .1,
                             3000);
    QTRY_VERIFY_WITH_TIMEOUT(NSCursor.currentCursor == NSCursor.openHandCursor,
                             3000);
}

void AdapterTest::browseLinkCursorZoomed() {
    // Zoomed in, the page is wider than the pane, so the link lives at the
    // far edge and only a horizontal pan brings it into view. Its hit area
    // has to travel with the page.
    QString error;
    auto revision = preparePdfDocumentBytes(fixture(false, 6), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 700);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    view->restoreState(
        {{0, {0, .1}}, {ZoomMode::Manual, 3}, AppearanceMode::Normal});
    auto *pdf = native(view.get());
    QVERIFY(pdf);
    QTRY_VERIFY(std::abs(pdf.scaleFactor - 3) < .01);
    QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 3000);
    activateNativeWindow(&window);
    view->setPointerTool(PointerTool::Browse);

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
    const QPoint savedCursor = QCursor::pos();
    auto restoreCursor = qScopeGuard([&] { QCursor::setPos(savedCursor); });
    auto sendMouse = [&](NSEventType type, NSPoint point) {
        const NSPoint screen = [pdf.window convertPointToScreen:point];
        QCursor::setPos(qtPointFromScreenPoint(screen.x, screen.y));
        QTest::qWait(20);
        [pdf.window sendEvent:mouseEvent(type, point)];
    };
    auto isFinger = [&] {
        return NSCursor.currentCursor == NSCursor.pointingHandCursor;
    };
    // The link sits near the left edge of the zoomed page, a quarter of the
    // way down it.
    int linkY = -1, linkX = -1;
    for (int y = 40; y < 620 && linkY < 0; y += 10) {
        sendMouse(NSEventTypeMouseMoved, NSMakePoint(200, y));
        if (isFinger()) linkY = y;
    }
    QVERIFY2(linkY >= 0, "the link must be hoverable at this zoom");
    for (int x = 20; x < 820; x += 10) {
        sendMouse(NSEventTypeMouseMoved, NSMakePoint(x, linkY));
        if (isFinger()) {
            linkX = x;
            break;
        }
    }
    QVERIFY2(linkX >= 0, "the link must span horizontally");

    // Drag left by 120 points: the page follows the pointer, so the link
    // moves left by the same amount.
    const NSPoint from = NSMakePoint(500, linkY);
    const NSPoint to = NSMakePoint(380, linkY);
    sendMouse(NSEventTypeLeftMouseDown, from);
    sendMouse(NSEventTypeLeftMouseDragged, to);
    sendMouse(NSEventTypeLeftMouseUp, to);
    QVERIFY(!previewSurface(pdf).hidden);
    int pannedX = -1;
    for (int x = 20; x < 820; x += 10) {
        sendMouse(NSEventTypeMouseMoved, NSMakePoint(x, linkY));
        if (isFinger()) {
            pannedX = x;
            break;
        }
    }
    QVERIFY2(pannedX >= 0, "the link must keep its finger after a pan");
    QVERIFY2(std::abs((linkX - pannedX) - 120) <= 2,
             qPrintable(QString("Link region moved %1 points for a 120 "
                                "point horizontal pan")
                            .arg(linkX - pannedX)));
}

void AdapterTest::browsePanAfterZoom() {
    // Panning must follow the pointer from the first event, even at a zoom
    // where every page needs a sharp crop. Crops are snapped in page space,
    // so a short pan reuses one instead of rendering per event.
    QString error;
    auto revision = preparePdfDocumentBytes(fixture(false, 6), 1, error);
    QVERIFY2(revision, qPrintable(error));
    QWidget window;
    resizeTestWindow(&window, 880, 700);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    showTestWindow(&window);
    QTRY_VERIFY(view->isReady());
    view->restoreState(
        {{0, {0, .3}}, {ZoomMode::Manual, 6.0}, AppearanceMode::Normal});
    auto *pdf = native(view.get());
    QVERIFY(pdf);
    QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 3000);
    NSScrollView *overlay = scrollSurface(pdf);
    QVERIFY(overlay);
    PreviewHost *surface = previewSurface(pdf);
    activateNativeWindow(&window);
    const NSPoint at = [overlay convertPoint:NSMakePoint(100, 100) toView:nil];
    CGEventRef wheel =
        CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitPixel, 1, -40);
    CGEventSetLocation(wheel,
                       NSPointToCGPoint([pdf.window convertPointToScreen:at]));
    [overlay scrollWheel:[NSEvent eventWithCGEvent:wheel]];
    CFRelease(wheel);
    QTRY_VERIFY_WITH_TIMEOUT(!surface.hidden, 3000);
    QTest::qWait(200);

    view->setPointerTool(PointerTool::Browse);
    // An open hand while hovering; the grabbing hand only for the pan.
    QVERIFY2([pdf browseCursor] == NSCursor.openHandCursor,
             "Browse must hover with an open hand");
    NSClipView *clip = overlay.contentView;
    const NSRect before = clip.bounds;
    const NSPoint start =
        [clip convertPoint:NSMakePoint(NSMidX(before), NSMidY(before))
                    toView:nil];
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
    const QPoint savedCursor = QCursor::pos();
    auto restoreCursor = qScopeGuard([&] { QCursor::setPos(savedCursor); });
    const NSPoint screenPoint = [pdf.window convertPointToScreen:start];
    QCursor::setPos(qtPointFromScreenPoint(screenPoint.x, screenPoint.y));
    QTest::qWait(50);
    [pdf.window sendEvent:mouseEvent(NSEventTypeMouseMoved, start)];
    const auto anchorBefore = view->captureState().anchor;
    const NSUInteger cropsBefore = surface.renderedCrops;
    [pdf.window sendEvent:mouseEvent(NSEventTypeLeftMouseDown, start)];
    QVERIFY2([pdf browseCursor] == NSCursor.closedHandCursor,
             "a pan press must grab the page");

    // Eight steps of 20 points: less than two crop cells of travel.
    for (int i = 1; i <= 8; ++i) {
        const NSPoint to = NSMakePoint(start.x, start.y - 20 * i);
        [pdf.window sendEvent:mouseEvent(NSEventTypeLeftMouseDragged, to)];
        const double moved =
            byRound(clip.bounds.origin.y - (before.origin.y - 20 * i));
        QVERIFY2(moved <= 1,
                 qPrintable(
                     QString("Drag %1 lagged by %2 points").arg(i).arg(moved)));
        QVERIFY2(
            !surface.hidden,
            qPrintable(QString("Drag %1 fell back to a demand sync").arg(i)));
        QTest::qWait(16);
    }
    [pdf.window sendEvent:mouseEvent(NSEventTypeLeftMouseUp,
                                     NSMakePoint(start.x, start.y - 8 * 20))];
    QVERIFY2([pdf browseCursor] == NSCursor.openHandCursor,
             "releasing the pan must reopen the hand");
    const double panned = byRound(before.origin.y - clip.bounds.origin.y);
    QCOMPARE(panned, 160.0);
    const NSUInteger crops = surface.renderedCrops - cropsBefore;
    QVERIFY2(
        crops <= 2,
        qPrintable(QString("%1 crops rendered for a 160pt pan").arg(crops)));
    // The logical offset followed the pan, so the handoff agrees: 160
    // points of travel is 160 / 4800 of the page at this zoom.
    const auto anchorAfter = view->captureState().anchor;
    QCOMPARE(anchorAfter.page, anchorBefore.page);
    QVERIFY2(std::abs((anchorBefore.position.y() - anchorAfter.position.y()) -
                      160.0 / 4800.0) < .002,
             qPrintable(QString("anchor moved %1")
                            .arg(anchorBefore.position.y() -
                                 anchorAfter.position.y())));
}

void AdapterTest::keyboard() {
    QTemporaryDir temp;
    const QString path = temp.filePath("keys.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture());
    file.close();

    auto &controller = *application_;
    MainWindow &window = *controller.createWindow();
    showTestWindow(&window);
    window.activateWindow();
    window.raise();
    QVERIFY(window.openFile(path));
    auto *view = window.findChild<PdfView *>();
    QVERIFY(view);
    QTRY_VERIFY(view->isReady());

    activateNativeWindow(&window);
    QTRY_VERIFY(window.isActiveWindow());
    PDFView *pdf = native(view);
    QVERIFY(pdf);
    view->focusDocument();
    pdf.currentSelection =
        [[pdf.document pageAtIndex:0] selectionForRange:NSMakeRange(0, 7)];
    [[NSPasteboard generalPasteboard] clearContents];

    auto key = [&](NSString *text, unsigned short code) {
        NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                          location:NSZeroPoint
                                     modifierFlags:NSEventModifierFlagCommand
                                         timestamp:0
                                      windowNumber:pdf.window.windowNumber
                                           context:nil
                                        characters:text
                       charactersIgnoringModifiers:text
                                         isARepeat:NO
                                           keyCode:code];
        [NSApp sendEvent:event];
    };

    key(@"c", 8);
    QTRY_COMPARE(QString::fromNSString([[NSPasteboard generalPasteboard]
                     stringForType:NSPasteboardTypeString]),
                 QString("Adapter"));
    view->setScaleFactor(1.5);
    QTRY_COMPARE(view->scaleFactor(), 1.5);

    key(@"0", 29);
    QTRY_COMPARE(view->scaleFactor(), 1.0);

    // Default page keys move the overlay by one step, a viewport page, or to
    // the document edges.
    NSScrollView *overlay = scrollSurface(pdf);
    QVERIFY(overlay);
    auto offset = [&] { return overlay.contentView.bounds.origin.y; };
    view->restoreState(
        {{0, {}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    QTRY_VERIFY(std::abs(offset()) < 100);
    const double top = offset();
    sendKey(pdf, @" ", @" ", 125, 0);
    QCOMPARE(offset(), top + 40);
    sendKey(pdf, @" ", @" ", 126, 0);
    QVERIFY(offset() <= top + 1);
    sendKey(pdf, @" ", @" ", 121, 0);
    const double paged = offset();
    QVERIFY(paged > top + 40);
    sendKey(pdf, @" ", @" ", 116, 0);
    QVERIFY(offset() <= top + 1);
    sendKey(pdf, @" ", @" ", 49, 0);
    QCOMPARE(offset(), paged);
    sendKey(pdf, @" ", @" ", 49, NSEventModifierFlagShift);
    QVERIFY(offset() <= top + 1);
    sendKey(pdf, @" ", @" ", 119, 0);
    QVERIFY(offset() > top + 40);
    sendKey(pdf, @" ", @" ", 115, 0);
    QVERIFY(offset() <= top + 1);
    const double home = offset();

    // A replaced table consumes unbound page keys instead of letting PDFKit
    // interpret them, while unrelated chords still reach AppKit.
    view->setDocumentKeyBindings(
        {{Qt::Key_F5, Qt::KeyboardModifiers{}, DocumentCommand::ScrollDown}});
    sendKey(pdf, @" ", @" ", 125, 0);
    QCOMPARE(offset(), home);
    sendKey(pdf, @" ", @" ", 124, 0);
    QCOMPARE(offset(), home);
    sendKey(pdf, @" ", @" ", 96, 0);
    QCOMPARE(offset(), home + 40);
    pdf.currentSelection =
        [[pdf.document pageAtIndex:0] selectionForRange:NSMakeRange(0, 7)];
    [[NSPasteboard generalPasteboard] clearContents];
    sendKey(pdf, @"c", @"c", 8, NSEventModifierFlagCommand);
    QTRY_COMPARE(QString::fromNSString([[NSPasteboard generalPasteboard]
                     stringForType:NSPasteboardTypeString]),
                 QString("Adapter"));

    auto *page = window.findChild<QLineEdit *>("pageEntry");
    page->setFocus();
    QTRY_VERIFY(page->hasFocus());
    clickLink(pdf, 0);
    QTRY_VERIFY(!page->hasFocus());
    QTRY_COMPARE(page->text(), QString("21"));
}

void AdapterTest::middleClickOutline() {
    QTemporaryDir temp;
    const auto path = temp.filePath("outline.pdf");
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
    if (!tab->sidebarVisible()) tab->toggleSidebar();
    auto *tree = tab->findChild<QTreeView *>();
    auto *search = tab->findChild<QLineEdit *>();
    QVERIFY(tree);
    QVERIFY(search);
    search->setText("last");
    QTRY_COMPARE(tree->model()->rowCount(), 1);
    const auto index = tree->model()->index(0, 0);
    const auto selection = tree->currentIndex();
    const auto departure = tab->captureState();
    const auto count = window->tabs().size();
    const auto point = tree->visualRect(index).center();
    QVERIFY(tree->viewport()->rect().contains(point));

    // Releasing over empty space cancels the click.
    const QPoint empty(tree->viewport()->width() / 2,
                       tree->viewport()->height() - 2);
    QVERIFY(!tree->indexAt(empty).isValid());
    QTest::mousePress(tree->viewport(), Qt::MiddleButton, {}, point);
    QTest::mouseRelease(tree->viewport(), Qt::MiddleButton, {}, empty);
    QCOMPARE(window->tabs().size(), count);
    QTest::mouseClick(tree->viewport(), Qt::MiddleButton, {}, empty);
    QCOMPARE(window->tabs().size(), count);

    QTest::mouseClick(tree->viewport(), Qt::MiddleButton, {}, point);
    QTRY_COMPARE(window->tabs().size(), count + 1);
    auto *opened = window->activeTab();
    QVERIFY(opened != tab);
    QCOMPARE(opened->document(), tab->document());
    QTRY_VERIFY(opened->view()->isReady());
    QTRY_COMPARE(opened->view()->currentPage(), 4);
    QCOMPARE(tab->captureState().anchor.page, departure.anchor.page);
    QCOMPARE(tree->currentIndex(), selection);
}
