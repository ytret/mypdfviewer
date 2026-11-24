#include "app/application_controller.h"
#include "main_window.h"
#include "pdf_view.h"
#include "ui/tab_controller.h"
#include <QAbstractScrollArea>
#include <QAction>
#include <QFile>
#include <QLabel>
#include <QLineEdit>
#include <QPushButton>
#include <QScrollBar>
#include <QTemporaryDir>
#include <QTest>
#include <QTreeView>

namespace {
QByteArray pdf(const QList<QByteArray> &texts) {
    Q_ASSERT(texts.size() == 3);
    QList<QByteArray> streams;
    for (const auto &text : texts)
        streams.append("BT /F1 20 Tf 30 550 Td (" + text + ") Tj ET\n");

    QList<QByteArray> objects = {
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 600] /Resources << "
        "/Font << /F1 6 0 R >> >> /Contents 7 0 R >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 600] /Resources << "
        "/Font << /F1 6 0 R >> >> /Contents 8 0 R >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 600] /Resources << "
        "/Font << /F1 6 0 R >> >> /Contents 9 0 R >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"};
    for (const auto &stream : streams)
        objects.append("<< /Length " + QByteArray::number(stream.size()) +
                       " >>\nstream\n" + stream + "endstream");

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

bool writePdf(const QString &path, const QByteArray &bytes) {
    QFile file(path);
    return file.open(QIODevice::WriteOnly) && file.write(bytes) == bytes.size();
}
} // namespace

class SearchShellTest : public QObject {
    Q_OBJECT
  private slots:
    void findBarLifecycle() {
        QTemporaryDir temp;
        const auto path = temp.filePath("search.pdf");
        QVERIFY(writePdf(path, textPdf()));

        ApplicationController app;
        app.startPersistence(temp.filePath("state"));
        auto *tab = app.openFile(path);
        QVERIFY(tab && tab->isLoaded());
        auto *window = app.windowFor(tab);
        QVERIFY(window);
        QVERIFY(tab->supportsTextSearch());
        QVERIFY(!tab->findVisible());
        QVERIFY(!tab->findChild<QLineEdit *>("findQuery"));

        auto *findAction = window->findChild<QAction *>("findAction");
        auto *nextAction = window->findChild<QAction *>("findNextAction");
        auto *previousAction =
            window->findChild<QAction *>("findPreviousAction");
        QVERIFY(findAction && nextAction && previousAction);
        QVERIFY(findAction->isEnabled());
        QVERIFY(!nextAction->isEnabled());
        QVERIFY(!previousAction->isEnabled());

        tab->showFind();
        QVERIFY(tab->findVisible());
        auto *query = tab->findChild<QLineEdit *>("findQuery");
        auto *status = tab->findChild<QLabel *>("findStatus");
        QVERIFY(query && status);

        QTest::keyClicks(query, "Hello");
        QTRY_COMPARE(status->text(), QStringLiteral("1 of 3"));
        QVERIFY(nextAction->isEnabled());
        QVERIFY(previousAction->isEnabled());

        tab->findNext();
        QCOMPARE(status->text(), QStringLiteral("2 of 3"));
        tab->findPrevious();
        QCOMPARE(status->text(), QStringLiteral("1 of 3"));
        tab->findPrevious();
        QCOMPARE(status->text(), QStringLiteral("3 of 3"));

        QTest::keyClick(query, Qt::Key_Escape);
        QVERIFY(!tab->findVisible());
        QCOMPARE(query->text(), QStringLiteral("Hello"));
        QCOMPARE(status->text(), QString());
        QVERIFY(!nextAction->isEnabled());

        // Reopening a bar re-captures the current reading page as origin.
        tab->showFind();
        QVERIFY(tab->findVisible());
        QTRY_COMPARE(status->text(), QStringLiteral("3 of 3"));

        query->clear();
        QCOMPARE(status->text(), QString());
        QVERIFY(!tab->canFindNext());
        QVERIFY(!nextAction->isEnabled());
        tab->closeFind();
        QVERIFY(!tab->findVisible());
    }

    void filterContentsShortcut() {
        QTemporaryDir temp;
        const auto path = temp.filePath("outline.pdf");
        QVERIFY(writePdf(path, textPdf()));

        ApplicationController app;
        app.startPersistence(temp.filePath("state"));
        auto *tab = app.openFile(path);
        QVERIFY(tab && tab->isLoaded());
        auto *window = app.windowFor(tab);
        auto *filter = tab->findChild<QLineEdit *>("outlineFilter");
        auto *tree = tab->findChild<QTreeView *>();
        QVERIFY(window && filter && tree);

        if (tab->sidebarVisible()) tab->toggleSidebar();
        QVERIFY(!tab->sidebarVisible());
        window->activateWindow();
        QTRY_VERIFY(window->isActiveWindow());
        QTest::keySequence(window, QKeySequence("Ctrl+Alt+F"));
        QTRY_VERIFY(tab->sidebarVisible());
        QVERIFY(filter->hasFocus());
        QVERIFY(filter->selectedText().isEmpty());

        const int unfilteredRows = tree->model()->rowCount();
        QTest::keyClicks(filter, "zzz");
        QTRY_COMPARE(tree->model()->rowCount(), 0);
        // Reinvoking the command reveals the sidebar and selects the existing
        // query instead of replacing it.
        if (tab->sidebarVisible()) tab->toggleSidebar();
        QTest::keySequence(window, QKeySequence("Ctrl+Alt+F"));
        QTRY_VERIFY(filter->hasFocus());
        QCOMPARE(filter->selectedText(), QString("zzz"));
        QTest::keyClick(filter, Qt::Key_Escape);
        QCOMPARE(filter->text(), QString());
        QCOMPARE(tree->model()->rowCount(), unfilteredRows);
    }

    void reboundFindShortcut() {
        QTemporaryDir temp;
        const auto path = temp.filePath("finding.pdf");
        QVERIFY(writePdf(path, textPdf()));

        ApplicationController app;
        app.startPersistence(temp.filePath("state"));
        auto *tab = app.openFile(path);
        QVERIFY(tab && tab->isLoaded());
        auto *window = app.windowFor(tab);
        QVERIFY(window);
        window->activateWindow();
        QTRY_VERIFY(window->isActiveWindow());

        QTest::keySequence(window, QKeySequence::Find);
        QTRY_VERIFY(tab->findVisible());
        QTest::keyClick(tab->findChild<QLineEdit *>("findQuery"),
                        Qt::Key_Escape);
        QVERIFY(!tab->findVisible());

        QVERIFY(app.setKeyBinding("edit.find", QKeySequence("Ctrl+Alt+J")));
        QTest::keySequence(window, QKeySequence::Find);
        QVERIFY(!tab->findVisible());
        QTest::keySequence(window, QKeySequence("Ctrl+Alt+J"));
        QTRY_VERIFY(tab->findVisible());
    }

    void documentKeysIgnoreTextFields() {
        QTemporaryDir temp;
        const auto path = temp.filePath("keys.pdf");
        QVERIFY(writePdf(path, textPdf()));

        ApplicationController app;
        app.startPersistence(temp.filePath("state"));
        auto *tab = app.openFile(path);
        QVERIFY(tab && tab->isLoaded());
        auto *view = tab->view();
        auto *area = tab->findChild<QAbstractScrollArea *>();
        QVERIFY(view && area);
        tab->setDocumentKeyBindings({{Qt::Key_F5, Qt::KeyboardModifiers{},
                                      DocumentCommand::ScrollDown}});
        auto *vertical = area->verticalScrollBar();
        QTRY_VERIFY(vertical->maximum() > 1000);

        area->setFocus();
        vertical->setValue(500);
        QTest::keyClick(area, Qt::Key_Home);
        QCOMPARE(vertical->value(), 500);
        QTest::keyClick(area, Qt::Key_F5);
        QCOMPARE(vertical->value(), 540);

        tab->showFind();
        auto *query = tab->findChild<QLineEdit *>("findQuery");
        QVERIFY(query);
        query->setFocus();
        query->setText("Hello");
        query->setCursorPosition(query->text().size());
        QTest::keyClick(query, Qt::Key_Home);
        QCOMPARE(query->cursorPosition(), 0);
        QCOMPARE(vertical->value(), 540);
        QTest::keyClicks(query, "more");
        QCOMPARE(query->text(), QString("moreHello"));
        QCOMPARE(vertical->value(), 540);
    }

    void searchOriginAndNavigation() {
        QTemporaryDir temp;
        const auto path = temp.filePath("origin.pdf");
        QVERIFY(writePdf(path, textPdf()));

        ApplicationController app;
        app.startPersistence(temp.filePath("state"));
        auto *tab = app.openFile(path);
        QVERIFY(tab && tab->isLoaded());

        QVERIFY(tab->navigate({{1, {}}, std::nullopt}));
        QCOMPARE(tab->view()->captureState().anchor.page, 1);
        tab->showFind();
        auto *query = tab->findChild<QLineEdit *>("findQuery");
        auto *status = tab->findChild<QLabel *>("findStatus");
        QVERIFY(query && status);

        QTest::keyClicks(query, "Hello");
        QTRY_COMPARE(status->text(), QStringLiteral("2 of 3"));
        QCOMPARE(tab->view()->captureState().anchor.page, 1);

        tab->findNext();
        QTRY_COMPARE(tab->view()->captureState().anchor.page, 2);
        QCOMPARE(status->text(), QStringLiteral("3 of 3"));
        tab->findNext();
        QTRY_COMPARE(tab->view()->captureState().anchor.page, 0);
        QCOMPARE(status->text(), QStringLiteral("1 of 3"));
    }

    void revisionResetsAndFailurePreserves() {
        QTemporaryDir temp;
        const auto path = temp.filePath("reload.pdf");
        QVERIFY(writePdf(path, textPdf()));

        ApplicationController app;
        app.startPersistence(temp.filePath("state"));
        auto *tab = app.openFile(path);
        QVERIFY(tab && tab->isLoaded());
        auto *window = app.windowFor(tab);
        QVERIFY(window);

        tab->showFind();
        auto *query = tab->findChild<QLineEdit *>("findQuery");
        auto *status = tab->findChild<QLabel *>("findStatus");
        auto *nextAction = window->findChild<QAction *>("findNextAction");
        QVERIFY(query && status && nextAction);
        QTest::keyClicks(query, "Hello");
        QTRY_COMPARE(status->text(), QStringLiteral("1 of 3"));

        const auto oldRevision = tab->document()->revision;
        QVERIFY(writePdf(path, "bad PDF"));
        app.registry().reload(tab->document());
        QTRY_VERIFY(!tab->document()->error.isEmpty());
        QCOMPARE(tab->document()->revision, oldRevision);
        QVERIFY(tab->findVisible());
        QCOMPARE(query->text(), QStringLiteral("Hello"));
        QCOMPARE(status->text(), QStringLiteral("1 of 3"));
        QVERIFY(nextAction->isEnabled());

        QVERIFY(writePdf(path, textPdf("Goodbye Arch Linux")));
        app.registry().reload(tab->document());
        QTRY_VERIFY(tab->document()->revision != oldRevision);
        QTRY_COMPARE(status->text(), QString());
        QVERIFY(tab->findVisible());
        QCOMPARE(query->text(), QStringLiteral("Hello"));
        QVERIFY(!nextAction->isEnabled());
    }

    void findStateSurvivesTabSwitch() {
        QTemporaryDir temp;
        const auto firstPath = temp.filePath("first.pdf");
        const auto secondPath = temp.filePath("second.pdf");
        QVERIFY(writePdf(firstPath, textPdf()));
        QVERIFY(writePdf(secondPath, textPdf()));

        ApplicationController app;
        app.startPersistence(temp.filePath("state"));
        auto *source = app.openFile(firstPath);
        QVERIFY(source && source->isLoaded());
        source->showFind();
        auto *query = source->findChild<QLineEdit *>("findQuery");
        auto *status = source->findChild<QLabel *>("findStatus");
        auto *next = source->findChild<QPushButton *>("findNext");
        QVERIFY(query && status && next);
        QTest::keyClicks(query, "Hello");

        // Let the search run and finish while the tab is inactive.
        auto *other = app.openFile(secondPath);
        QVERIFY(other && other->isLoaded());
        auto *window = app.windowFor(source);
        QVERIFY(window);
        window->selectTab(other);
        QVERIFY(!source->findVisible());
        QTRY_COMPARE(status->text(), QStringLiteral("1 of 3"));
        QVERIFY(!next->isEnabled());

        window->selectTab(source);
        QVERIFY(source->findVisible());
        QCOMPARE(status->text(), QStringLiteral("1 of 3"));
        QVERIFY(next->isEnabled());
        source->findNext();
        QTRY_COMPARE(status->text(), QStringLiteral("2 of 3"));
    }

    void duplicateAndTransferDropSearch() {
        QTemporaryDir temp;
        const auto path = temp.filePath("tabs.pdf");
        QVERIFY(writePdf(path, textPdf()));

        ApplicationController app;
        app.startPersistence(temp.filePath("state"));
        auto *source = app.openFile(path);
        QVERIFY(source && source->isLoaded());
        source->showFind();
        auto *query = source->findChild<QLineEdit *>("findQuery");
        auto *status = source->findChild<QLabel *>("findStatus");
        QVERIFY(query && status);
        QTest::keyClicks(query, "Hello");
        QTRY_COMPARE(status->text(), QStringLiteral("1 of 3"));

        auto *duplicate = app.duplicateTab(source);
        QVERIFY(duplicate && duplicate->isLoaded());
        QVERIFY(!duplicate->findVisible());
        QVERIFY(!duplicate->findChild<QLineEdit *>("findQuery"));

        app.windowFor(source)->selectTab(source);
        QVERIFY(source->findVisible());
        QCOMPARE(status->text(), QStringLiteral("1 of 3"));

        auto *target = app.createWindow();
        QVERIFY(target);
        QVERIFY(app.transferTab(duplicate, target));
        auto *transferred = target->activeTab();
        QVERIFY(transferred && transferred->isLoaded());
        QVERIFY(!transferred->findVisible());
        QVERIFY(!transferred->findChild<QLineEdit *>("findQuery"));
    }
};

QTEST_MAIN(SearchShellTest)
#include "search_shell_test.moc"
