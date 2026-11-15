#include "adapter_fixture.h"
#include "adapter_test.h"
#include <QSignalSpy>

#import <QuartzCore/QuartzCore.h>

using namespace adapter_test;

namespace {
QByteArray searchFixture() {
    return fixture(false, 4, "BT /F1 12 Tf 50 650 Td (needle needle) Tj ET\n");
}

QVector<SearchResult> collect(QSignalSpy &spy) {
    QVector<SearchResult> results;

    for (const auto &arguments : spy)
        results += qvariant_cast<QVector<SearchResult>>(arguments.at(0));

    return results;
}

NSUInteger searchRectLayers(PDFView *view) {
    NSUInteger count = 0;

    for (CALayer *layer in view.documentView.layer.sublayers)
        if ([layer.name isEqualToString:@"SearchHighlight"]) ++count;

    return count;
}
} // namespace

void AdapterTest::textSearchAdapter() {
    QString error;
    const auto revision = preparePdfDocumentBytes(searchFixture(), 1, error);
    QVERIFY2(revision, qPrintable(error));

    QWidget window;
    resizeTestWindow(&window, 900, 760);
    auto view = createPdfView();
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(view.get());
    QVERIFY(view->attachRevision(revision, error));
    QVERIFY(view->supportsTextSearch());
    showTestWindow(&window);
    activateNativeWindow(&window);
    QTRY_VERIFY(view->isReady());
    const NSUInteger baselineLayers = searchRectLayers(native(view.get()));

    // One shared page stream gives every page two matches. Scan from page 2
    // to prove the adapter walks origin, tail, then wraps.
    QSignalSpy added(view.get(), &PdfView::searchResultsAdded);
    QSignalSpy finished(view.get(), &PdfView::searchFinished);
    SearchRequest request;
    request.pattern = "NEEDLE";
    request.matchCase = false;
    request.originPage = 2;
    request.maxResults = 1000;
    view->startSearch(request);
    QTRY_COMPARE(finished.count(), 1);
    QCOMPARE(finished.first().at(0).toBool(), false);

    const auto results = collect(added);
    QCOMPARE(results.size(), 8);
    const QList<int> pages = {2, 2, 3, 3, 0, 0, 1, 1};
    SearchResult revealed;
    for (int i = 0; i < results.size(); ++i) {
        QCOMPARE(results[i].id, SearchResultId(i + 1));
        QCOMPARE(results[i].page, pages[i]);
        QCOMPARE(results[i].indexOnPage, i % 2);
        QCOMPARE(results[i].text, QStringLiteral("needle"));
        if (results[i].page == 2 && results[i].indexOnPage == 0)
            revealed = results[i];
    }
    QVERIFY(revealed.id);
    QCOMPARE(searchRectLayers(native(view.get())), baselineLayers + 8);

    // Match case excludes the lower-case occurrences.
    added.clear();
    finished.clear();
    request.matchCase = true;
    view->startSearch(request);
    QTRY_COMPARE(finished.count(), 1);
    QCOMPARE(finished.first().at(0).toBool(), false);
    QCOMPARE(collect(added).size(), 0);
    QTRY_COMPARE(searchRectLayers(native(view.get())), baselineLayers);

    // Reveal without changing history moves the reading view to the match.
    added.clear();
    finished.clear();
    request.matchCase = false;
    view->startSearch(request);
    QTRY_COMPARE(finished.count(), 1);
    QCOMPARE(collect(added).size(), 8);
    const int before = view->currentPage();
    QVERIFY(before != 3);
    view->setCurrentSearchResult(revealed.id, true);
    QTRY_COMPARE(view->currentPage(), 3);

    // A failed attach keeps the current revision and its search.
    QString attachError;
    QVERIFY(!view->attachRevision({}, attachError));
    QCOMPARE(view->revision(), revision);
    QCOMPARE(searchRectLayers(native(view.get())), baselineLayers + 8);

    // A successful revision attach clears search highlights and state.
    const auto other = preparePdfDocumentBytes(fixture(false, 4), 2, error);
    QVERIFY2(other, qPrintable(error));
    added.clear();
    finished.clear();
    QVERIFY(view->attachRevision(other, error));
    QTest::qWait(50);
    QCOMPARE(added.count(), 0);
    QCOMPARE(finished.count(), 0);
    QTRY_COMPARE(searchRectLayers(native(view.get())), baselineLayers);
    QCOMPARE(view->revision(), other);
}

void AdapterTest::textSearchShell() {
    QTemporaryDir temp;
    const auto path = temp.filePath("search.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    const auto bytes = searchFixture();
    QCOMPARE(file.write(bytes), bytes.size());
    file.close();

    auto *tab = application_->openFile(path);
    auto *window = application_->windowFor(tab);
    QVERIFY(tab && window);
    activateNativeWindow(window);
    QTRY_VERIFY(tab->view()->isReady());
    QVERIFY(tab->supportsTextSearch());
    const NSUInteger baselineLayers = searchRectLayers(native(tab->view()));

    auto *find = window->findChild<QAction *>("findAction");
    auto *next = window->findChild<QAction *>("findNextAction");
    auto *previous = window->findChild<QAction *>("findPreviousAction");
    QVERIFY(find && next && previous);
    QVERIFY(find->isEnabled());
    QVERIFY(!next->isEnabled());
    QVERIFY(!previous->isEnabled());

    // Cmd+F reaches Qt while PDFKit owns the first responder.
    tab->view()->focusDocument();
    sendKey(native(tab->view()), @"f", @"f", 3, NSEventModifierFlagCommand);
    QTRY_VERIFY(tab->findVisible());
    auto *query = tab->findChild<QLineEdit *>("findQuery");
    auto *status = tab->findChild<QLabel *>("findStatus");
    QVERIFY(query && status);
    QTRY_VERIFY(query->hasFocus());

    QTest::keyClicks(query, "needle");
    QTRY_COMPARE(status->text(), QStringLiteral("1 of 8"));
    QTRY_VERIFY(next->isEnabled());
    QTRY_COMPARE(searchRectLayers(native(tab->view())), baselineLayers + 8);

    // Cmd+G and Cmd+Shift+G reach the menu actions from the query field.
    sendKey(native(tab->view()), @"g", @"g", 5, NSEventModifierFlagCommand);
    QTRY_COMPARE(status->text(), QStringLiteral("2 of 8"));
    sendKey(native(tab->view()), @"G", @"G", 5,
            NSEventModifierFlagCommand | NSEventModifierFlagShift);
    QTRY_COMPARE(status->text(), QStringLiteral("1 of 8"));

    QTest::keyClick(query, Qt::Key_Escape);
    QVERIFY(!tab->findVisible());
    QCOMPARE(query->text(), QStringLiteral("needle"));
    QCOMPARE(status->text(), QString());
    QVERIFY(!next->isEnabled());
    QTRY_COMPARE(searchRectLayers(native(tab->view())), baselineLayers);

    // Reopening retains the query, re-captures the origin, and searches again.
    tab->showFind();
    QVERIFY(tab->findVisible());
    QTRY_COMPARE(status->text(), QStringLiteral("1 of 8"));
    QTRY_COMPARE(searchRectLayers(native(tab->view())), baselineLayers + 8);
}
