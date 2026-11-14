#include "state/state_store.h"
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QTemporaryDir>
#include <QTest>

class StateTest : public QObject {
    Q_OBJECT
  private slots:
    void roundTrip() {
        QTemporaryDir temp;
        StateStore store(temp.path());
        SessionState state;

        ReadingState reading{{{38, {.12, .7}},
                              {ZoomMode::Manual, 1.75},
                              AppearanceMode::FollowSystem},
                             {{"visible", false},
                              {"filter", "debug"},
                              {"expanded", QJsonArray{"path"}}}};
        SavedDocument doc{QUuid::createUuid(),
                          temp.filePath("missing.pdf"),
                          123,
                          99999999999999999ULL,
                          reading,
                          42};
        SavedTab a{QUuid::createUuid(), doc.id, reading, 40};
        SavedTab b{QUuid::createUuid(), doc.id, reading, 42};
        b.reading.view.appearance = AppearanceMode::Inverted;

        state.documents = {doc};
        state.windows = {
            {QUuid::createUuid(), {-200, 100, 1100, 900}, false, b.id, {a, b}},
            {QUuid::createUuid(), {400, 200, 900, 700}, true, {}, {}}};

        QString error;
        QVERIFY(store.write(state, error));
        QVERIFY(error.isEmpty());

        auto restored = store.read(error);

        QVERIFY(error.isEmpty());
        QCOMPARE(StateStore::encode(restored), StateStore::encode(state));
        QCOMPARE(restored.documents.first().inode, doc.inode);
        QCOMPARE(restored.windows.first().tabs[1].reading.view.appearance,
                 AppearanceMode::Inverted);
        QCOMPARE(restored.windows.first().tabs[0].reading.view.appearance,
                 AppearanceMode::FollowSystem);

        // An atomic replacement remains readable and contains the entire next
        // checkpoint.
        state.windows.clear();
        QVERIFY(store.write(state, error));
        QCOMPARE(StateStore::encode(store.read(error)),
                 StateStore::encode(state));
        QCOMPARE(QDir(temp.path()).entryList(QDir::Files),
                 QStringList{"state-v1.json"});
    }

    void recovery() {
        for (const auto &bytes :
             {QByteArray("broken JSON"), QByteArray("{\"schema\":2}"),
              QByteArray("{\"schema\":1,\"documents\":[],\"windows\":[{}]}")}) {
            QTemporaryDir temp;
            StateStore store(temp.path());
            QFile file(store.path());

            QVERIFY(file.open(QIODevice::WriteOnly));
            file.write(bytes);
            file.close();

            QString warning;
            QVERIFY(store.read(warning).windows.isEmpty());
            QVERIFY(!warning.isEmpty());
            QVERIFY(!store.write({}, warning));
            QVERIFY(file.open(QIODevice::ReadOnly));
            QCOMPARE(file.readAll(), bytes);
        }

        QString error;
        QTemporaryDir temp;
        StateStore fresh(temp.filePath("new"));
        QVERIFY(fresh.read(error).windows.isEmpty());
        QVERIFY(error.isEmpty());
        QVERIFY(fresh.write({}, error));

        // Reject dangling references and invalid numeric/enumerated reading
        // state.
        SessionState s;
        SavedDocument d{
            QUuid::createUuid(), temp.filePath("x.pdf"), 0, 0, {}, 0};
        s.documents.append(d);

        auto root = QJsonDocument::fromJson(StateStore::encode(s)).object();
        auto documents = root["documents"].toArray();
        auto doc = documents[0].toObject();
        auto reading = doc["resume"].toObject();
        reading["appearance"] = 3;
        doc["resume"] = reading;
        documents[0] = doc;
        root["documents"] = documents;
        QVERIFY(!StateStore::decode(QJsonDocument(root).toJson(), error));

        s.windows.append({QUuid::createUuid(),
                          {0, 0, 900, 700},
                          false,
                          QUuid::createUuid(),
                          {}});
        QVERIFY(!StateStore::decode(StateStore::encode(s), error));
    }
};
QTEST_GUILESS_MAIN(StateTest)
#include "state_test.moc"
