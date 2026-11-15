#include "navigation/search_session.h"
#include <QSignalSpy>
#include <QTest>

namespace {
SearchResult result(SearchResultId id, PageIndex page, int index = 0) {
    SearchResult value;
    value.id = id;
    value.page = page;
    value.indexOnPage = index;
    value.text = QStringLiteral("match");
    return value;
}
SearchRequest request(int origin = 0) {
    SearchRequest value;
    value.pattern = QStringLiteral("match");
    value.originPage = origin;
    value.maxResults = 1000;
    return value;
}
} // namespace

class SearchSessionTest : public QObject {
    Q_OBJECT
  private slots:
    void autoJumpAndStatus() {
        SearchSession session;
        QSignalSpy changes(&session, &SearchSession::currentChanged);
        session.start(request(2));

        session.addResults({result(1, 1), result(2, 3), result(3, 2)});

        QCOMPARE(session.results().size(), 3);
        QCOMPARE(session.results()[0].page, 1);
        QCOMPARE(session.results()[1].page, 2);
        QCOMPARE(session.results()[2].page, 3);
        QCOMPARE(session.currentId(), 2u);
        QCOMPARE(changes.size(), 1);
        QCOMPARE(changes[0][0].value<SearchResultId>(), 2u);
        QCOMPARE(changes[0][1].toBool(), true);
        QCOMPARE(session.statusText(), QStringLiteral("Searching… (3)"));

        session.finish(false);
        QCOMPARE(session.statusText(), QStringLiteral("3 of 3"));

        // A later, earlier qualifying result must not pull the view backward.
        session.addResults({result(4, 2, 1)});
        QCOMPARE(session.currentId(), 2u);
        QCOMPARE(session.statusText(), QStringLiteral("4 of 4"));
    }

    void finishFallback() {
        SearchSession session;
        QSignalSpy changes(&session, &SearchSession::currentChanged);
        session.start(request(1));
        session.addResults({result(1, 0), result(2, 0, 1)});
        QCOMPARE(session.currentId(), 0u);
        QCOMPARE(changes.size(), 0);

        session.finish(false);
        QCOMPARE(session.currentId(), 1u);
        QCOMPARE(changes.size(), 1);
        QCOMPARE(session.statusText(), QStringLiteral("1 of 2"));
    }

    void manualSelectionStopsAutoJump() {
        SearchSession session;
        session.start(request(1));
        session.addResults({result(1, 0)});
        session.markAutoJumpComplete();
        session.addResults({result(2, 2)});

        QCOMPARE(session.currentId(), 0u);
        session.finish(false);
        QCOMPARE(session.currentId(), 0u);
        QCOMPARE(session.statusText(), QStringLiteral("2 matches"));

        QVERIFY(session.next());
        QCOMPARE(session.currentId(), 1u);
        QCOMPARE(session.statusText(), QStringLiteral("1 of 2"));
    }

    void navigationAndWrap() {
        SearchSession session;
        session.start(request(0));
        session.markAutoJumpComplete();
        QSignalSpy changes(&session, &SearchSession::currentChanged);
        session.addResults(
            {result(1, 0), result(2, 1), result(3, 2), result(4, 3)});

        QVERIFY(session.next());
        QCOMPARE(session.currentId(), 1u);
        QVERIFY(session.next());
        QCOMPARE(session.currentId(), 2u);
        QVERIFY(session.previous());
        QCOMPARE(session.currentId(), 1u);
        QVERIFY(session.previous());
        QCOMPARE(session.currentId(), 4u);
        QVERIFY(session.next());
        QCOMPARE(session.currentId(), 1u);
        QCOMPARE(changes.size(), 5);
    }

    void duplicateIdsIgnored() {
        SearchSession session;
        session.start(request(0));
        session.addResults({result(1, 0)});
        session.addResults({result(1, 0), result(2, 0, 1)});
        QCOMPARE(session.results().size(), 2);
    }

    void truncatedStatus() {
        SearchSession session;
        session.start(request(0));
        QVector<SearchResult> results;
        for (int i = 0; i < 1000; ++i)
            results.append(result(SearchResultId(i + 1), i / 100, i % 100));
        session.addResults(results);
        session.finish(true);

        QCOMPARE(session.results().size(), 1000);
        QVERIFY(session.truncated());
        QCOMPARE(session.statusText(), QStringLiteral("1 of 1000+"));

        session.markAutoJumpComplete();
        session.clear();
        QCOMPARE(session.state(), SearchSession::State::Idle);
        QCOMPARE(session.statusText(), QString());
    }

    void failureIsTerminal() {
        SearchSession session;
        session.start(request(0));
        session.addResults({result(1, 0)});
        session.fail(QStringLiteral("Could not search."));
        QCOMPARE(session.state(), SearchSession::State::Failed);
        QCOMPARE(session.statusText(), QStringLiteral("Could not search."));

        const auto count = session.results().size();
        session.finish(false);
        QCOMPARE(session.state(), SearchSession::State::Failed);
        QCOMPARE(session.results().size(), count);
    }

    void emptyFinishedSearch() {
        SearchSession session;
        session.start(request(0));
        session.finish(false);
        QCOMPARE(session.statusText(), QStringLiteral("No matches"));
        QVERIFY(!session.next());
        QVERIFY(!session.previous());
    }
};

QTEST_GUILESS_MAIN(SearchSessionTest)
#include "search_session_test.moc"
