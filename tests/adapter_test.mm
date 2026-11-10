#include "main_window.h"
#include "pdf_view.h"

#include <QAction>
#include <QCryptographicHash>
#include <QFile>
#include <QSignalSpy>
#include <QSpinBox>
#include <QTabWidget>
#include <QTemporaryDir>
#include <QTest>
#include <QVBoxLayout>

#import <AppKit/AppKit.h>
#import <PDFKit/PDFKit.h>

namespace {
QByteArray fixture() {
    QList<QByteArray> objects{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 12 0 R /PageLabels << /Nums "
        "[0 << /S /r >> 2 << /S /D /St 20 >>] >> >>",
        "<< /Type /Pages /Count 4 /Kids [3 0 R 4 0 R 5 0 R 6 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Resources << "
        "/Font << /F1 7 0 R >> >> /Contents 8 0 R /Annots [9 0 R 11 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Resources << "
        "/Font << /F1 7 0 R >> >> /Contents 8 0 R >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /CropBox [20 30 "
        "520 730] /Rotate 90 /Resources << /Font << /F1 7 0 R >> >> /Contents "
        "8 0 R >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Resources << "
        "/Font << /F1 7 0 R >> >> /Contents 8 0 R >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        "", // Contents filled below.
        "<< /Type /Annot /Subtype /Link /Rect [50 600 300 650] /Dest [6 0 R "
        "/XYZ 70 650 1.5] >>",
        "<< /Type /Annot /Subtype /Link /Rect [350 600 550 650] /A << /S "
        "/GoToR /F (other.pdf) /D [0 /Fit] >> >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (field) /Rect [50 500 200 "
        "550] /V (readonly) >>",
        "<< /Type /Outlines /First 13 0 R /Last 13 0 R /Count 1 >>",
        "<< /Title (Last section) /Parent 12 0 R /Dest [6 0 R /XYZ 70 650 1.5] "
        ">>"};
    objects[3].replace("/Contents 8 0 R", "/Contents 8 0 R /Annots [11 0 R]");
    objects[2].replace("9 0 R 11", "9 0 R 10 0 R 11");
    QByteArray content =
        "BT /F1 24 Tf 50 700 Td (Adapter fixture text) Tj ET\n";
    objects[7] = "<< /Length " + QByteArray::number(content.size()) +
                 " >>\nstream\n" + content + "endstream";
    QByteArray pdf = "%PDF-1.7\n";
    QList<int> offsets{0};
    for (int i = 0; i < objects.size(); ++i) {
        offsets.append(pdf.size());
        pdf +=
            QByteArray::number(i + 1) + " 0 obj\n" + objects[i] + "\nendobj\n";
    }
    int xref = pdf.size();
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
PDFView *findPdf(NSView *root) {
    if ([root isKindOfClass:[PDFView class]]) return (PDFView *)root;
    for (NSView *child in root.subviews)
        if (auto *found = findPdf(child)) return found;
    return nil;
}
PDFView *native(PdfView *view) {
    auto *host =
        (__bridge NSView *)(reinterpret_cast<void *>(view->window()->winId()));
    return findPdf(host);
}
void clickLink(PDFView *view, NSEventModifierFlags modifiers,
               NSPoint pagePoint = NSMakePoint(100, 625)) {
    PDFPage *page = [view.document pageAtIndex:0];
    NSPoint point = [view convertPoint:pagePoint fromPage:page];
    point = [view convertPoint:point toView:nil];
    NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                       location:point
                                  modifierFlags:modifiers
                                      timestamp:0
                                   windowNumber:view.window.windowNumber
                                        context:nil
                                    eventNumber:1
                                     clickCount:1
                                       pressure:1];
    [view mouseDown:down];
    NSEvent *up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp
                                     location:point
                                modifierFlags:modifiers
                                    timestamp:0
                                 windowNumber:view.window.windowNumber
                                      context:nil
                                  eventNumber:2
                                   clickCount:1
                                     pressure:0];
    [view mouseUp:up];
}
} // namespace

class AdapterTest : public QObject {
    Q_OBJECT
  private slots:
    void keyboard() {
        QTemporaryDir temp;
        const QString path = temp.filePath("keys.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture());
        file.close();
        MainWindow window;
        window.show();
        window.activateWindow();
        window.raise();
        QVERIFY(window.openFile(path));
        auto *view = window.findChild<PdfView *>();
        QVERIFY(view);
        QTRY_VERIFY(view->isReady());
        QTRY_VERIFY(window.isActiveWindow());
        PDFView *pdf = native(view);
        QVERIFY(pdf);
        view->focusDocument();
        pdf.currentSelection =
            [[pdf.document pageAtIndex:0] selectionForRange:NSMakeRange(0, 7)];
        [[NSPasteboard generalPasteboard] clearContents];
        auto key = [&](NSString *text, unsigned short code) {
            NSEvent *event =
                [NSEvent keyEventWithType:NSEventTypeKeyDown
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
        auto *page = window.findChild<QSpinBox *>();
        page->setFocus();
        QTRY_VERIFY(page->hasFocus());
        clickLink(pdf, 0);
        QTRY_VERIFY(!page->hasFocus());
        QTRY_COMPARE(page->value(), 4);
    }
    void foundation() {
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
        QCOMPARE(revision->pageLabels(),
                 QVector<QString>({"i", "ii", "20", "21"}));
        QCOMPARE(revision->outline().size(), 1);
        QCOMPARE(revision->outline()[0].destination->anchor.page, 3);
        QCOMPARE(revision->outline()[0].destination->zoom->factor, 1.5);

        QWidget first, second;
        first.resize(620, 500);
        second.resize(720, 550);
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
        first.show();
        second.show();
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

        ViewState target{{1, {0.1, 0.35}},
                         {ZoomMode::Manual, 1.5},
                         AppearanceMode::Inverted};
        a->restoreState(target);
        QTRY_COMPARE(a->captureState().anchor.page, 1);
        QTRY_VERIFY(std::abs(a->captureState().anchor.position.y() - 0.35) <
                    0.02);
        QCOMPARE(a->captureState().appearance, AppearanceMode::Inverted);
        QCOMPARE(b->captureState().anchor.page, 0);
        QVERIFY(std::abs(b->scaleFactor() - 1.5) > 0.1);
        auto captured = a->captureState();
        a->setInverted(true);
        a->setInverted(false);
        QCOMPARE(a->captureState().anchor.position, captured.anchor.position);
        QCOMPARE(a->scaleFactor(), captured.zoom.factor);
        a->restoreState({{2, {0.2, 0.15}},
                         {ZoomMode::Manual, 2.0},
                         AppearanceMode::Normal});
        QTRY_COMPARE(a->captureState().anchor.page, 2);
        QTRY_VERIFY(std::abs(a->captureState().anchor.position.y() - 0.15) <
                    0.02);
        captured = a->captureState();
        a->restoreState(captured);
        QTest::qWait(30);
        QVERIFY((a->captureState().anchor.position - captured.anchor.position)
                    .manhattanLength() < 0.02);

        a->fitWidth();
        QTRY_COMPARE(a->captureState().zoom.mode, ZoomMode::FitWidth);
        const double oldScale = a->scaleFactor();
        first.resize(920, 500);
        QTRY_VERIFY(a->scaleFactor() > oldScale + 0.1);
        a->setZoom({ZoomMode::FitPage, 1});
        QTRY_COMPARE(a->captureState().zoom.mode, ZoomMode::FitPage);
        // A native gesture's scale notification must enter Manual mode.
        na.scaleFactor = 1.25;
        QTRY_COMPARE(a->captureState().zoom.mode, ZoomMode::Manual);
        QCOMPARE(a->scaleFactor(), 1.25);

        a->restoreState(
            {{0, {}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
        QTRY_COMPARE(a->captureState().anchor.page, 0);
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
        first.activateWindow();
        first.raise();
        QTRY_VERIFY(first.isActiveWindow());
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
            QCryptographicHash::hash(file.readAll(),
                                     QCryptographicHash::Sha256),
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
};
QTEST_MAIN(AdapterTest)
#include "adapter_test.moc"
