#include "platform/macos/document/read_only_pdf_document.h"
#include "platform/macos/view/pdf_search.h"

#include <QEventLoop>
#include <QTest>
#include <QTimer>

namespace {
// A minimal three-page PDF whose pages carry the requested text. PDFKit reads
// each page's text from the content stream, so the fixture needs no fonts
// beyond Helvetica.
QByteArray contentStream(const QByteArray &text) {
    // A page clips text that runs past its width, so long fixtures wrap into
    // short lines. PDFKit still extracts every line into page.string.
    const QList<QByteArray> words = text.simplified().split(' ');
    constexpr int perLine = 10;
    QByteArray stream = "BT /F1 8 Tf\n";
    int y = 560;

    for (int first = 0; first < words.size(); first += perLine) {
        QByteArray line;

        for (int i = first; i < std::min<int>(first + perLine, words.size());
             ++i) {
            if (!line.isEmpty()) line += ' ';
            line += words[i];
        }
        stream +=
            "1 0 0 1 30 " + QByteArray::number(y) + " Tm (" + line + ") Tj\n";
        y -= 14;
    }
    stream += "ET\n";

    return stream;
}

QByteArray pdf(const QList<QByteArray> &texts) {
    const int pages = texts.size();
    const int firstPage = 3;
    const int firstContent = firstPage + pages;
    const int fontObject = firstContent + pages;
    QByteArray kids;

    for (int i = 0; i < pages; ++i)
        kids += QByteArray::number(firstPage + i) + " 0 R ";

    QList<QByteArray> objects = {"<< /Type /Catalog /Pages 2 0 R >>",
                                 "<< /Type /Pages /Kids [" + kids +
                                     "] /Count " + QByteArray::number(pages) +
                                     " >>"};
    for (int i = 0; i < pages; ++i)
        objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 600] "
                       "/Resources << /Font << /F1 " +
                       QByteArray::number(fontObject) +
                       " 0 R >> >> /Contents " +
                       QByteArray::number(firstContent + i) + " 0 R >>");
    for (const auto &text : texts) {
        const auto stream = contentStream(text);
        objects.append("<< /Length " + QByteArray::number(stream.size()) +
                       " >>\nstream\n" + stream + "endstream");
    }
    objects.append("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>");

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

QByteArray textPdf(const QByteArray &text = "Hello Arch Linux") {
    return pdf({text, text, text});
}

struct SearchRun {
    QVector<SearchResult> results;
    QList<PDFSelection *> selections;
    bool finished = false;
    bool truncated = false;
    bool timedOut = false;
};

SearchRun runSearch(PDFDocument *document, const SearchRequest &request) {
    SearchRun run;
    SearchRun *state = &run;
    PdfTextSearch *search = [[PdfTextSearch alloc] initWithDocument:document
                                                            request:request];
    QEventLoop loop;
    QEventLoop *wait = &loop;
    QTimer deadline;
    deadline.setSingleShot(true);
    QObject::connect(&deadline, &QTimer::timeout, &loop, [state, wait] {
        state->timedOut = true;
        wait->quit();
    });
    search.resultsAdded =
        ^(QVector<SearchResult> results, NSArray<PDFSelection *> *selections) {
          state->results += results;
          for (PDFSelection *selection in selections)
              state->selections.append(selection);
        };
    search.finished = ^(bool truncated) {
      state->finished = true;
      state->truncated = truncated;
      wait->quit();
    };
    deadline.start(30000);
    [search start];
    if (!run.finished) loop.exec();
    deadline.stop();
    [search cancel];

    return run;
}

QByteArray repeatedText(int count) {
    QByteArray text;

    for (int i = 0; i < count; ++i) {
        if (i) text += ' ';
        text += "needle";
    }

    return text;
}
} // namespace

class MacSearchTest : public QObject {
    Q_OBJECT
  private slots:
    void literalResultsAndContext() {
        const auto bytes = textPdf();
        PDFDocument *document = makeDocument(bytes);
        QVERIFY(document);

        SearchRequest request;
        request.pattern = "Hello";
        const auto run = runSearch(document, request);
        QVERIFY(!run.timedOut);
        QVERIFY(run.finished);
        QVERIFY(!run.truncated);
        QCOMPARE(run.results.size(), 3);
        QCOMPARE(run.selections.size(), 3);
        for (int i = 0; i < run.results.size(); ++i) {
            QCOMPARE(run.results[i].id, SearchResultId(i + 1));
            QCOMPARE(run.results[i].page, i);
            QCOMPARE(run.results[i].indexOnPage, 0);
            QCOMPARE(run.results[i].text, QStringLiteral("Hello"));
            QVERIFY(run.results[i].contextBefore.isEmpty());
            QCOMPARE(run.results[i].contextAfter,
                     QStringLiteral(" Arch Linux"));
        }
    }

    void caseSensitivityAndOrdinals() {
        PDFDocument *document = makeDocument(textPdf("Alpha alpha ALPHA"));
        QVERIFY(document);

        SearchRequest insensitive;
        insensitive.pattern = "alpha";
        auto run = runSearch(document, insensitive);
        QVERIFY(run.finished);
        QCOMPARE(run.results.size(), 9);
        for (int i = 0; i < run.results.size(); ++i) {
            QCOMPARE(run.results[i].page, i / 3);
            QCOMPARE(run.results[i].indexOnPage, i % 3);
        }

        SearchRequest sensitive = insensitive;
        sensitive.matchCase = true;
        run = runSearch(document, sensitive);
        QVERIFY(run.finished);
        QCOMPARE(run.results.size(), 3);
        for (const auto &result : run.results)
            QCOMPARE(result.text, QStringLiteral("alpha"));
    }

    void originPageAndWrap() {
        PDFDocument *document = makeDocument(textPdf());
        QVERIFY(document);

        SearchRequest request;
        request.pattern = "Hello";
        request.originPage = 1;
        const auto run = runSearch(document, request);
        QVERIFY(run.finished);
        QCOMPARE(run.results.size(), 3);
        QCOMPARE(run.results[0].page, 1);
        QCOMPARE(run.results[1].page, 2);
        QCOMPARE(run.results[2].page, 0);
    }

    void capAndTruncation() {
        // Four pages of 300 matches each: the cap keeps 1000 and detects at
        // least one more match, so the shell can report 1000+ exactly.
        PDFDocument *document =
            makeDocument(pdf({repeatedText(300), repeatedText(300),
                              repeatedText(300), repeatedText(300)}));
        QVERIFY(document);

        SearchRequest request;
        request.pattern = "needle";
        request.maxResults = 1000;
        auto run = runSearch(document, request);
        QVERIFY(run.finished);
        QCOMPARE(run.results.size(), 1000);
        QVERIFY(run.truncated);
        QCOMPARE(run.selections.size(), 1000);

        // Exactly the cap with no additional match is not truncated.
        document = makeDocument(
            pdf({repeatedText(334), repeatedText(333), repeatedText(333)}));
        QVERIFY(document);
        run = runSearch(document, request);
        QVERIFY(run.finished);
        QCOMPARE(run.results.size(), 1000);
        QVERIFY(!run.truncated);
    }

    void cancellationStopsResults() {
        QList<QByteArray> texts;
        for (int i = 0; i < 1000; ++i)
            texts.append(repeatedText(300));
        PDFDocument *document = makeDocument(pdf(texts));
        QVERIFY(document);

        SearchRequest request;
        request.pattern = "needle";
        // No cap: the scan must still be running when it is cancelled.
        request.maxResults = 100000;
        PdfTextSearch *search =
            [[PdfTextSearch alloc] initWithDocument:document request:request];
        __block int results = 0;
        __block bool finished = false;
        search.resultsAdded =
            ^(QVector<SearchResult> batch, NSArray<PDFSelection *> *) {
              results += batch.size();
            };
        search.finished = ^(bool) { finished = true; };
        [search start];
        QTRY_VERIFY(results > 0);
        QVERIFY(!finished);
        [search cancel];
        const int afterCancel = results;
        QTest::qWait(50);
        QCOMPARE(results, afterCancel);
        QVERIFY(!finished);
    }
};

QTEST_GUILESS_MAIN(MacSearchTest)
#include "search_test.moc"
