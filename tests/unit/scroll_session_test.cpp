#include "scroll_session.h"

#include <QtTest>

using namespace preview;

class ScrollTest : public QObject {
    Q_OBJECT
  private slots:
    void coordinates() {
        for (bool flipped : {false, true}) {
            Point p{14.25, 87.75};
            QVERIFY(fromNative(fromNative(p, 2000, 700, flipped), 2000, 700,
                               flipped) == p);
        }

        Geometry geometry({{0, {{20, 10}, {600, 800}}, 90, 2},
                           {1, {{40, 830}, {800, 600}}, 270, 2}},
                          {900, 1450});

        for (Point p :
             {Point{0, 0}, Point{150, 400}, Point{17, 820}, Point{400, 1400}}) {
            const auto anchor = geometry.anchor(p);
            QVERIFY(anchor.has_value());
            const auto restored = geometry.restore(*anchor);
            QVERIFY(restored.has_value());
            QVERIFY(std::abs(restored->x - p.x) < 1e-9);
            QVERIFY(std::abs(restored->y - p.y) < 1e-9);
        }

        QCOMPARE(geometry.visible({0, 800}, {900, 100}).size(), size_t(2));
        QVERIFY(geometry.clamp({-5, 2000}, {1000, 700}) == (Point{0, 750}));
        QVERIFY(aligned({1.24, 2.76}, 2) == (Point{1, 3}));
    }

    void pauseRestart() {
        ScrollSession s;

        s.input({0, 100}, 0);
        const auto gen = s.generation();

        s.stop();
        QCOMPARE(s.state(), State::Settling);
        s.input({0, 105}, 50);
        QVERIFY(s.generation() > gen);

        s.tick(169);
        QCOMPARE(s.state(), State::Settling);
        s.tick(170);
        QCOMPARE(s.state(), State::PreviewIdle);

        QVERIFY(s.previewsVisible());
        QVERIFY(s.offset() == (Point{0, 105}));
        s.input(s.offset(), 1000);
        QCOMPARE(s.state(), State::Scrolling);
        QVERIFY(s.demand()); // A non-scroll demand ends active scrolling under
                             // cover.
    }

    void retryAndFailure() {
        ScrollSession s;
        s.invalidate(1, 1, {0, 200});

        bool ready = false;
        int moves = 0, successes = 0, failures = 0;
        QList<bool> attempts;
        SyncController sync(
            s,
            [&](Point p, bool retry) {
                QVERIFY(p == s.offset());
                attempts.append(retry);
                ++moves;
            },
            [&] { return ready; },
            [&](bool ok) { ok ? ++successes : ++failures; });

        QVERIFY(sync.demand(0));
        sync.poll(250);
        QCOMPARE(moves, 1);
        sync.poll(251);
        QCOMPARE(moves, 2);
        QCOMPARE(attempts, QList<bool>({false, true}));

        ready = true;
        sync.poll(252);
        QCOMPARE(s.state(), State::Syncing);
        sync.poll(253);
        QCOMPARE(s.state(), State::Settled);
        QCOMPARE(successes, 1);

        ready = false;
        QVERIFY(sync.demand(300));
        sync.poll(550);
        sync.poll(551);
        sync.poll(801);
        QCOMPARE(s.state(), State::PreviewIdle);
        QVERIFY(s.handoffFailed());
        QCOMPARE(failures, 1);

        ready = true;
        sync.poll(802);
        QCOMPARE(s.state(), State::PreviewIdle);

        QVERIFY(sync.demand(900));
        sync.poll(901);
        sync.poll(902);
        QCOMPARE(s.state(), State::Settled);
        QCOMPARE(attempts, QList<bool>({false, true, false, true, false}));
    }

    void staleAttempt() {
        ScrollSession s;

        const auto old = s.demand();
        QVERIFY(old);
        const auto retry = s.retry(*old);
        QVERIFY(retry);
        QVERIFY(!s.settle(*old));
        QVERIFY(retry->attempt != old->attempt);

        s.fail(*retry);
        QVERIFY(!s.settle(*retry));

        const auto fresh = s.demand();
        QVERIFY(fresh);
        QVERIFY(!s.settle(*retry));
        QVERIFY(s.settle(*fresh));
    }

    void interruptedMove() {
        ScrollSession s;
        int completions = 0;
        SyncController sync(
            s, [&](Point, bool) { s.input({0, 700}, 1); }, [] { return true; },
            [&](bool) { ++completions; });

        QVERIFY(sync.demand(0));
        sync.poll(2);
        sync.poll(3);

        QCOMPARE(completions, 0);
        QCOMPARE(s.state(), State::Scrolling);
        QVERIFY(s.offset() == (Point{0, 700}));
    }

    void cancellation() {
        for (int action = 0; action < 5; ++action) {
            ScrollSession s;
            s.invalidate(1, 1, {2, 300});

            int completions = 0;
            SyncController sync(
                s, [](Point, bool) {}, [] { return true; },
                [&](bool) { ++completions; });

            QVERIFY(sync.demand(0));
            sync.poll(1);
            if (action == 0)
                s.input({2, 350}, 2);
            else
                s.invalidate(action >= 3 ? 2 : 1, action < 3 ? 2 : 1, {2, 350});

            sync.poll(3);
            QCOMPARE(completions, 0);
            QVERIFY(s.previewsVisible());
            QVERIFY(s.offset() == (Point{2, 350}));
        }
    }
};
QTEST_GUILESS_MAIN(ScrollTest)
#include "scroll_session_test.moc"
