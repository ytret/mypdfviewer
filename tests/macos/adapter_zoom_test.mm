#include "adapter_fixture.h"
#include "adapter_test.h"
#include "platform/macos/rendering/page_raster.h"
#include "platform/macos/rendering/resize_preview.h"
#include "platform/macos/view/pdf_support.h"
#include "platform/macos/view/read_only_pdf_view.h"

#include <algorithm>
#include <cmath>
#include <ctime>
#include <vector>

#import <objc/runtime.h>

using namespace adapter_test;

namespace {
char pinchPhaseKey;
char pinchMagnificationKey;

// A trackpad pinch cannot be posted: NSApplication rebuilds queued events from
// their CGEvent, and a kCGEventGesture CGEvent converts back to
// NSEventTypeGesture with no magnification. AppKit exposes no public
// constructor for NSEventTypeMagnify, so swap in a subclass of the concrete
// mouse event instead. Window, location, and timestamp stay native; only the
// fields the zoom router reads are overridden. Delivery through NSApplication
// runs the same local monitor that receives real pinch input.
Class syntheticPinchClass() {
    static Class result = nil;
    static dispatch_once_t once;

    dispatch_once(&once, ^{
      NSEvent *probe = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                          location:NSZeroPoint
                                     modifierFlags:0
                                         timestamp:0
                                      windowNumber:0
                                           context:nil
                                       eventNumber:0
                                        clickCount:0
                                          pressure:0];
      result = objc_allocateClassPair(object_getClass(probe),
                                      "SyntheticMagnifyEvent", 0);
      class_addMethod(result, @selector(type),
                      imp_implementationWithBlock(
                          ^NSEventType(id) { return NSEventTypeMagnify; }),
                      "Q@:");
      class_addMethod(result, @selector(phase),
                      imp_implementationWithBlock(^NSEventPhase(id event) {
                        return NSEventPhase([objc_getAssociatedObject(
                            event, &pinchPhaseKey) unsignedIntegerValue]);
                      }),
                      "Q@:");
      class_addMethod(result, @selector(magnification),
                      imp_implementationWithBlock(^double(id event) {
                        return [objc_getAssociatedObject(
                            event, &pinchMagnificationKey) doubleValue];
                      }),
                      "d@:");
      objc_registerClassPair(result);
    });

    return result;
}

void sendPinch(PDFView *pdf, NSPoint windowPoint, double magnification,
               NSEventPhase phase) {
    NSEvent *event =
        [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                           location:windowPoint
                      modifierFlags:0
                          timestamp:NSProcessInfo.processInfo.systemUptime
                       windowNumber:pdf.window.windowNumber
                            context:nil
                        eventNumber:0
                         clickCount:0
                           pressure:0];
    object_setClass(event, syntheticPinchClass());
    objc_setAssociatedObject(event, &pinchPhaseKey, @(phase),
                             OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(event, &pinchMagnificationKey, @(magnification),
                             OBJC_ASSOCIATION_RETAIN);
    [NSApp sendEvent:event];
}

double hostSeconds() {
    return CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()));
}

ResizePreview *composedZoomCover(PDFView *pdf) {
    for (NSView *view in pdf.superview.subviews)
        if ([view isKindOfClass:ResizePreview.class])
            return (ResizePreview *)view;

    return nil;
}

double percentile(const std::vector<double> &sorted, double fraction) {
    if (sorted.empty()) return 0;

    return sorted[std::min(sorted.size() - 1,
                           size_t(fraction * (sorted.size() - 1)))];
}

// A document whose pages carry enough annotations to make PDFKit's scale-change
// annotation pass visible. The page count stays small so the fixture parses
// quickly; the regression is the per-annotation visiblePages scan, not timing.
QByteArray annotationFixture(int pages, int annotationsPerPage) {
    const int firstPage = 3;
    const int contentsId = firstPage + pages;
    const int firstAnnotation = contentsId + 1;
    QList<QByteArray> objects;
    QByteArray kids;

    for (int i = 0; i < pages; ++i) {
        if (i) kids += ' ';
        kids += QByteArray::number(firstPage + i) + " 0 R";
    }
    objects.append("<< /Type /Catalog /Pages 2 0 R >>");
    objects.append("<< /Type /Pages /Count " + QByteArray::number(pages) +
                   " /Kids [" + kids + "] >>");

    for (int i = 0; i < pages; ++i) {
        QByteArray annots;

        for (int j = 0; j < annotationsPerPage; ++j) {
            if (j) annots += ' ';
            annots += QByteArray::number(firstAnnotation +
                                         i * annotationsPerPage + j) +
                      " 0 R";
        }
        QByteArray page = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 "
                          "800] /Contents " +
                          QByteArray::number(contentsId) + " 0 R";

        if (annotationsPerPage) page += " /Annots [" + annots + "]";
        page += " >>";
        objects.append(page);
    }
    objects.append("<< /Length 0 >>\nstream\nendstream");

    for (int i = 0; i < pages; ++i) {
        const int destination = firstPage + (i + 1) % pages;

        for (int j = 0; j < annotationsPerPage; ++j) {
            const int x = 20 + (j % 18) * 30;
            const int y = 40 + ((j / 18) % 24) * 28;
            objects.append("<< /Type /Annot /Subtype /Link /Rect [" +
                           QByteArray::number(x) + ' ' + QByteArray::number(y) +
                           ' ' + QByteArray::number(x + 24) + ' ' +
                           QByteArray::number(y + 12) +
                           "] /Border [0 0 0] /Dest [" +
                           QByteArray::number(destination) + " 0 R /Fit] >>");
        }
    }

    QByteArray pdf = "%PDF-1.7\n";
    QList<int> offsets{0};

    for (int i = 0; i < objects.size(); ++i) {
        offsets.append(pdf.size());
        pdf +=
            QByteArray::number(i + 1) + " 0 obj\n" + objects[i] + "\nendobj\n";
    }
    const int xref = pdf.size();

    pdf += "xref\n0 " + QByteArray::number(objects.size() + 1) +
           "\n0000000000 65535 f \n";

    for (int i = 1; i < offsets.size(); ++i)
        pdf += QByteArray::number(offsets[i]).rightJustified(10, '0') +
               " 00000 n \n";
    pdf += "trailer\n<< /Size " + QByteArray::number(objects.size() + 1) +
           " /Root 1 0 R >>\nstartxref\n" + QByteArray::number(xref) +
           "\n%%EOF\n";

    return pdf;
}
} // namespace

void AdapterTest::commandWheelZoom_data() {
    QTest::addColumn<bool>("precise");
    QTest::addColumn<bool>("inverted");
    QTest::addColumn<int>("direction");
    QTest::addColumn<double>("scale");

    for (double scale : {.72, 1.77})
        for (bool precise : {false, true})
            for (bool inverted : {false, true})
                for (int direction : {-1, 1})
                    QTest::newRow(
                        qPrintable(QString("%1-%2-%3-%4")
                                       .arg(precise ? "pixels" : "lines")
                                       .arg(inverted ? "inverted" : "normal")
                                       .arg(direction > 0 ? "in" : "out")
                                       .arg(scale)))
                        << precise << inverted << direction << scale;
}

void AdapterTest::commandWheelZoom() {
    QFETCH(bool, precise);
    QFETCH(bool, inverted);
    QFETCH(int, direction);
    QFETCH(double, scale);
    QTemporaryDir temp;
    QString path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) {
        path = temp.filePath("command-wheel.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        QByteArray text;
        for (int y = 40; y < 780; y += 40)
            text += "BT /F1 18 Tf 50 " + QByteArray::number(y) +
                    " Td (Wheel zoom preview text) Tj ET\n";
        file.write(fixture(false, 40, text));
    }

    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 950, 850);
    activateNativeWindow(window);
    tab->setAppearance(inverted ? AppearanceMode::Inverted
                                : AppearanceMode::Normal);
    const int page = tab->view()->pageCount() > 8350 ? 8344 : 10;
    QVERIFY(
        tab->navigate({{page, {0, .25}}, ZoomState{ZoomMode::Manual, scale}}));
    PDFView *pdf = native(tab->view());
    QVERIFY(waitForPreviewHidden(pdf));
    NSScrollView *overlay = scrollSurface(pdf);
    CGEventRef ordinary =
        CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitPixel, 1, -30);
    auto scroll = [&] {
        [overlay scrollWheel:[NSEvent eventWithCGEvent:ordinary]];
        QCoreApplication::processEvents();
    };
    auto releaseWheel = qScopeGuard([&] { CFRelease(ordinary); });
    const auto initialOrigin = overlay.contentView.bounds.origin;
    scroll();
    QTRY_VERIFY(
        !NSEqualPoints(initialOrigin, overlay.contentView.bounds.origin));
    auto stopped = overlay.contentView.bounds.origin;
    const double initialScale = pdf.scaleFactor;
    const NSPoint point = [pdf convertPoint:NSMakePoint(250, 300) toView:nil];
    auto commandWheel = [&] {
        // Start with a window-bound mouse event, then convert its CGEvent
        // to a wheel packet. AppKit's mouse constructor rejects scroll
        // types.
        NSEvent *event =
            [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                               location:point
                          modifierFlags:NSEventModifierFlagCommand
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:pdf.window.windowNumber
                                context:nil
                            eventNumber:1
                             clickCount:0
                               pressure:0];
        CGEventRef cg = event.CGEvent;
        CGEventSetType(cg, kCGEventScrollWheel);
        CGEventSetIntegerValueField(cg, kCGScrollWheelEventIsContinuous,
                                    precise);
        CGEventSetIntegerValueField(cg, kCGScrollWheelEventDeltaAxis1,
                                    direction * 10);
        CGEventSetDoubleValueField(cg, kCGScrollWheelEventFixedPtDeltaAxis1,
                                   direction * 10);
        CGEventSetIntegerValueField(cg, kCGScrollWheelEventPointDeltaAxis1,
                                    direction * 400);
        event = [NSEvent eventWithCGEvent:cg];
        QCOMPARE(event.windowNumber, pdf.window.windowNumber);
        QCOMPARE(bool(event.hasPreciseScrollingDeltas), precise);
        QVERIFY(direction * event.scrollingDeltaY > 0);
        [NSApp postEvent:event atStart:NO];
        QCoreApplication::processEvents();
    };
    NSView *zoomPreview = nil;

    for (int step = 0; step < 2; ++step) {
        commandWheel();
        // The takeover position is sampled after dispatch; an earlier
        // animated wheel step may finish before Command reaches the router.
        if (step == 0) stopped = overlay.contentView.bounds.origin;
        QTest::qWait(25);
        scroll(); // Residual wheel events without Command must be ignored.
        QCOMPARE(pdf.scaleFactor, initialScale);
        QVERIFY(NSEqualPoints(stopped, overlay.contentView.bounds.origin));
        NSView *current = nil;
        for (NSView *child in pdf.superview.subviews)
            if ([NSStringFromClass(child.class) isEqual:@"ResizePreview"])
                current = child;
        QVERIFY(current);
        if (zoomPreview) QVERIFY(current == zoomPreview);
        zoomPreview = current;
    }

    [overlay.contentView scrollToPoint:NSMakePoint(stopped.x, stopped.y + 8)];
    QVERIFY(NSEqualPoints(stopped, overlay.contentView.bounds.origin));
    QTRY_VERIFY(direction * (pdf.scaleFactor - initialScale) > 0);

    // Layout completion must keep the composed zoom visible until either
    // sibling page rasters or native tiles are ready.
    if (!previewSurface(pdf).hidden) {
        bool covered = false;
        for (NSView *child in pdf.superview.subviews)
            covered |=
                [NSStringFromClass(child.class) isEqual:@"ResizePreview"];
        if (!covered)
            for (CALayer *paper in previewSurface(pdf).layer.sublayers)
                QVERIFY2(paper.contents,
                         "Zoom cover removed before page rasters arrived");
    }

    QVERIFY(waitForPreviewHidden(pdf));

    for (NSView *child in pdf.superview.subviews)
        QVERIFY(![NSStringFromClass(child.class) isEqual:@"ResizePreview"]);
    QTest::qWait(50);
    const QImage rendered = snapshot(pdf.superview);
    QVERIFY(!rendered.isNull());
    int renderedInk = 0;

    for (int y = 30; y < rendered.height() - 30; ++y)
        for (int x = rendered.width() / 4; x < rendered.width() * 3 / 4; ++x) {
            const int gray = qGray(rendered.pixel(x, y));
            renderedInk += inverted ? gray > 128 : gray < 128;
        }

    QVERIFY2(renderedInk > 100, "Native wheel zoom handoff lost its text");
    const double ratio = pdf.scaleFactor / initialScale;
    QVERIFY(direction * (ratio - 1) > 0);

    // Even two heavily accelerated packets stay within roughly 12%.
    QVERIFY(ratio > .88 && ratio < 1.125);

    for (CALayer *paper in previewSurface(pdf).layer.sublayers)
        QCOMPARE(paper.sublayers.count, NSUInteger(0));

    if (scale > 1 && !precise) {
        QString error;
        auto *sendWheel = &commandWheel;
        const auto frames = captureScroll(
            pdf, 8, pdf.window.backingScaleFactor, ^(int) { (*sendWheel)(); },
            error, .25);
        QVERIFY2(frames, qPrintable(error));
        std::lock_guard lock(frames->mutex);
        QVERIFY(frames->frames.size() > 2);
        for (const QImage &frame : frames->frames) {
            int ink = 0;
            for (int y = 30; y < frame.height() - 30; ++y)
                for (int x = frame.width() / 4; x < frame.width() * 3 / 4;
                     ++x) {
                    const int gray = qGray(frame.pixel(x, y));
                    ink += inverted ? gray > 128 : gray < 128;
                }
            QVERIFY2(ink > 100, "Blank frame during repeated wheel zoom");
        }
    }

    const auto before = overlay.contentView.bounds.origin;
    scroll();
    QTRY_VERIFY(!NSEqualPoints(before, overlay.contentView.bounds.origin));
}

void AdapterTest::scrollingToMiddleZoom_data() {
    QTest::addColumn<bool>("inverted");
    QTest::addColumn<int>("direction");

    QTest::newRow("normal-in") << false << 1;
    QTest::newRow("normal-out") << false << -1;
    QTest::newRow("inverted-in") << true << 1;
    QTest::newRow("inverted-out") << true << -1;
}

void AdapterTest::scrollingToMiddleZoom() {
    QFETCH(bool, inverted);
    QFETCH(int, direction);
    QTemporaryDir temp;
    QString path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) {
        path = temp.filePath("scroll-zoom.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture(false, 40));
    }

    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 950, 850);
    activateNativeWindow(window);
    tab->setAppearance(inverted ? AppearanceMode::Inverted
                                : AppearanceMode::Normal);
    const int page = tab->view()->pageCount() > 8350 ? 8344 : 10;
    QVERIFY(
        tab->navigate({{page, {0, .25}}, ZoomState{ZoomMode::Manual, .72}}));
    PDFView *pdf = native(tab->view());
    QVERIFY(waitForPreviewHidden(pdf));
    NSScrollView *overlay = scrollSurface(pdf);
    const NSPoint point = [pdf convertPoint:NSMakePoint(250, 300) toView:nil];
    auto wheel = [&] {
        CGEventRef cg = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -30);
        CGEventSetLocation(
            cg, NSPointToCGPoint([pdf.window convertPointToScreen:point]));
        [overlay scrollWheel:[NSEvent eventWithCGEvent:cg]];
        CFRelease(cg);
        QCoreApplication::processEvents();
    };
    auto mouse = [&](NSEventType type, double dy) {
        NSEvent *event = [NSEvent
            mouseEventWithType:type
                      location:NSMakePoint(point.x, point.y + dy)
                 modifierFlags:0
                     timestamp:NSProcessInfo.processInfo.systemUptime
                  windowNumber:pdf.window.windowNumber
                       context:nil
                   eventNumber:1
                    clickCount:1
                      pressure:type == NSEventTypeOtherMouseUp ? 0 : 1];
        CGEventRef cg = event.CGEvent;
        CGEventSetType(
            cg, type == NSEventTypeOtherMouseDown ? kCGEventOtherMouseDown
                : type == NSEventTypeOtherMouseUp ? kCGEventOtherMouseUp
                                                  : kCGEventOtherMouseDragged);
        CGEventSetIntegerValueField(cg, kCGMouseEventButtonNumber, 2);
        event = [NSEvent eventWithCGEvent:cg];
        QCOMPARE(event.windowNumber, pdf.window.windowNumber);
        QCOMPARE(event.buttonNumber, NSInteger(2));
        [NSApp postEvent:event atStart:NO];
        QCoreApplication::processEvents();
    };
    const auto initial = overlay.contentView.bounds.origin;
    wheel();
    QTRY_VERIFY(!NSEqualPoints(initial, overlay.contentView.bounds.origin));
    QVERIFY(!previewSurface(pdf).hidden);
    mouse(NSEventTypeOtherMouseDown, 0);
    const auto stopped = overlay.contentView.bounds.origin;
    const double initialScale = pdf.scaleFactor;
    NSView *zoomPreview = nil;

    for (int step = 1; step <= 12; ++step) {
        mouse(NSEventTypeOtherMouseDragged, direction * step * 3);
        QTest::qWait(20);
        // Mos can keep producing ordinary (unphased) wheel events after
        // the button press. They must not commit/restart interactive zoom.
        wheel();
        QCOMPARE(pdf.scaleFactor, initialScale);
        QVERIFY(NSEqualPoints(stopped, overlay.contentView.bounds.origin));
        NSView *current = nil;
        for (NSView *child in pdf.superview.subviews)
            if ([NSStringFromClass(child.class) isEqual:@"ResizePreview"])
                current = child;
        QVERIFY(current);
        if (zoomPreview) QVERIFY(current == zoomPreview);
        zoomPreview = current;
    }

    // A delayed AppKit scroll animation must not move the logical anchor
    // underneath a zoom already in progress.
    [overlay.contentView scrollToPoint:NSMakePoint(stopped.x, stopped.y + 8)];
    QVERIFY(NSEqualPoints(stopped, overlay.contentView.bounds.origin));
    QTest::qWait(600); // Longer than both native readiness attempts.

    for (CALayer *paper in previewSurface(pdf).layer.sublayers)
        QCOMPARE(paper.sublayers.count, NSUInteger(0));
    mouse(NSEventTypeOtherMouseUp, direction * 36);
    QTRY_VERIFY(direction * (pdf.scaleFactor - initialScale) > 0);
    QVERIFY(waitForPreviewHidden(pdf));

    for (NSView *child in pdf.superview.subviews)
        QVERIFY(![NSStringFromClass(child.class) isEqual:@"ResizePreview"]);
}

void AdapterTest::momentumScrollZoom_data() {
    QTest::addColumn<int>("direction");
    QTest::newRow("zoom-in") << 1;
    QTest::newRow("zoom-out") << -1;
}

void AdapterTest::momentumScrollZoom() {
    QFETCH(int, direction);
    QTemporaryDir temp;
    QString path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) {
        path = temp.filePath("momentum-zoom.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture(false, 40));
    }

    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 950, 850);
    activateNativeWindow(window);
    const int page = tab->view()->pageCount() > 8350 ? 8344 : 10;

    // Wider than the viewport at this scale, so the zoom anchor is not
    // clamped horizontally.
    QVERIFY(
        tab->navigate({{page, {0, .25}}, ZoomState{ZoomMode::Manual, 2.0}}));
    PDFView *pdf = native(tab->view());
    NSScrollView *overlay = scrollSurface(pdf);

    // The restore lands far below the top; waiting for the clip to move proves
    // the queued navigation has been applied. The handoff follows it.
    QTRY_VERIFY(overlay.contentView.bounds.origin.y > 8000);
    QVERIFY(waitForPreviewHidden(pdf));
    const NSPoint point = [pdf convertPoint:NSMakePoint(250, 300) toView:nil];
    auto wheel = [&](double delta) {
        CGEventRef cg = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, delta);
        CGEventSetLocation(
            cg, NSPointToCGPoint([pdf.window convertPointToScreen:point]));
        [overlay scrollWheel:[NSEvent eventWithCGEvent:cg]];
        CFRelease(cg);
        QCoreApplication::processEvents();
    };
    const NSPoint settled = overlay.contentView.bounds.origin;
    wheel(-30);
    QTRY_VERIFY(!NSEqualPoints(settled, overlay.contentView.bounds.origin));
    QVERIFY(!previewSurface(pdf).hidden);

    // Inertia keeps moving the logical offset while the frozen PDFView stays
    // at the position the scroll started from. AppKit applies momentum as a
    // clip animation, so move the clip the way it would.
    [overlay.contentView scrollToPoint:NSMakePoint(settled.x, settled.y + 290)];
    QCoreApplication::processEvents();
    const NSPoint scrolled = overlay.contentView.bounds.origin;
    QVERIFY2(scrolled.y - settled.y > 250, "The session did not scroll");

    // The page fraction under the pointer is what the reader is looking at;
    // it must survive the zoom, not the position the scroll started from.
    auto pageAt = [&](NSPoint document, int &index) {
        index = -1;
        for (int i = std::max(0, page); i < page + 4; ++i) {
            if (i >= int(pdf.document.pageCount)) break;
            const NSRect rect = logicalPageRect(pdf, i);
            if (document.y < NSMinY(rect) || document.y >= NSMaxY(rect))
                continue;
            index = i;
            return (document.y - NSMinY(rect)) / NSHeight(rect);
        }
        return 0.0;
    };
    int beforePage = -1;
    const double before = pageAt(
        [overlay.contentView convertPoint:point fromView:nil], beforePage);
    QCOMPARE(beforePage, page);

    // Command-wheel is one of the three interactive zoom inputs; all of them
    // share the takeover in queueGestureZoom.
    auto commandWheel = [&] {
        NSEvent *event =
            [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                               location:point
                          modifierFlags:NSEventModifierFlagCommand
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:pdf.window.windowNumber
                                context:nil
                            eventNumber:1
                             clickCount:0
                               pressure:0];
        CGEventRef cg = event.CGEvent;
        CGEventSetType(cg, kCGEventScrollWheel);
        CGEventSetIntegerValueField(cg, kCGScrollWheelEventIsContinuous, 1);
        CGEventSetIntegerValueField(cg, kCGScrollWheelEventDeltaAxis1,
                                    direction * 10);
        CGEventSetDoubleValueField(cg, kCGScrollWheelEventFixedPtDeltaAxis1,
                                   direction * 10);
        CGEventSetIntegerValueField(cg, kCGScrollWheelEventPointDeltaAxis1,
                                    direction * 400);
        event = [NSEvent eventWithCGEvent:cg];
        QCOMPARE(event.windowNumber, pdf.window.windowNumber);
        [NSApp postEvent:event atStart:NO];
        QCoreApplication::processEvents();
    };
    const double initialScale = pdf.scaleFactor;
    commandWheel();
    QTest::qWait(25);
    const NSPoint stopped = overlay.contentView.bounds.origin;

    // Inertia the system had already queued must not keep scrolling under the
    // zoom, and must not cancel it either.
    for (int step = 0; step < 6; ++step) {
        wheel(-30);
        QTest::qWait(10);
    }

    QVERIFY(NSEqualPoints(stopped, overlay.contentView.bounds.origin));
    QCOMPARE(pdf.scaleFactor, initialScale);
    NSView *zoomPreview = nil;

    for (NSView *child in pdf.superview.subviews)
        if ([NSStringFromClass(child.class) isEqual:@"ResizePreview"])
            zoomPreview = child;
    QVERIFY(zoomPreview);
    QTRY_VERIFY(direction * (pdf.scaleFactor - initialScale) > 0);
    QVERIFY(waitForPreviewHidden(pdf));

    for (NSView *child in pdf.superview.subviews)
        QVERIFY(![NSStringFromClass(child.class) isEqual:@"ResizePreview"]);
    int afterPage = -1;
    const double after = pageAt(
        [overlay.contentView convertPoint:point fromView:nil], afterPage);
    QCOMPARE(afterPage, beforePage);
    QVERIFY2(std::abs(after - before) < .02,
             qPrintable(QString("Zoom moved the reading position by %1 of a "
                                "page (scrolled %2 px)")
                            .arg(after - before)
                            .arg(scrolled.y - settled.y)));
}

void AdapterTest::scrollClipsToPane() {
    QTemporaryDir temp;
    const auto path = temp.filePath("clip.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    QVERIFY(file.write(fixture(false)) > 0);
    file.close();

    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    // A document that failed to load has no native view; report that instead
    // of dereferencing the null pointer.
    QVERIFY2(tab->view(), qPrintable(tab->document()->error));
    QTRY_VERIFY(tab->view()->isReady());
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 900, 650);
    activateNativeWindow(window);
    QVERIFY(tab->navigate({{0, {0, .2}}, ZoomState{ZoomMode::Manual, 2.22}}));

    auto *pdf = native(tab->view());
    NSView *host = pdf.superview;
    NSView *content = pdf.window.contentView;

    // Model a scrolling sublayer whose tiles extend past the pane. Make
    // its overhang deterministic even when PDFKit clips its own tiles.
    const auto bounds = host.bounds;
    const auto tileFrame =
        NSMakeRect(NSMidX(bounds) - 20,
                   host.isFlipped ? -16 : NSMaxY(bounds) - 16, 40, 32);
    auto *tile = [[NSView alloc] initWithFrame:tileFrame];
    tile.wantsLayer = YES;
    tile.layer.backgroundColor = NSColor.magentaColor.CGColor;
    [host addSubview:tile positioned:NSWindowAbove relativeTo:nil];
    auto *scroll = scrollSurface(pdf);

    CGEventRef wheel = CGEventCreateScrollWheelEvent(
        nullptr, kCGScrollEventUnitPixel, 1, -120);
    [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
    CFRelease(wheel);

    const QImage image = snapshot(content);
    QVERIFY(!image.isNull());
    const auto pane = [host convertRect:host.bounds toView:nil];
    const auto root = [content convertRect:content.bounds toView:nil];
    const auto scale = pdf.window.backingScaleFactor;
    const int x = qRound((NSMidX(pane) - NSMinX(root)) * scale);
    const int top = qRound((NSMaxY(root) - NSMaxY(pane)) * scale);
    QVERIFY(top > 16 * scale);
    const auto magenta = [](QRgb pixel) {
        return qRed(pixel) - qGreen(pixel) > 100 &&
               qBlue(pixel) - qGreen(pixel) > 100;
    };
    QVERIFY(magenta(image.pixel(x, top + qRound(8 * scale))));
    QVERIFY(!magenta(image.pixel(x, top - qRound(8 * scale))));
}

void AdapterTest::interactiveZoomStaysSharp() {
    QTemporaryDir temp;
    const auto path = temp.filePath("sharp-zoom.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture(false, 2,
                       "0.1 0.8 0.1 rg 0 0 600 800 re f\n"
                       "0 0 0 rg 0 400 600 2 re f\n"));
    file.close();
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 950, 850);
    auto *pdf = static_cast<ReadOnlyPDFView *>(native(tab->view()));
    const double backing = pdf.window.backingScaleFactor;
    for (bool inverted : {false, true}) {
        tab->setAppearance(inverted ? AppearanceMode::Inverted
                                    : AppearanceMode::Normal);
        for (double initial : {2.0, 10.0}) {
            QVERIFY(tab->navigate(
                {{0, {.2, .3}}, ZoomState{ZoomMode::Manual, initial}}));
            QVERIFY(waitForPreviewHidden(pdf));
            ResizePreview *preview = [[ResizePreview alloc]
                initWithPDFView:pdf
                          state:tab->view()->captureState()];
            QVERIFY(preview);
            const NSPoint point =
                NSMakePoint(NSMidX(pdf.bounds), NSMidY(pdf.bounds));
            // Small changes reuse the raster bucket; larger changes must
            // refresh it in either direction without losing device density.
            for (double factor : {1.02, 1.03, 1.6, .7}) {
                [preview zoomTo:initial * factor around:point];
                NSUInteger count = 0;
                for (CALayer *paper in preview.layer.sublayers) {
                    for (CALayer *tile in paper.sublayers) {
                        CGImageRef image = (__bridge CGImageRef)tile.contents;
                        QVERIFY(image);
                        const double width = CGImageGetWidth(image);
                        const double height = CGImageGetHeight(image);
                        CFDataRef pixels = CGDataProviderCopyData(
                            CGImageGetDataProvider(image));
                        QVERIFY(pixels);
                        const QImage bitmap(CFDataGetBytePtr(pixels),
                                            int(width), int(height),
                                            CGImageGetBytesPerRow(image),
                                            QImage::Format_ARGB32);
                        const auto color =
                            bitmap.pixelColor(int(width) / 2, int(height) / 2);
                        CFRelease(pixels);
                        QVERIFY(inverted ? color.red() > color.green() + 50
                                         : color.green() > color.red() + 50);
                        QVERIFY(width <= tilePixels + 3);
                        QVERIFY(height <= tilePixels + 3);
                        const double densityX = width *
                                                tile.contentsRect.size.width /
                                                NSWidth(tile.frame);
                        const double densityY = height *
                                                tile.contentsRect.size.height /
                                                NSHeight(tile.frame);
                        QVERIFY(densityX >= backing - .001);
                        QVERIFY(densityY >= backing - .001);
                        QVERIFY(densityX <= backing * std::sqrt(2.0) + .001);
                        ++count;
                    }
                }
                QVERIFY(count > 0);
            }
        }
    }
}

// Exercise the composed frame itself: checking only the final PDFKit layout
// misses an incorrect preview anchor that snaps back on mouse release.
void AdapterTest::interactiveZoomAnchorAndEdges() {
    QTemporaryDir temp;
    const auto path = temp.filePath("zoom-edges.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture(false, 3, "1 1 1 rg 0 0 600 800 re f\n"));
    file.close();
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    resizeTestWindow(application_->windowFor(tab), 950, 850);
    tab->setAppearance(AppearanceMode::Inverted);
    auto *pdf = static_cast<ReadOnlyPDFView *>(native(tab->view()));
    for (bool asynchronous : {false, true}) {
        for (double initial : {.5, .72}) {
            QVERIFY(tab->navigate(
                {{1, {0, .25}}, ZoomState{ZoomMode::Manual, initial}}));
            QTRY_VERIFY(std::abs(pdf.scaleFactor - initial) < .00001);
            QVERIFY(waitForPreviewHidden(pdf));
            for (NSUInteger i = 0; i < pdf.document.pageCount; ++i)
                [pdf.document pageAtIndex:i].displaysAnnotations = NO;
            NSClipView *clip = clipView(pdf);
            const NSRect viewport = [pdf convertRect:clip.bounds fromView:clip];
            PDFPage *page = [pdf.document pageAtIndex:1];
            const NSRect original =
                [pdf convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                        fromPage:page];
            QVERIFY(NSWidth(original) < NSWidth(viewport));
            const NSPoint point =
                NSMakePoint(NSMidX(viewport) + NSWidth(original) * .1,
                            NSMidY(NSIntersectionRect(original, viewport)));
            const double pageX =
                (point.x - NSMinX(original)) / NSWidth(original);
            ResizePreview *preview = [[ResizePreview alloc]
                initWithPDFView:pdf
                          state:tab->view()->captureState()];
            QVERIFY(preview);
            if (asynchronous)
                [preview prepareInteractiveZoom:tab->view()->revision()];
            // At this size neither document edge constrains the chosen anchor.
            const double factor = 4.3;
            [preview zoomTo:initial * factor around:point];
            auto ready = [&] {
                for (CALayer *paper in preview.layer.sublayers)
                    for (CALayer *tile in paper.sublayers)
                        if (!tile.contents) return false;
                return true;
            };
            QTRY_VERIFY(ready());
            bool checkedAnchor = false;
            for (CALayer *paper in preview.layer.sublayers) {
                if (std::abs(NSWidth(paper.frame) -
                             NSWidth(original) * factor) <=
                        .5 / pdf.window.backingScaleFactor + .001 &&
                    NSMinY(paper.frame) <= point.y &&
                    NSMaxY(paper.frame) >= point.y) {
                    const double actual =
                        NSMinX(paper.frame) + pageX * NSWidth(paper.frame);
                    QVERIFY2(std::abs(actual - point.x) < 1,
                             qPrintable(QString("Preview anchor drift: %1")
                                            .arg(actual - point.x)));
                    checkedAnchor = true;
                }
                QVERIFY(paper.masksToBounds);
                for (CALayer *tile in paper.sublayers) {
                    CGImageRef image = (__bridge CGImageRef)tile.contents;
                    QVERIFY(image);
                    CFDataRef pixels =
                        CGDataProviderCopyData(CGImageGetDataProvider(image));
                    QVERIFY(pixels);
                    const QImage bitmap(
                        CFDataGetBytePtr(pixels), int(CGImageGetWidth(image)),
                        int(CGImageGetHeight(image)),
                        CGImageGetBytesPerRow(image), QImage::Format_ARGB32);
                    bool black = true;
                    for (int y = 0; y < bitmap.height(); ++y)
                        for (int x = 0; x < bitmap.width(); ++x)
                            if (qRed(bitmap.pixel(x, y)) > 2) black = false;
                    CFRelease(pixels);
                    QVERIFY2(black, "White pixels in an inverted zoom tile");
                }
            }
            QVERIFY(checkedAnchor);
        }
    }
}

// Compare fixed host coordinates across the middle-button release, rather
// than only checking PDFKit's final logical anchor.
void AdapterTest::middleZoomPixelHandoff() {
    QTemporaryDir temp;
    QFile file(temp.filePath("middle-handoff.pdf"));
    QVERIFY(file.open(QIODevice::WriteOnly));
    QByteArray text;
    for (int line = 0; line < 60; ++line)
        text +=
            "BT /F1 9 Tf 50 " +
            QByteArray::number(750.0 - line * 10.125, 'f', 3) +
            " Td (Fractional baseline: thin strokes and antialiasing) Tj ET\n";
    file.write(
        fixture(false, 28, text, "Times-Roman", {}, QSizeF(595.28, 800.125)));
    file.close();
    auto *tab = application_->openFile(file.fileName());
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1095, 923);
    activateNativeWindow(window);
    auto *pdf = native(tab->view());
    // A WindowServer capture can still show the frame from before the
    // handoff even after the app has hidden the preview. Require consecutive
    // identical frames so a transition captured under load is not compared
    // against the opposite surface.
    auto settledSnapshot = [](NSView *view) {
        QImage image;
        int stable = 0;
        for (int attempt = 0; attempt < 12; ++attempt) {
            const QImage next = snapshot(view);
            if (next.isNull()) continue;
            stable = !image.isNull() && next == image ? stable + 1 : 0;
            image = next;
            if (stable >= 2) break;
            QTest::qWait(50);
        }
        return image;
    };
    const QString zoomFilter = qEnvironmentVariable("MYPDFVIEWER_TEST_ZOOM");
    const QString invertedFilter =
        qEnvironmentVariable("MYPDFVIEWER_TEST_INVERTED");
    for (bool inverted : {false, true}) {
        if (!invertedFilter.isEmpty() &&
            invertedFilter !=
                (inverted ? QStringLiteral("1") : QStringLiteral("0")))
            continue;
        tab->setAppearance(inverted ? AppearanceMode::Inverted
                                    : AppearanceMode::Normal);
        for (double initial : {1.137, 1.82, 2.97}) {
            if (!zoomFilter.isEmpty() &&
                std::abs(initial - zoomFilter.toDouble()) > 1e-9)
                continue;
            QVERIFY(tab->navigate(
                {{25, {.1, .2}}, ZoomState{ZoomMode::Manual, initial}}));
            QVERIFY(waitForPreviewHidden(pdf));
            const NSPoint point = [pdf convertPoint:NSMakePoint(350, 400)
                                             toView:nil];
            auto mouse = [&](NSEventType type, double dy) {
                NSEvent *event = [NSEvent
                    mouseEventWithType:type
                              location:NSMakePoint(point.x, point.y + dy)
                         modifierFlags:0
                             timestamp:NSProcessInfo.processInfo.systemUptime
                          windowNumber:pdf.window.windowNumber
                               context:nil
                           eventNumber:1
                            clickCount:1
                              pressure:type == NSEventTypeOtherMouseUp ? 0 : 1];
                CGEventRef cg = event.CGEvent;
                CGEventSetType(cg, type == NSEventTypeOtherMouseDown
                                       ? kCGEventOtherMouseDown
                                   : type == NSEventTypeOtherMouseUp
                                       ? kCGEventOtherMouseUp
                                       : kCGEventOtherMouseDragged);
                CGEventSetIntegerValueField(cg, kCGMouseEventButtonNumber, 2);
                [NSApp postEvent:[NSEvent eventWithCGEvent:cg] atStart:NO];
                QCoreApplication::processEvents();
            };
            mouse(NSEventTypeOtherMouseDown, 0);
            mouse(NSEventTypeOtherMouseDragged, 37);
            NSView *zoomPreview = nil;
            auto ready = [&] {
                for (NSView *child in pdf.superview.subviews)
                    if ([child isKindOfClass:ResizePreview.class])
                        zoomPreview = child;
                if (!zoomPreview || !zoomPreview.layer.sublayers.count)
                    return false;
                for (CALayer *paper in zoomPreview.layer.sublayers)
                    for (CALayer *tile in paper.sublayers)
                        if (!tile.contents) return false;
                return true;
            };
            QTRY_VERIFY(ready());
            QCOMPARE(pdf.scaleFactor, initial);
            QTest::qWait(100);
            const QImage preview = settledSnapshot(pdf.superview);
            mouse(NSEventTypeOtherMouseUp, 37);
            QVERIFY(waitForPreviewHidden(pdf));
            QTest::qWait(150);
            const QImage nativeImage = settledSnapshot(pdf.superview);
            QCOMPARE(preview.size(), nativeImage.size());
            const QRect region = nativeImage.rect().adjusted(80, 80, -80, -80);
            QPoint displacement;
            double best = std::numeric_limits<double>::infinity();
            for (int dy = -4; dy <= 4; ++dy)
                for (int dx = -4; dx <= 4; ++dx) {
                    double error = 0;
                    for (int y = region.top(); y <= region.bottom(); ++y)
                        for (int x = region.left(); x <= region.right(); ++x)
                            error +=
                                std::abs(qGray(nativeImage.pixel(x, y)) -
                                         qGray(preview.pixel(x + dx, y + dy)));
                    if (error < best) {
                        best = error;
                        displacement = QPoint(dx, dy);
                    }
                }
            const double area = region.width() * region.height();
            qInfo() << "Middle zoom handoff" << initial << inverted
                    << displacement << best / area;
            QCOMPARE(displacement, QPoint());
            const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
            if (!output.isEmpty()) {
                QDir().mkpath(output);
                const auto prefix = QString("%1/middle-%2-%3")
                                        .arg(output)
                                        .arg(initial)
                                        .arg(inverted);
                preview.save(prefix + "-preview.png");
                nativeImage.save(prefix + "-native.png");
            }
            int comparedLines = 0;
            for (int line = 0; line < 60; ++line) {
                const double baseline = 750.0 - line * 10.125;
                NSRect box =
                    [pdf convertRect:NSMakeRect(48, baseline - 2, 350, 9.5)
                            fromPage:[pdf.document pageAtIndex:25]];
                box = [pdf.superview convertRect:box fromView:pdf];
                if (!pdf.superview.isFlipped)
                    box.origin.y = NSHeight(pdf.superview.bounds) - NSMaxY(box);
                const double backing = pdf.window.backingScaleFactor;
                QRect band(qCeil(NSMinX(box) * backing),
                           qCeil(NSMinY(box) * backing),
                           qFloor(NSWidth(box) * backing),
                           qFloor(NSHeight(box) * backing));
                band.setLeft(std::max(band.left(), region.left()));
                band.setRight(std::min(band.right(), region.right()));
                if (band.isEmpty() || !region.contains(band)) continue;
                ++comparedLines;
                double bestLine = std::numeric_limits<double>::infinity();
                QPoint lineOffset;
                for (int dy = -2; dy <= 2; ++dy)
                    for (int dx = -2; dx <= 2; ++dx) {
                        double error = 0;
                        for (int y = band.top(); y <= band.bottom(); ++y)
                            for (int x = band.left(); x <= band.right(); ++x)
                                error += std::abs(
                                    qGray(nativeImage.pixel(x, y)) -
                                    qGray(preview.pixel(x + dx, y + dy)));
                        if (error < bestLine) {
                            bestLine = error;
                            lineOffset = QPoint(dx, dy);
                        }
                    }
                QVERIFY2(
                    lineOffset == QPoint(),
                    qPrintable(
                        QString("Zoom release shifted line %1 by %2,%3 pixels")
                            .arg(line)
                            .arg(lineOffset.x())
                            .arg(lineOffset.y())));
            }
            QVERIFY(comparedLines > 0);
        }
    }
}

// A new zoom frame must keep the last completed detail until all replacement
// tiles are ready, including while the user keeps the middle button held.
void AdapterTest::interactiveZoomKeepsCompletedDetail() {
    QTemporaryDir temp;
    QFile file(temp.filePath("zoom-detail.pdf"));
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture(false, 2));
    file.close();
    auto *tab = application_->openFile(file.fileName());
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    auto *pdf = static_cast<ReadOnlyPDFView *>(native(tab->view()));
    QVERIFY(tab->navigate({{0, {.2, .3}}, ZoomState{ZoomMode::Manual, 6.0}}));
    QVERIFY(waitForPreviewHidden(pdf));
    ResizePreview *preview =
        [[ResizePreview alloc] initWithPDFView:pdf
                                         state:tab->view()->captureState()];
    [pdf.superview addSubview:preview positioned:NSWindowAbove relativeTo:nil];
    auto removePreview = qScopeGuard([&] { [preview removeFromSuperview]; });
    [preview prepareInteractiveZoom:tab->view()->revision()];
    const NSPoint point = NSMakePoint(NSMidX(pdf.bounds), NSMidY(pdf.bounds));
    auto ready = [&] {
        if (!preview.layer.sublayers.count) return false;
        for (CALayer *paper in preview.layer.sublayers)
            for (CALayer *tile in paper.sublayers)
                if (!tile.contents || tile.hidden) return false;
        return true;
    };
    [preview zoomTo:6.01 around:point];
    QTRY_VERIFY(ready());
    for (double scale : {6.02, 6.04, 6.03}) {
        NSMutableSet *completed = [NSMutableSet new];
        for (CALayer *paper in preview.layer.sublayers)
            for (CALayer *tile in paper.sublayers)
                [completed addObject:tile.contents];
        QVERIFY(completed.count > 0);
        [preview zoomTo:scale around:point];
        bool retainedDetail = false;
        for (CALayer *paper in preview.layer.sublayers)
            for (CALayer *tile in paper.sublayers) {
                if (!tile.contents) {
                    QVERIFY2(tile.hidden, "Incomplete tiles must stay hidden");
                } else if ([completed containsObject:tile.contents]) {
                    QVERIFY(!tile.hidden);
                    retainedDetail = true;
                }
            }
        QVERIFY2(retainedDetail,
                 "A new zoom frame discarded the last completed sharp tiles");
        auto replaced = [&] {
            if (!ready()) return false;
            for (CALayer *paper in preview.layer.sublayers)
                for (CALayer *tile in paper.sublayers)
                    if ([completed containsObject:tile.contents]) return false;
            return true;
        };
        QTRY_VERIFY(replaced());
    }
    // Fast mouse events supersede unfinished renders; a same-scale frame can
    // also reuse tiles whose worker completion belongs to the earlier frame.
    [preview zoomTo:6.05 around:point];
    [preview zoomTo:6.06 around:point];
    [preview zoomTo:6.06 around:point];
    QTRY_VERIFY(ready());
}

void AdapterTest::interactiveZoomReusesRasterWork() {
    QTemporaryDir temp;
    QFile file(temp.filePath("zoom-reuse.pdf"));
    QVERIFY(file.open(QIODevice::WriteOnly));
    QByteArray text;
    for (int y = 10; y < 790; y += 10)
        text += "BT /F1 9 Tf 10 " + QByteArray::number(y) +
                " Td (Continuous drag zoom CPU and sharp text) Tj ET\n";
    file.write(fixture(false, 2, text));
    file.close();
    auto *tab = application_->openFile(file.fileName());
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    auto *pdf = static_cast<ReadOnlyPDFView *>(native(tab->view()));
    QVERIFY(tab->navigate({{0, {.2, .3}}, ZoomState{ZoomMode::Manual, 2.0}}));
    QVERIFY(waitForPreviewHidden(pdf));
    ResizePreview *preview =
        [[ResizePreview alloc] initWithPDFView:pdf
                                         state:tab->view()->captureState()];
    [pdf.superview addSubview:preview positioned:NSWindowAbove relativeTo:nil];
    auto removePreview = qScopeGuard([&] { [preview removeFromSuperview]; });
    [preview prepareInteractiveZoom:tab->view()->revision()];
    const NSPoint point = NSMakePoint(NSMidX(pdf.bounds), NSMidY(pdf.bounds));
    auto exact = [&](double scale) {
        if (!preview.layer.sublayers.count) return false;
        for (CALayer *paper in preview.layer.sublayers)
            for (CALayer *tile in paper.sublayers) {
                if (!tile.contents || tile.hidden) return false;
                CGImageRef image = (__bridge CGImageRef)tile.contents;
                const double density = CGImageGetWidth(image) *
                                       tile.contentsRect.size.width /
                                       NSWidth(tile.frame);
                if (std::abs(density - pdf.window.backingScaleFactor) > .0001)
                    return false;
            }
        const NSRect frame = [preview frameForPageAtIndex:0];
        return std::abs(NSWidth(frame) - 600 * scale) <=
               .5 / pdf.window.backingScaleFactor + .001;
    };
    [preview zoomTo:2.01 around:point];
    QTRY_VERIFY(exact(2.01));
    if (qEnvironmentVariableIsSet("MYPDFVIEWER_BENCHMARK_ZOOM")) {
        const auto cpu = std::clock();
        QElapsedTimer elapsed;
        elapsed.start();
        for (int i = 0; i < 240; ++i) {
            [preview zoomTo:2.01 + i * .002 around:point];
            QTest::qWait(8);
        }
        qInfo() << "240 zoom frames wall ms" << elapsed.elapsed() << "CPU ms"
                << 1000.0 * (std::clock() - cpu) / CLOCKS_PER_SEC;
        QTRY_VERIFY(exact(2.488));
        [preview zoomTo:2.01 around:point];
        QTRY_VERIFY(exact(2.01));
    }
    [preview finishInteractiveZoom];
    NSMutableSet *completed = [NSMutableSet new];
    for (CALayer *paper in preview.layer.sublayers)
        for (CALayer *tile in paper.sublayers)
            [completed addObject:tile.contents];
    // Several mouse samples within a display frame must reuse the images;
    // only their geometry changes. Let the trailing refresh catch up later.
    for (double scale : {2.012, 2.014, 2.016}) {
        [preview zoomTo:scale around:point];
        NSUInteger reused = 0;
        for (CALayer *paper in preview.layer.sublayers)
            for (CALayer *tile in paper.sublayers) {
                QVERIFY2(tile.contents && !tile.hidden,
                         "Nearby mouse samples started another raster batch");
                if (!tile.hidden && [completed containsObject:tile.contents])
                    ++reused;
            }
        QVERIFY(reused >= completed.count);
    }
    QTRY_VERIFY(exact(2.016));
    // A release before the trailing timer fires flushes the final density.
    [preview zoomTo:2.018 around:point];
    [preview finishInteractiveZoom];
    QTRY_VERIFY(exact(2.018));
}

// A zoom command from the toolbar, View menu, or a shortcut must show its
// result before PDFKit lays the document out: that work blocks the main thread
// for hundreds of milliseconds on a document with many annotations.
void AdapterTest::toolbarZoomComposesBeforeLayout() {
    QTemporaryDir temp;
    QFile file(temp.filePath("toolbar-zoom.pdf"));
    QVERIFY(file.open(QIODevice::WriteOnly));
    QByteArray text;
    for (int y = 40; y < 780; y += 40)
        text += "BT /F1 16 Tf 50 " + QByteArray::number(y) +
                " Td (Toolbar zoom starts at once) Tj ET\n";
    file.write(fixture(false, 40, text, "Helvetica", {}, QSizeF(595.28, 792)));
    file.close();

    auto *tab = application_->openFile(file.fileName());
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 950, 850);
    activateNativeWindow(window);
    PDFView *pdf = native(tab->view());
    const int anchorPage = 12;
    QVERIFY(tab->navigate(
        {{anchorPage, {0, .3}}, ZoomState{ZoomMode::Manual, .4}}));
    QVERIFY(waitForNativeSettled(pdf));
    const double pageWidth = [[pdf.document pageAtIndex:anchorPage]
                                 boundsForBox:kPDFDisplayBoxCropBox]
                                 .size.width;

    // A jump is composed over the frozen view before PDFKit lays the document
    // out for the new scale: its scale change rescans annotations on every
    // created page view and blocks the main thread, so applying it first
    // leaves the old scale on screen until the whole document is laid out.
    tab->view()->setScaleFactor(.8);
    QVERIFY2(std::abs(pdf.scaleFactor - .4) < .00001,
             "PDFKit laid the document out before the new scale was shown");
    ResizePreview *cover = composedZoomCover(pdf);
    QVERIFY2(cover, "The jump has no composed preview to show");
    // The composed scale is the reader's scale, so a second zoom command
    // builds on it while PDFKit still holds the old one.
    QVERIFY(std::abs(tab->view()->scaleFactor() - .8) < .00001);
    const double coveredWidth =
        [cover frameForPageAtIndex:anchorPage].size.width;
    QVERIFY2(std::abs(coveredWidth - pageWidth * .8) < .5,
             "The composed preview does not show the new scale");

    // The composed frame is committed on the next display refresh, behind the
    // cover, so PDFKit's layout is never visible as a stall on the old scale.
    QVERIFY(waitForNativeSettled(pdf));
    QVERIFY(std::abs(pdf.scaleFactor - .8) < .0001);
    QVERIFY(!composedZoomCover(pdf));
    // A burst of commands composes every step and lays the document out once
    // when the commands stop. Zoom In auto-repeats while held, and a layout
    // per step would block the main thread through the whole burst.
    const double base = tab->view()->scaleFactor();
    double burstTarget = base;
    for (int press = 0; press < 3; ++press) {
        burstTarget *= 1.2;
        tab->view()->setScaleFactor(burstTarget);
        QTest::qWait(40);
    }
    QVERIFY(std::abs(tab->view()->scaleFactor() - burstTarget) < .0001);
    QVERIFY2(std::abs(pdf.scaleFactor - base) < .00001,
             "A step of the burst laid the document out on its own");
    QVERIFY(composedZoomCover(pdf));
    QVERIFY(waitForNativeSettled(pdf));
    QVERIFY(std::abs(pdf.scaleFactor - burstTarget) < .0001);
    QVERIFY(!composedZoomCover(pdf));
    for (double zoom : {.8, .15, .8, .4}) {
        tab->view()->setScaleFactor(zoom);
        QVERIFY(waitForNativeSettled(pdf));
        QVERIFY(std::abs(pdf.scaleFactor - zoom) < .0001);
        QVERIFY(!composedZoomCover(pdf));
        const auto anchor = tab->view()->captureState().anchor;
        QCOMPARE(int(anchor.page), anchorPage);
        // The reading position holds: the jump keeps the anchor point that a
        // restore leaves at the viewport's top-left.
        QVERIFY2(std::abs(anchor.position.y() - .3) < .02,
                 qPrintable(QString("anchor y %1 at zoom %2")
                                .arg(anchor.position.y())
                                .arg(zoom)));
    }
}

// PDFKit's scale-change notification asks visiblePages once per annotation on
// every visible page. The getter walks the document layout, so a large manual
// paid annotations x pages there. The view must answer that synchronous pass
// from one cached scan; otherwise the jump's final layout returns to a
// hundreds-of-milliseconds stall at low zoom.
void AdapterTest::zoomScaleReusesVisiblePages() {
    QTemporaryDir temp;
    QString path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) {
        QFile file(temp.filePath("scale-annotations.pdf"));
        QVERIFY(file.open(QIODevice::WriteOnly));
        QVERIFY(file.write(annotationFixture(100, 100)) > 0);
        file.close();
        path = file.fileName();
    }
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 950, 850);
    activateNativeWindow(window);
    PDFView *pdf = native(tab->view());
    QVERIFY(tab->navigate({{0, {0, .3}}, ZoomState{ZoomMode::Manual, .1}}));
    QVERIFY(waitForNativeSettled(pdf));

    ReadOnlyPDFView *view = (ReadOnlyPDFView *)pdf;
    const double commandStart = hostSeconds();
    tab->view()->setScaleFactor(.2);
    const double commandMs = (hostSeconds() - commandStart) * 1000;

    // The composed jump is on screen; PDFKit still holds the old layout.
    QVERIFY(std::abs(pdf.scaleFactor - .1) < .00001);
    QVERIFY(waitForNativeSettled(pdf));
    const double settleMs = (hostSeconds() - commandStart) * 1000;

    qInfo() << "ZOOM SCALE command/settle ms, setter ms, scans" << commandMs
            << settleMs << view.lastScaleFactorSeconds * 1000
            << view.lastScaleVisiblePagesScans;
    QVERIFY2(view.lastScaleVisiblePagesScans <= 1,
             "The annotation pass rescanned visible pages per annotation");
    QVERIFY(std::abs(pdf.scaleFactor - .2) < .0001);

    QVERIFY(tab->navigate({{0, {0, .3}}, ZoomState{ZoomMode::Manual, .1}}));
    QVERIFY(waitForNativeSettled(pdf));
    std::vector<double> burstCommandMs;
    double lastCommand = hostSeconds();

    for (int step = 1; step <= 8; ++step) {
        const double start = hostSeconds();

        tab->view()->setScaleFactor(.1 * std::pow(1.1, step));
        burstCommandMs.push_back((hostSeconds() - start) * 1000);
        lastCommand = hostSeconds();
        QTest::qWait(100);
    }
    QVERIFY(waitForNativeSettled(pdf));
    const double burstSettleMs = (hostSeconds() - lastCommand) * 1000;

    std::sort(burstCommandMs.begin(), burstCommandMs.end());
    qInfo() << "ZOOM BURST command p50/p95/max ms, settle ms, setter ms, scans"
            << percentile(burstCommandMs, .5) << percentile(burstCommandMs, .95)
            << percentile(burstCommandMs, 1) << burstSettleMs
            << view.lastScaleFactorSeconds * 1000
            << view.lastScaleVisiblePagesScans;
    QVERIFY2(view.lastScaleVisiblePagesScans <= 1,
             "The burst's final annotation pass rescanned visible pages");
}

// Trackpad pinch on a large manual: input handling, presented frame cadence,
// content coverage, and the commit handoff. `interactiveZoomReusesRasterWork`
// measures the preview's raster path directly; this covers the same gesture a
// reader makes, driven at trackpad sample rate through the production router.
void AdapterTest::pinchZoomPerformance() {
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");

    if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY(tab->view()->isReady());

    if (tab->view()->pageCount() < 8350)
        QSKIP("Pinch measurements use the ARM manual's text pages");
    auto *window = application_->windowFor(tab);
    resizeTestWindow(window, 1280, 820);
    activateNativeWindow(window);
    PDFView *pdf = native(tab->view());
    const double density = pdf.window.backingScaleFactor;
    const int displayRate = pdf.window.screen.maximumFramesPerSecond;
    qInfo() << "Pinch zoom display Hz/backing scale" << displayRate << density;
    QVERIFY2(displayRate >= 60, "Pinch measurements require a live display");
    const double frameInterval = 1.0 / displayRate;

    struct Profile {
        const char *name;
        int page;
        double from;
        double to;
        bool inverted;
    };
    // Register tables and reported sections are populated edge to edge, so a
    // missing zoom frame cannot hide behind an empty margin.
    const Profile profiles[] = {
        {"in-normal", 14557, 1.0, 1.9, false},
        {"out-normal", 8344, 1.82, .9, false},
        {"in-inverted", 14557, 1.0, 1.9, true},
    };
    constexpr int steps = 108; // 0.9 s of pinch samples at 120 Hz
    constexpr int inputRate = 120;
    std::vector<double> zoomFrameMs;
    auto *frameCosts = &zoomFrameMs;
    static_cast<ReadOnlyPDFView *>(pdf).zoomFrameComposed =
        ^(double seconds) { frameCosts->push_back(seconds * 1000); };
    auto clearProbe = qScopeGuard(
        [&] { static_cast<ReadOnlyPDFView *>(pdf).zoomFrameComposed = nil; });

    for (const Profile &profile : profiles) {
        zoomFrameMs.clear();
        tab->setAppearance(profile.inverted ? AppearanceMode::Inverted
                                            : AppearanceMode::Normal);
        QVERIFY(tab->navigate({{profile.page, {0, .3}},
                               ZoomState{ZoomMode::Manual, profile.from}}));
        QVERIFY(waitForNativeSettled(pdf));
        QTRY_VERIFY(std::abs(pdf.scaleFactor - profile.from) < .001);
        const double target = profile.to;
        const double perStep = std::pow(target / profile.from, 1.0 / steps);
        const NSPoint point = [pdf
            convertPoint:NSMakePoint(NSMidX(pdf.bounds), NSMidY(pdf.bounds))
                  toView:nil];
        std::vector<double> handlerMs;
        std::vector<double> eventTimes;
        double __block endedAt = 0;
        double __block settledAt = 0;
        NSTimer *__block settlePoll = nil;
        // Counting composed preview frames separates a slow display-link tick
        // from screen-capture under-delivery.
        NSUInteger __block previewUpdates = 0;
        double __block displayedWidth = 0;
        const NSUInteger anchorPage = profile.page;
        auto *handlers = &handlerMs;
        auto *times = &eventTimes;
        QString error;
        // Capture density only has to resolve page content and frame cadence;
        // full backing scale copies four times the pixels and caps delivery.
        auto captured = captureScroll(
            pdf, steps, .5,
            ^(int step) {
              const double start = hostSeconds();
              times->push_back(start);
              const NSEventPhase phase = step == 0 ? NSEventPhaseBegan
                                         : step == steps - 1
                                             ? NSEventPhaseEnded
                                             : NSEventPhaseChanged;
              sendPinch(pdf, point, perStep - 1, phase);
              handlers->push_back((hostSeconds() - start) * 1000);
              for (NSView *child in pdf.superview.subviews) {
                  if (![NSStringFromClass(child.class)
                          isEqual:@"ResizePreview"])
                      continue;
                  const NSRect composed =
                      [(ResizePreview *)child frameForPageAtIndex:anchorPage];
                  if (composed.size.width > 0 &&
                      composed.size.width != displayedWidth) {
                      displayedWidth = composed.size.width;
                      ++previewUpdates;
                  }
                  break;
              }
              if (step != steps - 1) return;
              endedAt = hostSeconds();
              // The commit lays out PDFKit once and then waits for the
              // handoff, so measure both as one settle latency.
              settlePoll =
                  [NSTimer scheduledTimerWithTimeInterval:.005
                                                  repeats:YES
                                                    block:^(NSTimer *timer) {
                                                      if (!nativeSettled(pdf))
                                                          return;
                                                      settledAt = hostSeconds();
                                                      [timer invalidate];
                                                    }];
            },
            error, 1.0 / inputRate, inputRate);
        [settlePoll invalidate];
        QVERIFY2(captured, qPrintable(error));
        QVERIFY(!eventTimes.empty());

        if (!settledAt && waitFor(
                              [pdf, target] {
                                  return std::abs(pdf.scaleFactor - target) <
                                             .005 &&
                                         nativeSettled(pdf);
                              },
                              3000))
            settledAt = hostSeconds();

        double longestEventGap = 0;
        for (size_t i = 1; i < eventTimes.size(); ++i)
            longestEventGap =
                std::max(longestEventGap, eventTimes[i] - eventTimes[i - 1]);

        std::lock_guard lock(captured->mutex);
        const auto &frames = captured->frames;
        QVERIFY2(!frames.empty(), "Capture must present zoom frames");
        // The commit runs inside the held release event and lays PDFKit out
        // once, so frame cadence is measured while the gesture is moving; the
        // commit and handoff are reported separately below.
        const double windowStart = eventTimes.front();
        const double windowEnd = eventTimes.back();
        int movingFrames = 0;
        int blankFrames = 0;
        double previousTime = 0;
        const QImage *previous = nullptr;
        std::vector<double> frameGaps;
        for (size_t i = 0; i < frames.size(); ++i) {
            const double time = captured->times[i];
            if (time < windowStart || time > windowEnd) continue;
            ++movingFrames;
            if (previous && frames[i] == *previous) continue;
            if (previous) frameGaps.push_back(time - previousTime);
            previous = &frames[i];
            previousTime = time;
            // Missing page content during the gesture is what the preview
            // exists to prevent.
            int ink = 0;
            for (int y = frames[i].height() / 10;
                 y < frames[i].height() * 9 / 10; y += 2)
                for (int x = frames[i].width() / 8;
                     x < frames[i].width() * 7 / 8; x += 2) {
                    const int value = qGray(frames[i].pixel(x, y));
                    ink += profile.inverted ? value > 64 : value < 191;
                }
            if (ink < 30) ++blankFrames;
        }
        std::sort(frameGaps.begin(), frameGaps.end());
        // The release event is not movement input: it commits the gesture and
        // lays PDFKit out once, so keep it out of the per-sample percentiles.
        const double commitInputMs = handlerMs.back();
        std::vector<double> movementMs(handlerMs.begin(), handlerMs.end() - 1);
        std::sort(movementMs.begin(), movementMs.end());
        const double inputP95 = percentile(movementMs, .95);
        const double inputMax = percentile(movementMs, 1);
        const double gapP50 = percentile(frameGaps, .50);
        const double gapP99 = percentile(frameGaps, .99);
        const double gapMax = percentile(frameGaps, 1);
        const double gestureSeconds =
            windowEnd > windowStart ? windowEnd - windowStart : 0;
        const double framesPerSecond =
            gestureSeconds ? movingFrames / gestureSeconds : 0;
        const double previewFramesPerSecond =
            gestureSeconds ? previewUpdates / gestureSeconds : 0;
        const double commitMs = settledAt ? (settledAt - endedAt) * 1000 : -1;
        std::vector<double> sortedFrames = zoomFrameMs;
        std::sort(sortedFrames.begin(), sortedFrames.end());
        const double frameP50 = percentile(sortedFrames, .50);
        const double frameP95 = percentile(sortedFrames, .95);
        const double frameMax = percentile(sortedFrames, 1);
        qInfo() << "ACCEPTANCE pinch profile/page/from/to/frames/fps/preview "
                   "fps/frame p50 p95 max ms/input p50 p95 max ms/commit input "
                   "ms/gap p50 p99 max ms/blank frames/event gap max/commit "
                   "settle ms"
                << profile.name << profile.page << profile.from << profile.to
                << movingFrames << framesPerSecond << previewFramesPerSecond
                << frameP50 << frameP95 << frameMax
                << percentile(movementMs, .5) << inputP95 << inputMax
                << commitInputMs << gapP50 << gapP99 << gapMax << blankFrames
                << longestEventGap << commitMs;

        QVERIFY2(movingFrames >= 15, "Capture must cover the whole pinch");
        QVERIFY2(frameGaps.size() >= 10,
                 "The zoom preview must present changed frames");
        QVERIFY2(blankFrames == 0, "Page content disappears during the pinch");
        QVERIFY2(longestEventGap < .1, "Pinch input stalls the main thread");
        QVERIFY2(inputP95 <= 2, "Pinch handling exceeds 2 ms p95");
        // The preview must track the display every interval. ScreenCaptureKit
        // delivers about two thirds of those frames, so the captured gaps are
        // an upper bound: two missed captures are still a dropped frame.
        QVERIFY2(previewFramesPerSecond >= displayRate * .9,
                 "The composed zoom preview does not track the display");
        QVERIFY2(gapP99 <= 2.5 * frameInterval,
                 "Captured zoom frames miss display intervals");
        QVERIFY2(gapMax <= 4 * frameInterval + .002, "Zoom frames stall");
        QVERIFY2(commitInputMs <= 500,
                 "The pinch commit blocks the main thread");
        QVERIFY2(commitMs >= 0 && commitMs <= 1000,
                 "Pinch commit or handoff stalled");
        QVERIFY2(std::abs(pdf.scaleFactor - profile.to) < .01,
                 "The pinch did not apply its final scale");
        QCOMPARE(tab->view()->captureState().zoom.mode, ZoomMode::Manual);
        QVERIFY(waitForNativeSettled(pdf));
    }
}
