#pragma once

#include "app/application_controller.h"
#include "main_window.h"
#include "pdf_view.h"
#include "ui/tab_controller.h"
#include <QFile>
#include <QLineEdit>
#include <QTemporaryDir>
#include <QTest>

// Run with the platform adapter harness: native PDFKit on the designated GUI
// display, and Qt PDF offscreen on Linux.
inline void checkSettingsReading(const QByteArray &pdf) {
    for (bool session : {false, true}) {
        for (bool restore : {false, true}) {
            QTemporaryDir temp;
            auto path = temp.filePath("reading.pdf");
            QFile file(path);
            QVERIFY(file.open(QIODevice::WriteOnly));
            QCOMPARE(file.write(pdf), pdf.size());
            file.close();
            const auto directory = temp.filePath("state");
            auto app = std::make_unique<ApplicationController>();
            app->startPersistence(directory);
            auto *source = app->openFile(path);
            QTRY_VERIFY(source->view()->isReady());
            QVERIFY(source->navigate(
                {{1, {0, .25}}, ZoomState{ZoomMode::Manual, 1.4}}));
            source->setAppearance(AppearanceMode::Inverted);
            source->setOutlineFollowsReading(false);
            source->findChild<QLineEdit *>()->setText("Chapter");
            if (source->sidebarVisible()) source->toggleSidebar();
            QTRY_COMPARE(source->captureState().anchor.page, 1);
            const auto sourceId = source->id();
            auto *window = app->windowFor(source);
            // Keep the saved geometry inside the offscreen platform's 800x800
            // screen so restoring it is not clamped to a different size.
            window->resize(700, 480);
            const auto windowId = window->id();
            const auto geometry = window->geometry();
            AppSettings settings;
            settings.reopenSession = session;
            settings.restoreReadingState = restore;
            settings.zoom = ZoomMode::FitPage;
            settings.pageColors = AppearanceMode::Normal;
            app->updateSettings(settings);
            // Edits never change an existing view or a duplicate's inheritance.
            QCOMPARE(source->captureState().appearance,
                     AppearanceMode::Inverted);
            auto *copy = app->duplicateTab(source);
            QVERIFY(copy);
            QTRY_VERIFY(copy->view()->isReady());
            QCOMPARE(copy->captureState().appearance, AppearanceMode::Inverted);
            QCOMPARE(copy->captureState().zoom.mode, ZoomMode::Manual);
            QTRY_COMPARE(copy->captureState().anchor.page, 1);
            QVERIFY(!copy->sidebarVisible());
            QVERIFY(!copy->outlineFollowsReading());
            QCOMPARE(copy->captureReading().sidebar["filter"].toString(),
                     QString("Chapter"));
            const auto copyId = copy->id();
            auto *target = app->createWindow();
            QVERIFY(app->transferTab(copy, target));
            copy = target->activeTab();
            QTRY_VERIFY(copy->view()->isReady());
            QCOMPARE(copy->captureState().appearance, AppearanceMode::Inverted);
            QTRY_COMPARE(copy->captureState().anchor.page, 1);
            QVERIFY(!copy->sidebarVisible());
            // Select the source so the explicit request after restart has a
            // deterministic most-recent tab.
            window->selectTab(source);
            QVERIFY(app->checkpoint());
            app.reset();
            app = std::make_unique<ApplicationController>();
            app->startPersistence(directory);
            QCOMPARE(app->windows().size(), session ? 2 : 1);
            if (session) {
                QCOMPARE(app->windows()[0]->id(), windowId);
                QCOMPARE(app->windows()[0]->geometry(), geometry);
                QCOMPARE(app->windows()[0]->activeTab()->id(), sourceId);
                QCOMPARE(app->windows()[1]->activeTab()->id(), copyId);
                for (auto *w : app->windows()) {
                    auto *tab = w->activeTab();
                    QTRY_VERIFY(tab->view()->isReady());
                    QTRY_COMPARE(tab->captureState().anchor.page,
                                 restore ? 1 : 0);
                    QCOMPARE(tab->captureState().appearance,
                             restore ? AppearanceMode::Inverted
                                     : AppearanceMode::Normal);
                    QCOMPARE(tab->captureState().zoom.mode,
                             restore ? ZoomMode::Manual : ZoomMode::FitPage);
                    QCOMPARE(tab->sidebarVisible(), !restore);
                    QCOMPARE(tab->outlineFollowsReading(), !restore);
                    QCOMPARE(tab->captureReading().sidebar["filter"].toString(),
                             restore ? QString("Chapter") : QString());
                }
            }
            auto *opened = app->openFile(path);
            QTRY_VERIFY(opened->view()->isReady());
            if (session) QCOMPARE(opened->id(), sourceId);
            QTRY_COMPARE(opened->captureState().anchor.page, restore ? 1 : 0);
            QCOMPARE(opened->captureState().appearance,
                     restore ? AppearanceMode::Inverted
                             : AppearanceMode::Normal);
            QVERIFY(opened->navigate({{2, {0, .2}}, {}}));
            QTRY_COMPARE(opened->captureState().anchor.page, 2);
            QCOMPARE(app->openFile(path), opened);
            QTRY_COMPARE(opened->captureState().anchor.page, 2);
        }
    }
}
