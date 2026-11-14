#include "navigation/navigation_history.h"
#include "navigation/outline_model.h"
#include <QAbstractItemModelTester>
#include <QTest>

class NavigationTest : public QObject {
    Q_OBJECT
  private slots:
    void labels() {
        PdfDocument document(1, {}, {"i", "ii", "20", "same", "same", "D1-123"},
                             {});
        QString error;

        QCOMPARE(document.resolvePage("20", error), std::optional<int>(2));
        QCOMPARE(document.resolvePage("#2", error), std::optional<int>(1));
        QCOMPARE(document.resolvePage("3", error), std::optional<int>(2));
        QCOMPARE(document.resolvePage(" D1-123 ", error),
                 std::optional<int>(5));
        QCOMPARE(document.resolvePage("ii", error), std::optional<int>(1));

        for (const auto &invalid :
             {"same", "#0", "#7", "#ii", "-1", "2.0", "", "+2"}) {
            QVERIFY(!document.resolvePage(invalid, error));
            QVERIFY(!error.isEmpty());
        }

        QVERIFY(document.resolvePage("#5", error));
        QVERIFY(error.isEmpty());
    }

    void hierarchy() {
        Destination start{{0, {}}, {}}, end{{3, {0, .2}}, {}};
        auto revision = std::make_shared<PdfDocument>(
            1, QByteArray{}, QVector<QString>{"1", "2", "3", "4"},
            QVector<OutlineNode>{
                {1,
                 "Parent",
                 start,
                 {{2, "Needle [literal]", end, {}}, {3, "Other", {}, {}}}},
                {4, "Sibling", {}, {}}});
        OutlineModel model(revision);
        QAbstractItemModelTester tester(
            &model, QAbstractItemModelTester::FailureReportingMode::QtTest);
        OutlineFilter filter;
        filter.setSourceModel(&model);
        QAbstractItemModelTester proxyTester(
            &filter, QAbstractItemModelTester::FailureReportingMode::QtTest);

        filter.setFilterFixedString("NEEDLE [literal]");
        QCOMPARE(filter.rowCount(), 1);
        auto parent = filter.index(0, 0);
        QCOMPARE(parent.data().toString(), QString("Parent"));
        QCOMPARE(filter.rowCount(parent), 1);
        QCOMPARE(filter.index(0, 0, parent).data().toString(),
                 QString("Needle [literal]"));
        QCOMPARE(filter.parent(filter.index(0, 0, parent)), parent);

        filter.setFilterFixedString("Parent");
        QCOMPARE(filter.rowCount(filter.index(0, 0)), 0);
        filter.setFilterFixedString("missing");
        QCOMPARE(filter.rowCount(), 0);
        filter.setFilterFixedString("");
        QCOMPARE(filter.rowCount(), 2);

        QCOMPARE(model.section({3, {0, .4}}).data().toString(),
                 QString("Needle [literal]"));
        QCOMPARE(model.section({1, {0, .5}}).data().toString(),
                 QString("Parent"));

        auto empty = std::make_shared<PdfDocument>(
            2, QByteArray{}, QVector<QString>{"1"}, QVector<OutlineNode>{});
        OutlineModel emptyModel(empty);

        QCOMPARE(emptyModel.rowCount(), 0);
        QVERIFY(!emptyModel.section({0, {}}).isValid());
    }

    void shortenedHistory() {
        NavigationHistory history;
        ViewState valid{
            {1, {0, .37}}, {ZoomMode::Manual, 1.4}, AppearanceMode::Normal};
        ViewState removed{{3, {0, .5}}, {}, AppearanceMode::Normal};

        history.record(valid);
        history.record(removed);
        history.back(valid); // Invalid entry now occupies Forward's departure.
        history.forward(removed);
        history.prune(2);

        QVERIFY(!history.canForward());
        auto back = history.back(valid);

        QVERIFY(back);
        QCOMPARE(back->anchor.page, 1);
        QCOMPARE(back->anchor.position.y(), .37);
        QVERIFY(!history.canBack());
    }

    void history() {
        NavigationHistory history;
        ViewState first{
            {0, {0, .37}}, {ZoomMode::Manual, 1.4}, AppearanceMode::Inverted};
        ViewState scrolled{
            {2, {0, .63}}, {ZoomMode::FitPage, .8}, AppearanceMode::Normal};

        QVERIFY(!history.back(first));
        history.record(first);
        auto restored = history.back(scrolled);

        QVERIFY(restored);
        QCOMPARE(restored->anchor.position, first.anchor.position);
        QCOMPARE(restored->zoom.factor, 1.4);
        QVERIFY(!history.canBack());
        QVERIFY(history.canForward());

        auto forward = history.forward(first);
        QCOMPARE(forward->anchor.page, 2);
        QCOMPARE(forward->anchor.position, scrolled.anchor.position);
        QCOMPARE(forward->zoom.mode, ZoomMode::FitPage);

        history.back(scrolled);

        auto independent = history;
        history.record(first);
        QVERIFY(!history.canForward());
        QVERIFY(independent.canForward());
    }
};
QTEST_GUILESS_MAIN(NavigationTest)
#include "navigation_test.moc"
