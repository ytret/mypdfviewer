#include "../support/settings_reading_checks.h"
#include "app/application_controller.h"
#include "documents/document_registry.h"
#include "main_window.h"
#include "pdf_view.h"
#include "ui/tab_controller.h"
#include <QAbstractScrollArea>
#include <QClipboard>
#include <QCursor>
#include <QElapsedTimer>
#include <QFile>
#include <QFileInfo>
#include <QLineEdit>
#include <QScrollBar>
#include <QSignalSpy>
#include <QSplitter>
#include <QTemporaryDir>
#include <QTest>
#include <QTreeView>
#include <ctime>

namespace {
QByteArray fixture(const QList<QByteArray> &streams, bool mixedSizes = false) {
    QList<QByteArray> objects = {
        "<< /Type /Catalog /Pages 2 0 R /Outlines 11 0 R /PageLabels 13 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 600] /Resources << "
        "/Font << /F1 6 0 R >> >> /Contents 7 0 R /Annots [10 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 600] /Resources << "
        "/Font << /F1 6 0 R >> >> /Contents 8 0 R >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 600] /Resources << "
        "/Font << /F1 6 0 R >> >> /Contents 9 0 R >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding "
        "/WinAnsiEncoding >>",
        "<< /Length " + QByteArray::number(streams[0].size()) +
            " >>\nstream\n" + streams[0] + "endstream",
        "<< /Length " + QByteArray::number(streams[1].size()) +
            " >>\nstream\n" + streams[1] + "endstream",
        "<< /Length " + QByteArray::number(streams[2].size()) +
            " >>\nstream\n" + streams[2] + "endstream",
        "<< /Type /Annot /Subtype /Link /Rect [30 350 130 400] /Dest [5 0 R "
        "/XYZ 0 450 0] >>",
        "<< /Type /Outlines /First 12 0 R /Last 12 0 R /Count 1 >>",
        "<< /Title (Chapter Three) /Parent 11 0 R /Dest [5 0 R /XYZ 0 450 0] "
        ">>",
        "<< /Nums [0 << /S /r >>] >>"};

    if (mixedSizes) objects[3].replace("[0 0 300 600]", "[0 0 600 300]");
    QByteArray bytes = "%PDF-1.7\n";
    QList<int> offsets;

    for (int i = 0; i < objects.size(); ++i) {
        offsets.append(bytes.size());
        bytes +=
            QByteArray::number(i + 1) + " 0 obj\n" + objects[i] + "\nendobj\n";
    }

    const int xref = bytes.size();
    bytes += "xref\n0 " + QByteArray::number(objects.size() + 1) +
             "\n0000000000 65535 f \n";

    for (int offset : offsets)
        bytes +=
            QByteArray::number(offset).rightJustified(10, '0') + " 00000 n \n";
    bytes += "trailer\n<< /Size " + QByteArray::number(objects.size() + 1) +
             " /Root 1 0 R >>\nstartxref\n" + QByteArray::number(xref) +
             "\n%%EOF\n";

    return bytes;
}

QByteArray fixture(bool mixedSizes = false) {
    const QByteArray stream = "BT /F1 20 Tf 30 550 Td (Hello Arch Linux) Tj "
                              "ET\n1 0 0 rg 30 450 100 50 re f\n";
    return fixture({stream, stream, stream}, mixedSizes);
}

QByteArray textStream(const QByteArray &text, bool decorate = true) {
    QByteArray stream = "BT /F1 20 Tf 30 550 Td (" + text + ") Tj ET\n";
    if (decorate) stream += "1 0 0 rg 30 450 100 50 re f\n";
    return stream;
}
bool writePdf(const QString &path, const QByteArray &bytes) {
    QFile file(path);
    return file.open(QIODevice::WriteOnly) && file.write(bytes) == bytes.size();
}
bool copyTree(const QString &from, const QString &to) {
    QDir source(from);
    if (!source.exists() || !QDir().mkpath(to)) return false;
    for (const auto &entry : source.entryInfoList(QDir::Dirs | QDir::Files |
                                                  QDir::NoDotAndDotDot)) {
        const auto target = to + '/' + entry.fileName();
        if (entry.isDir()) {
            if (!copyTree(entry.filePath(), target)) return false;
        } else if (!QFile::copy(entry.filePath(), target)) {
            return false;
        }
    }
    return true;
}
} // namespace

class LinuxAdapterTest : public QObject {
    Q_OBJECT
  private slots:
    void settingsReading() { checkSettingsReading(fixture()); }
    void metadataAndFailure() {
        QString error;
        auto revision = preparePdfDocumentBytes(fixture(), 42, error);
        QVERIFY2(revision, qPrintable(error));
        QCOMPARE(revision->revision(), 42u);
        QCOMPARE(revision->pageCount(), 3);
        QCOMPARE(revision->pageLabels(), (QVector<QString>{"i", "ii", "iii"}));
        QCOMPARE(revision->outline().size(), 1);
        const auto &chapter = revision->outline().first();
        QCOMPARE(chapter.title, "Chapter Three");
        QVERIFY(chapter.destination);
        QCOMPARE(chapter.destination->anchor.page, 2);
        QVERIFY(std::abs(chapter.destination->anchor.position.y() - .25) < .01);
        QVERIFY(!preparePdfDocumentBytes("not a PDF", 43, error));
        QVERIFY(!error.isEmpty());

        auto view = createPdfView();
        QVERIFY(view->attachRevision(revision, error));
        QVERIFY(error.isEmpty());
        QVERIFY(!view->attachRevision({}, error));
        QCOMPARE(view->revision(), revision);

        auto broken = std::make_shared<PdfDocument>(44, QByteArray("bad"),
                                                    QVector<QString>{"1"},
                                                    QVector<OutlineNode>{});
        QVERIFY(!view->attachRevision(broken, error));
        QCOMPARE(view->revision(), revision);

        QVERIFY(!view->navigate({{3, {}}, {}}));
        QVERIFY(!view->navigate({{-1, {}}, {}}));
    }
    void textSearch() {
        QTemporaryDir temp;
        const auto path = temp.filePath("search.pdf");
        const auto bytes = fixture({textStream("Hello hello HELLO"),
                                    textStream("Hello hello HELLO"),
                                    textStream("Hello hello HELLO")});
        QVERIFY(writePdf(path, bytes));

        QString error;
        auto revision = preparePdfDocumentBytes(bytes, 70, error);
        QVERIFY2(revision, qPrintable(error));
        auto view = createPdfView();
        QVERIFY(view->supportsTextSearch());
        QVERIFY(view->attachRevision(revision, error));

        QVector<SearchResult> results;
        bool finished = false;
        bool truncated = false;
        QString failure;
        connect(view.get(), &PdfView::searchResultsAdded, this,
                [&](const QVector<SearchResult> &batch) { results += batch; });
        connect(view.get(), &PdfView::searchFinished, this, [&](bool value) {
            finished = true;
            truncated = value;
        });
        connect(view.get(), &PdfView::searchFailed, this,
                [&](const QString &message) { failure = message; });

        SearchRequest request;
        request.pattern = "Hello";
        request.matchCase = true;
        request.originPage = 0;
        view->startSearch(request);
        QTRY_VERIFY(finished || !failure.isEmpty());
        QVERIFY2(failure.isEmpty(), qPrintable(failure));
        QCOMPARE(results.size(), 3);
        QCOMPARE(results[0].page, 0);
        QCOMPARE(results[0].indexOnPage, 0);
        QVERIFY(results[0].contextBefore.isEmpty());
        QVERIFY(results[0].contextAfter.contains("hello"));
        QVERIFY(!truncated);

        results.clear();
        finished = false;
        request.matchCase = false;
        view->startSearch(request);
        QTRY_VERIFY(finished || !failure.isEmpty());
        QVERIFY2(failure.isEmpty(), qPrintable(failure));
        QCOMPARE(results.size(), 9);
        for (int page = 0; page < 3; ++page) {
            QCOMPARE(results[page * 3 + 0].indexOnPage, 0);
            QCOMPARE(results[page * 3 + 1].indexOnPage, 1);
            QCOMPARE(results[page * 3 + 2].indexOnPage, 2);
        }

        // Text extraction uses the PDF's character mapping; a WinAnsi octal
        // escape and a phrase split across a line break exercise the per-page
        // limits of the literal matcher.
        const auto unicodeBytes =
            fixture({textStream("Caf\351"), textStream("line one\nline two"),
                     textStream("")});
        const auto unicodeRevision =
            preparePdfDocumentBytes(unicodeBytes, 72, error);
        QVERIFY2(unicodeRevision, qPrintable(error));
        auto unicodeView = createPdfView();
        QVERIFY(unicodeView->attachRevision(unicodeRevision, error));
        QVector<SearchResult> unicodeResults;
        bool unicodeFinished = false;
        QString unicodeFailure;
        connect(unicodeView.get(), &PdfView::searchResultsAdded, this,
                [&](const QVector<SearchResult> &batch) {
                    unicodeResults += batch;
                });
        connect(unicodeView.get(), &PdfView::searchFinished, this,
                [&](bool) { unicodeFinished = true; });
        connect(unicodeView.get(), &PdfView::searchFailed, this,
                [&](const QString &message) { unicodeFailure = message; });

        SearchRequest unicodeRequest;
        unicodeRequest.pattern = QStringLiteral("Café");
        unicodeRequest.matchCase = true;
        unicodeView->startSearch(unicodeRequest);
        QTRY_VERIFY(unicodeFinished || !unicodeFailure.isEmpty());
        QVERIFY2(unicodeFailure.isEmpty(), qPrintable(unicodeFailure));
        QCOMPARE(unicodeResults.size(), 1);
        QCOMPARE(unicodeResults[0].page, 0);

        unicodeResults.clear();
        unicodeFinished = false;
        unicodeRequest.pattern = "one line";
        unicodeRequest.matchCase = false;
        unicodeView->startSearch(unicodeRequest);
        QTRY_VERIFY(unicodeFinished || !unicodeFailure.isEmpty());
        QVERIFY2(unicodeFailure.isEmpty(), qPrintable(unicodeFailure));
        QVERIFY(unicodeResults.isEmpty());

        results.clear();
        finished = false;
        request.pattern.clear();
        view->startSearch(request);
        QTRY_VERIFY(finished);
        QVERIFY(results.isEmpty());

        // A new search cancels and joins the previous worker before starting.
        results.clear();
        finished = false;
        request.pattern = "x";
        request.maxResults = 1000;
        request.matchCase = true;
        view->startSearch(request);
        request.pattern = "Hello";
        view->startSearch(request);
        QTRY_VERIFY(finished || !failure.isEmpty());
        QVERIFY2(failure.isEmpty(), qPrintable(failure));
        QCOMPARE(results.size(), 3);
    }
    void searchHighlightAndReveal() {
        QTemporaryDir temp;
        const auto bytes = fixture();
        QString error;
        const auto revision = preparePdfDocumentBytes(bytes, 73, error);
        QVERIFY2(revision, qPrintable(error));
        auto view = createPdfView();
        view->resize(640, 480);
        QVERIFY(view->attachRevision(revision, error));
        view->show();
        auto *area = view->findChild<QAbstractScrollArea *>();
        QVERIFY(area);
        view->restoreState(
            {{0, {}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
        QTest::qWait(30);

        QVector<SearchResult> results;
        bool finished = false;
        connect(view.get(), &PdfView::searchResultsAdded, this,
                [&](const QVector<SearchResult> &batch) { results += batch; });
        connect(view.get(), &PdfView::searchFinished, this,
                [&](bool) { finished = true; });
        SearchRequest request;
        request.pattern = "Hello";
        view->startSearch(request);
        QTRY_VERIFY(finished);
        QCOMPARE(results.size(), 3);

        view->setCurrentSearchResult(results[2].id, true);
        QTRY_COMPARE(view->captureState().anchor.page, 2);

        view->setCurrentSearchResult(results[0].id, true);
        QTRY_COMPARE(view->captureState().anchor.page, 0);
        area->viewport()->repaint();
        const auto highlighted = area->viewport()->grab().toImage();

        // Clearing search removes highlights without disturbing selection.
        view->clearSearch();
        area->viewport()->repaint();
        QTRY_VERIFY(area->viewport()->grab().toImage() != highlighted);
    }
    void searchCap() {
        QString error;
        QVector<SearchResult> results;
        bool finished = false;
        bool truncated = false;
        const auto run = [&](const QByteArray &text, int cap) {
            const auto revision = preparePdfDocumentBytes(
                fixture({textStream(text), textStream(""), textStream("")}), 71,
                error);
            QVERIFY2(revision, qPrintable(error));
            auto view = createPdfView();
            QVERIFY(view->attachRevision(revision, error));
            results.clear();
            finished = false;
            truncated = false;
            connect(
                view.get(), &PdfView::searchResultsAdded, this,
                [&](const QVector<SearchResult> &batch) { results += batch; });
            connect(view.get(), &PdfView::searchFinished, this,
                    [&](bool value) {
                        finished = true;
                        truncated = value;
                    });
            SearchRequest request;
            request.pattern = "x";
            request.maxResults = cap;
            view->startSearch(request);
            QTRY_VERIFY(finished);
        };

        run(QByteArray(1000, 'x'), 1000);
        QCOMPARE(results.size(), 1000);
        QVERIFY(!truncated);

        run(QByteArray(1001, 'x'), 1000);
        QCOMPARE(results.size(), 1000);
        QVERIFY(truncated);
    }
    void outlineFilterDebounce() {
        QTemporaryDir temp;
        const auto path = temp.filePath("filter.pdf");
        QVERIFY(writePdf(path, fixture()));

        ApplicationController app;
        app.startPersistence(temp.filePath("state"));
        auto *tab = app.openFile(path);
        QVERIFY(tab && tab->isLoaded());
        auto *search = tab->findChild<QLineEdit *>();
        auto *tree = tab->findChild<QTreeView *>();
        QVERIFY(search && tree);
        QCOMPARE(tree->model()->rowCount(), 1);

        // Keystrokes settle together instead of rebuilding the filtered
        // outline for every character.
        QTest::keyClicks(search, "zzz");
        QCOMPARE(tree->model()->rowCount(), 1);
        QTRY_COMPARE(tree->model()->rowCount(), 0);

        // Escape clears immediately instead of waiting for the debounce.
        QTest::keyClick(search, Qt::Key_Escape);
        QCOMPARE(search->text(), QString());
        QCOMPARE(tree->model()->rowCount(), 1);
    }
    void preparedGeometryHandoff() {
        QString error;
        // Mixed sizes: page two is landscape. Its measurements are handed to
        // the view that attaches this revision.
        const auto mixed = preparePdfDocumentBytes(fixture(true), 60, error);
        QVERIFY2(mixed, qPrintable(error));

        auto prepared = createPdfView();
        prepared->resize(640, 480);
        QVERIFY(prepared->attachRevision(mixed, error));
        prepared->show();
        auto *preparedArea = prepared->findChild<QAbstractScrollArea *>();
        QVERIFY(preparedArea);
        QTest::qWait(20);
        const int mixedHeight = preparedArea->verticalScrollBar()->maximum();
        const int mixedWidth = preparedArea->horizontalScrollBar()->maximum();
        QVERIFY(mixedHeight > 0);

        // A portrait revision attached without being prepared must measure
        // its own pages rather than inherit the prepared landscape geometry.
        const auto portrait = std::make_shared<const PdfDocument>(
            61, fixture(), QVector<QString>{"1", "2", "3"},
            QVector<OutlineNode>{});
        auto measured = createPdfView();
        measured->resize(640, 480);
        QVERIFY(measured->attachRevision(portrait, error));
        measured->show();
        auto *measuredArea = measured->findChild<QAbstractScrollArea *>();
        QVERIFY(measuredArea);
        QTest::qWait(20);
        QVERIFY(measuredArea->verticalScrollBar()->maximum() != mixedHeight ||
                measuredArea->horizontalScrollBar()->maximum() != mixedWidth);

        // Restoring the prepared revision still reuses the same measurements,
        // including for a second view of the same revision.
        auto again = createPdfView();
        again->resize(640, 480);
        QVERIFY(again->attachRevision(mixed, error));
        again->show();
        auto *againArea = again->findChild<QAbstractScrollArea *>();
        QVERIFY(againArea);
        QTest::qWait(20);
        QCOMPARE(againArea->verticalScrollBar()->maximum(), mixedHeight);
        QCOMPARE(againArea->horizontalScrollBar()->maximum(), mixedWidth);
    }
    void readingAndRendering() {
        QString error;
        auto revision = preparePdfDocumentBytes(fixture(), 1, error);
        auto view = createPdfView();
        view->resize(640, 480);
        QVERIFY(view->attachRevision(revision, error));
        view->show();
        auto *area = view->findChild<QAbstractScrollArea *>();
        QVERIFY(area);
        QTRY_VERIFY(area->verticalScrollBar()->maximum() > 1000);
        view->restoreState({{1, {.1, .25}},
                            {ZoomMode::Manual, 1.5},
                            AppearanceMode::FollowSystem});
        QTRY_COMPARE(view->captureState().anchor.page, 1);
        QTRY_VERIFY(std::abs(view->captureState().anchor.position.y() - .25) <
                    .01);
        QCOMPARE(view->captureState().zoom.factor, 1.5);
        view->resize(800, 600);
        QTest::qWait(20);
        QVERIFY(std::abs(view->captureState().anchor.position.y() - .25) < .01);

        // The latest request wins, even if restoration has been queued.
        view->restoreState(
            {{0, {}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
        QVERIFY(view->navigate({{1, {0, .2}}, {}}));
        QTest::qWait(20);
        QCOMPARE(view->captureState().anchor.page, 1);
        QVERIFY(std::abs(view->captureState().anchor.position.y() - .2) < .01);
        area->verticalScrollBar()->setValue(0);
        view->restoreState(
            {{0, {}}, {ZoomMode::Manual, 1}, AppearanceMode::FollowSystem});
        QTest::qWait(20);
        view->setInverted(false);
        const auto normal = area->viewport()->grab().toImage();
        view->setInverted(true);
        const auto inverted = area->viewport()->grab().toImage();
        QCOMPARE(view->captureState().appearance, AppearanceMode::FollowSystem);

        // The center of page one is blank white; inversion must affect its
        // pixels.
        const int x = normal.width() / 2;
        QVERIFY(normal.pixelColor(x, 250).lightness() > 240);
        QVERIFY(inverted.pixelColor(x, 250).lightness() < 15);
        view->setZoom({ZoomMode::FitWidth, 1});
        QTest::qWait(20);
        const auto oldZoom = view->captureState().zoom.factor;
        view->resize(1000, 600);
        QTRY_VERIFY(view->captureState().zoom.factor > oldZoom);

        // Internal links preserve modifiers for the shell's duplicate-tab
        // action.
        view->restoreState(
            {{0, {}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
        QTest::qWait(20);
        QSignalSpy links(view.get(), &PdfView::navigationRequested);
        const int left = (area->viewport()->width() - 400) / 2;
        QTest::mouseClick(area->viewport(), Qt::LeftButton, Qt::ControlModifier,
                          QPoint(left + 80, 300));
        QCOMPARE(links.size(), 1);
        const auto destination = qvariant_cast<Destination>(links[0][0]);
        QCOMPARE(destination.anchor.page, 2);
        QVERIFY(qAbs(destination.anchor.position.y() - 0.25) < 0.001);
        QCOMPARE(qvariant_cast<Qt::KeyboardModifiers>(links[0][1]),
                 Qt::ControlModifier);
        QCOMPARE(area->viewport()->cursor().shape(), Qt::ClosedHandCursor);
        auto *vertical = area->verticalScrollBar();
        const int beforePan = vertical->value();

        // Dragging from a link pans the page without following the link.
        QTest::mousePress(area->viewport(), Qt::LeftButton, {},
                          QPoint(left + 80, 300));
        QTest::mouseMove(area->viewport(), QPoint(left + 80, 220));
        QTest::mouseRelease(area->viewport(), Qt::LeftButton, {},
                            QPoint(left + 80, 220));
        QCOMPARE(vertical->value(), beforePan + 80);
        QCOMPARE(links.size(), 1);
        vertical->setValue(beforePan);

        // Drag over the text and exercise the shared Copy action.
        view->setPointerTool(PointerTool::SelectText);
        QCOMPARE(area->viewport()->cursor().shape(), Qt::IBeamCursor);
        QTest::mousePress(area->viewport(), Qt::LeftButton, {},
                          QPoint(left + 44, 55));
        QTest::mouseMove(area->viewport(), QPoint(left + 230, 55));
        QTest::mouseRelease(area->viewport(), Qt::LeftButton, {},
                            QPoint(left + 230, 55));
        view->copySelection();
        QVERIFY(QApplication::clipboard()->text().contains("Hello"));
        QCOMPARE(vertical->value(), beforePan);
    }
    void resizePreviewAndRefinement() {
        QString error;
        const auto revision = preparePdfDocumentBytes(fixture(), 1, error);
        QVERIFY(revision);
        auto view = createPdfView();
        view->resize(640, 480);
        QVERIFY(view->attachRevision(revision, error));
        view->show();
        view->restoreState(
            {{0, {}}, {ZoomMode::FitWidth, 1}, AppearanceMode::Normal});
        auto *area = view->findChild<QAbstractScrollArea *>();
        QTest::qWait(180);
        const auto initial = area->viewport()->grab().toImage();
        QVERIFY(initial.pixelColor(100, 250).red() > 240);
        QVERIFY(initial.pixelColor(100, 250).green() < 15);

        // Exercise a stream of live resize events, including height changes.
        for (int i = 0; i < 12; ++i) {
            view->resize(650 + i * 13, 480 + i % 3);
            QCoreApplication::processEvents();
            area->viewport()->grab();
        }

        QCoreApplication::processEvents();
        const auto preview = area->viewport()->grab().toImage();

        // Cached page content remains visible while the viewport is changing.
        QVERIFY(preview.pixelColor(100, 300).red() > 240);
        QVERIFY(preview.pixelColor(100, 300).green() < 15);
        QCOMPARE(view->captureState().anchor.page, 0);
        QVERIFY(std::abs(view->captureState().anchor.position.y()) < .01);
        QTest::qWait(180);
        const auto refined = area->viewport()->grab().toImage();

        // Text is rerasterized after the drag, replacing the scaled preview.
        QVERIFY(refined != preview);
        auto reference = createPdfView();
        reference->resize(view->size());
        QVERIFY(reference->attachRevision(revision, error));
        reference->show();
        reference->restoreState(view->captureState());
        QTest::qWait(180);
        QCOMPARE(refined, reference->findChild<QAbstractScrollArea *>()
                              ->viewport()
                              ->grab()
                              .toImage());

        // An appearance change during the debounce must not reuse old colors.
        view->resize(850, 500);
        view->setInverted(true);
        QTest::qWait(180);
        const auto inverted = area->viewport()->grab().toImage();
        QVERIFY(inverted.pixelColor(100, 350).red() < 15);
        QVERIFY(inverted.pixelColor(100, 350).green() > 240);
    }
    void mixedPageGeometry_data() {
        QTest::addColumn<ZoomMode>("mode");
        QTest::newRow("manual") << ZoomMode::Manual;
        QTest::newRow("fit-width") << ZoomMode::FitWidth;
        QTest::newRow("fit-page") << ZoomMode::FitPage;
    }
    void mixedPageGeometry() {
        QFETCH(ZoomMode, mode);
        QString error;
        auto view = createPdfView();
        view->resize(640, 480);
        QVERIFY(view->attachRevision(
            preparePdfDocumentBytes(fixture(true), 1, error), error));
        view->show();

        for (int page : {1, 2, 0}) {
            view->restoreState(
                {{page, {0, .15}}, {mode, 1}, AppearanceMode::Normal});
            QTest::qWait(20);

            for (const QSize size :
                 {QSize(700, 520), QSize(780, 510), QSize(640, 480)}) {
                view->resize(size);
                QTest::qWait(20);
                QCOMPARE(view->captureState().anchor.page, page);
                const auto y = view->captureState().anchor.position.y();
                if (mode == ZoomMode::FitPage && page == 2) {
                    // The scrollbar clamps at the document's end when the
                    // entire final page fits; only its top margin is visible.
                    QVERIFY(y >= -.05 && y <= .15);
                } else
                    QVERIFY(std::abs(y - .15) < .01);
            }
        }
    }

    void documentKeys() {
        QString error;
        auto view = createPdfView();
        view->resize(640, 480);
        QVERIFY(view->attachRevision(
            preparePdfDocumentBytes(fixture(), 1, error), error));
        view->show();
        view->restoreState(
            {{0, {}}, {ZoomMode::Manual, 2}, AppearanceMode::Normal});
        auto *area = view->findChild<QAbstractScrollArea *>();
        QVERIFY(area);
        auto *vertical = area->verticalScrollBar();
        auto *horizontal = area->horizontalScrollBar();
        QTRY_VERIFY(vertical->maximum() > 1000);
        QTRY_VERIFY(horizontal->maximum() >= 140);
        QCOMPARE(vertical->singleStep(), 40);
        QCOMPARE(horizontal->singleStep(), 40);

        vertical->setValue(500);
        QTest::keyClick(area, Qt::Key_Down);
        QCOMPARE(vertical->value(), 540);
        QTest::keyClick(area, Qt::Key_Up);
        QCOMPARE(vertical->value(), 500);

        horizontal->setValue(100);
        QTest::keyClick(area, Qt::Key_Right);
        QCOMPARE(horizontal->value(), 140);
        QTest::keyClick(area, Qt::Key_Left);
        QCOMPARE(horizontal->value(), 100);

        vertical->setValue(500);
        const int pageStep = vertical->pageStep();
        QVERIFY(pageStep > 0);
        QTest::keyClick(area, Qt::Key_PageDown);
        QCOMPARE(vertical->value(), 500 + pageStep);
        QTest::keyClick(area, Qt::Key_PageUp);
        QCOMPARE(vertical->value(), 500);

        QTest::keyClick(area, Qt::Key_Space);
        QCOMPARE(vertical->value(), 500 + pageStep);
        QTest::keyClick(area, Qt::Key_Space, Qt::ShiftModifier);
        QCOMPARE(vertical->value(), 500);

        QTest::keyClick(area, Qt::Key_Home);
        QCOMPARE(vertical->value(), vertical->minimum());
        QTest::keyClick(area, Qt::Key_End);
        QCOMPARE(vertical->value(), vertical->maximum());
    }

    void customDocumentKeys() {
        QString error;
        auto view = createPdfView();
        view->resize(640, 480);
        QVERIFY(view->attachRevision(
            preparePdfDocumentBytes(fixture(), 1, error), error));
        view->show();
        view->restoreState(
            {{0, {}}, {ZoomMode::Manual, 2}, AppearanceMode::Normal});
        auto *area = view->findChild<QAbstractScrollArea *>();
        QVERIFY(area);
        auto *vertical = area->verticalScrollBar();
        auto *horizontal = area->horizontalScrollBar();
        QTRY_VERIFY(vertical->maximum() > 1000);
        QTRY_VERIFY(horizontal->maximum() >= 140);

        view->setDocumentKeyBindings({{Qt::Key_F5, Qt::KeyboardModifiers{},
                                       DocumentCommand::ScrollDown}});
        vertical->setValue(500);
        horizontal->setValue(100);

        // Down is whitelisted but unbound, so it is consumed rather than
        // falling through to the scroll area.
        QTest::keyClick(area, Qt::Key_Down);
        QCOMPARE(vertical->value(), 500);
        QTest::keyClick(area, Qt::Key_Right);
        QCOMPARE(horizontal->value(), 100);
        QTest::keyClick(area, Qt::Key_F5);
        QCOMPARE(vertical->value(), 540);
        horizontal->setValue(horizontal->maximum());
        QTest::keyClick(area, Qt::Key_Right);
        QCOMPARE(horizontal->value(), horizontal->maximum());
    }

    void unboundDocumentKeys() {
        QString error;
        auto view = createPdfView();
        view->resize(640, 480);
        QVERIFY(view->attachRevision(
            preparePdfDocumentBytes(fixture(), 1, error), error));
        view->show();
        view->restoreState(
            {{0, {}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
        auto *area = view->findChild<QAbstractScrollArea *>();
        QVERIFY(area);
        auto *vertical = area->verticalScrollBar();
        QTRY_VERIFY(vertical->maximum() > 1000);

        view->setDocumentKeyBindings({});
        vertical->setValue(500);
        for (const auto key :
             {Qt::Key_Down, Qt::Key_Up, Qt::Key_PageDown, Qt::Key_PageUp,
              Qt::Key_Home, Qt::Key_End, Qt::Key_Space, Qt::Key_F5})
            QTest::keyClick(area, key);
        QCOMPARE(vertical->value(), 500);
    }

    void largeDocumentSearchBenchmark() {
        const auto path = qEnvironmentVariable("MYPDFVIEWER_BENCHMARK_PDF");
        if (path.isEmpty())
            QSKIP("Set MYPDFVIEWER_BENCHMARK_PDF for the optional "
                  "search benchmark.");

        QString error;
        const auto revision = preparePdfDocument(path, 1, error);
        QVERIFY2(revision, qPrintable(error));
        auto view = createPdfView();
        QVERIFY(view->attachRevision(revision, error));
        view->show();

        QVector<SearchResult> results;
        bool finished = false;
        QString failure;
        qint64 firstResult = -1;
        QElapsedTimer timer;
        timer.start();
        connect(view.get(), &PdfView::searchResultsAdded, this,
                [&](const QVector<SearchResult> &batch) {
                    if (firstResult < 0 && !batch.isEmpty())
                        firstResult = timer.elapsed();
                    results += batch;
                });
        connect(view.get(), &PdfView::searchFinished, this,
                [&](bool) { finished = true; });
        connect(view.get(), &PdfView::searchFailed, this,
                [&](const QString &message) { failure = message; });

        SearchRequest request;
        request.pattern =
            qEnvironmentVariable("MYPDFVIEWER_BENCHMARK_SEARCH", "the");
        request.originPage = 0;
        view->startSearch(request);
        qint64 worstStall = 0;
        while (!finished && failure.isEmpty()) {
            QElapsedTimer step;
            step.start();
            QCoreApplication::processEvents();
            view->grab();
            worstStall = std::max(worstStall, step.elapsed());
        }
        QVERIFY2(failure.isEmpty(), qPrintable(failure));
        QVERIFY(finished);
        qInfo() << "search pages" << view->pageCount() << "matches"
                << results.size() << "first result ms" << firstResult
                << "finish ms" << timer.elapsed() << "worst stall ms"
                << worstStall;

        QElapsedTimer cancel;
        cancel.start();
        view->startSearch(request);
        view->cancelSearch();
        qInfo() << "search cancellation/join ms" << cancel.elapsed();
    }
    void largeDocumentResizeBenchmark() {
        const auto path = qEnvironmentVariable("MYPDFVIEWER_BENCHMARK_PDF");

        if (path.isEmpty())
            QSKIP("Set MYPDFVIEWER_BENCHMARK_PDF for the optional "
                  "real-document benchmark.");
        QTemporaryDir temp;
        ApplicationController app;
        app.startPersistence(temp.filePath("state"));
        auto *tab = app.openFile(path);
        QVERIFY(tab && tab->isLoaded());
        auto *window = app.windows().first();
        window->resize(1200, 800);
        auto *view = tab->findChild<PdfView *>();
        QVERIFY(view);
        QVERIFY(view->navigate(
            {{std::min(5000, view->pageCount() - 1), {0, .2}}, {}}));
        QTest::qWait(250);
        auto *splitter = tab->findChild<QSplitter *>();
        QVERIFY(splitter);

        for (const bool toc : {false, true}) {
            QElapsedTimer total;
            total.start();
            const auto cpuStart = std::clock();
            qint64 worst = 0;
            for (int i = 0; i < 24; ++i) {
                QElapsedTimer frame;
                frame.start();
                if (toc)
                    splitter->setSizes({200 + i * 7, 900 - i * 7});
                else
                    window->resize(1000 + i * 7, 800 + i % 3);
                QCoreApplication::processEvents();
                QCoreApplication::processEvents();
                view->grab();
                worst = std::max(worst, frame.elapsed());
            }
            const double cpuMs =
                1000.0 * (std::clock() - cpuStart) / CLOCKS_PER_SEC;
            qInfo() << (toc ? "TOC" : "window") << "pages" << view->pageCount()
                    << "24 frames wall ms" << total.elapsed() << "CPU ms"
                    << cpuMs << "worst frame ms" << worst;
            const auto settleCpuStart = std::clock();
            QTest::qWait(250);
            qInfo() << (toc ? "TOC" : "window") << "idle refinement CPU ms"
                    << 1000.0 * (std::clock() - settleCpuStart) /
                           CLOCKS_PER_SEC;
            QCOMPARE(view->captureState().anchor.page,
                     std::min(5000, view->pageCount() - 1));
            QVERIFY(std::abs(view->captureState().anchor.position.y() - .2) <
                    .01);
        }
    }
    void largeDocumentOpenBenchmark() {
        const auto path = qEnvironmentVariable("MYPDFVIEWER_BENCHMARK_PDF");

        if (path.isEmpty())
            QSKIP("Set MYPDFVIEWER_BENCHMARK_PDF for the optional "
                  "real-document opening benchmark.");

        const auto stateSource =
            qEnvironmentVariable("MYPDFVIEWER_BENCHMARK_STATE");
        for (const bool restore : {false, true}) {
            if (restore && stateSource.isEmpty()) continue;

            QTemporaryDir temp;
            QVERIFY(temp.isValid());
            const auto state = temp.filePath("state");
            if (restore) QVERIFY(copyTree(stateSource, state));

            QElapsedTimer timer;
            timer.start();
            ApplicationController app;
            app.startPersistence(state);
            TabController *tab = nullptr;
            qint64 opened = -1;
            if (!restore) {
                tab = app.openFile(path);
                opened = timer.elapsed();
            } else {
                const auto expected = QFileInfo(path).canonicalFilePath();
                for (auto *window : app.windows())
                    for (auto *candidate : window->tabs())
                        if (candidate->isLoaded() &&
                            candidate->document()->path == expected)
                            tab = candidate;
            }
            QVERIFY(tab);
            QVERIFY2(tab->isLoaded(), qPrintable(tab->error()));
            const qint64 ready = timer.elapsed();
            MainWindow *window = app.windowFor(tab);
            if (!window) window = app.windows().value(0);
            QVERIFY(window);
            window->show();
            auto *view = tab->findChild<PdfView *>();
            QVERIFY(view);
            view->grab();
            const qint64 painted = timer.elapsed();
            qInfo() << (restore ? "restored session" : "fresh open") << "pages"
                    << view->pageCount() << "open ms" << opened << "ready ms"
                    << ready << "first paint ms" << painted;
            window->hide();
            QCoreApplication::processEvents();
        }
    }
    void reloadAndShell() {
        QTemporaryDir temp;
        const auto path = temp.filePath("test.pdf");
        const auto bytes = fixture();
        QVERIFY(writePdf(path, bytes));

        ApplicationController app;
        app.startPersistence(temp.filePath("state"));
        auto *tab = app.openFile(path);
        QVERIFY(tab);
        QVERIFY(tab->isLoaded());
        QCOMPARE(tab->document()->revision->pageCount(), 3);
        QVERIFY(app.checkpoint());

        const auto old = tab->document()->revision;
        QVERIFY(writePdf(path, "bad PDF"));
        app.registry().reload(tab->document());
        QTRY_VERIFY(!tab->document()->error.isEmpty());
        QCOMPARE(tab->document()->revision, old);

        QVERIFY(writePdf(path, bytes));
        app.registry().reload(tab->document());
        QTRY_VERIFY(tab->document()->error.isEmpty());
        QVERIFY(tab->document()->revision != old);

        QFile file(path);
        QVERIFY(file.open(QIODevice::ReadOnly));
        QCOMPARE(file.readAll(), bytes);
    }
};
QTEST_MAIN(LinuxAdapterTest)
#include "linux_adapter_test.moc"
