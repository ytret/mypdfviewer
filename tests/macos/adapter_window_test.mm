#include "adapter_fixture.h"
#include "adapter_test.h"
#include "settings_reading_checks.h"
#include "ui/settings_window.h"

// Observe every native menu assignment, including transient nil values that
// a final-state assertion after activation would miss.
@interface MypdfMenuTransitionProbe : NSObject
@property(nonatomic) BOOL recording;
@property(nonatomic) NSUInteger emptyMenus;
@property(nonatomic) NSUInteger menuChanges;
@end

@implementation MypdfMenuTransitionProbe
- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context {
    Q_UNUSED(context);
    if (object == NSApp && [keyPath isEqualToString:@"mainMenu"] &&
        self.recording) {
        ++self.menuChanges;
        if (change[NSKeyValueChangeNewKey] == NSNull.null) ++self.emptyMenus;
    }
}
@end

using namespace adapter_test;

namespace {
void sendChord(NSString *characters, unsigned short code,
               NSEventModifierFlags flags, NSWindow *window) {
    NSEvent *event =
        [NSEvent keyEventWithType:NSEventTypeKeyDown
                               location:NSZeroPoint
                          modifierFlags:flags
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:window.windowNumber
                                context:nil
                             characters:characters
            charactersIgnoringModifiers:characters
                              isARepeat:NO
                                keyCode:code];
    [NSApp sendEvent:event];
}

NSMenuItem *nativeMenuItem(NSString *title) {
    for (NSMenuItem *menuItem in NSApp.mainMenu.itemArray)
        for (NSMenuItem *item in menuItem.submenu.itemArray)
            if ([item.title isEqualToString:title]) return item;
    return nil;
}

NSMenuItem *nativeSettingsItem() {
    for (NSMenuItem *menuItem in NSApp.mainMenu.itemArray) {
        if (!menuItem.submenu) continue;
        for (NSMenuItem *item in menuItem.submenu.itemArray)
            if (item.action == @selector(qt_itemFired:) &&
                ([item.title containsString:@"Preferences"] ||
                 [item.title containsString:@"Settings"]))
                return item;
    }
    return nil;
}

SettingsWindow *findSettingsWindow() {
    for (auto *widget : QApplication::topLevelWidgets())
        if (auto *settings = qobject_cast<SettingsWindow *>(widget))
            return settings;
    return nullptr;
}
} // namespace

void AdapterTest::aboutDialog() {
    const auto originalVersion = QApplication::applicationVersion();
    const auto restoreVersion = qScopeGuard(
        [&] { QApplication::setApplicationVersion(originalVersion); });
    QApplication::setApplicationVersion("v-test");

    auto verifyAbout = [] {
        auto *appMenu = NSApp.mainMenu.itemArray.firstObject.submenu;
        NSMenuItem *about = nil;
        for (NSMenuItem *item in appMenu.itemArray) {
            if ([item.title hasPrefix:@"About "] && !item.hidden) {
                about = item;
                break;
            }
        }
        QVERIFY(about);
        [appMenu update];
        QVERIFY2(about.enabled, about.title.UTF8String);
        QVERIFY([NSApp sendAction:about.action to:about.target from:about]);
        QTRY_VERIFY(
            qobject_cast<QMessageBox *>(QApplication::activeModalWidget()));
        QPointer dialog(
            qobject_cast<QMessageBox *>(QApplication::activeModalWidget()));
        QVERIFY(dialog->text().startsWith("Version v-test"));
        dialog->close();
        QTRY_VERIFY(dialog.isNull());
    };

    QPointer window(application_->createWindow());
    activateNativeWindow(window);
    verifyAbout();

    window->close();
    QTRY_VERIFY(window.isNull());
    QCoreApplication::processEvents();
    verifyAbout();
}

void AdapterTest::nativeMenuActivation() {
    QTemporaryDir temp;
    const auto path = temp.filePath("menus.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture());
    file.close();
    auto *first = application_->openFile(path);
    auto *firstWindow = application_->windowFor(first);
    auto *secondWindow = application_->createWindow();
    QVERIFY(application_->transferTab(application_->duplicateTab(first),
                                      secondWindow));
    auto *second = secondWindow->activeTab();
    QTRY_VERIFY(first->view()->isReady());
    QTRY_VERIFY(second->view()->isReady());
    for (int cycle = 0; cycle < 8; ++cycle) {
        for (auto *tab : {first, second}) {
            auto *window = application_->windowFor(tab);
            activateNativeWindow(window);
            tab->view()->focusDocument();
            QTRY_COMPARE(QGuiApplication::focusWindow(),
                         window->windowHandle());
            for (NSString *title in
                 @[ @"File", @"Edit", @"View", @"Go", @"Window" ]) {
                QTRY_VERIFY([NSApp.mainMenu itemWithTitle:title] != nil);
                QVERIFY(![NSApp.mainMenu itemWithTitle:title].hidden);
            }
            QTRY_VERIFY(NSApp.windowsMenu ==
                        [NSApp.mainMenu itemWithTitle:@"Window"].submenu);
            for (auto *listedTab : {first, second}) {
                NSWindow *listedWindow = native(listedTab->view()).window;
                const auto index = [NSApp.windowsMenu
                    indexOfItemWithTarget:listedWindow
                                andAction:@selector(makeKeyAndOrderFront:)];
                QVERIFY(index >= 0);
            }
            tab->focusOutlineSearch();
            QTest::qWait(10);
            QVERIFY(![NSApp.mainMenu itemWithTitle:@"View"].hidden);
        }
    }
    // Native menu shortcuts must act on the active reader, not another
    // window.
    activateNativeWindow(firstWindow);
    first->view()->focusDocument();
    sendKey(native(first->view()), @"D", @"d", 2,
            NSEventModifierFlagCommand | NSEventModifierFlagShift);
    QTRY_COMPARE(firstWindow->tabs().size(), 2);
    QCOMPARE(secondWindow->tabs().size(), 1);
    for (auto *widget : firstWindow->findChildren<QWidget *>())
        if (qobject_cast<QTabBar *>(widget) ||
            qobject_cast<QToolButton *>(widget) ||
            qobject_cast<QTreeView *>(widget) ||
            qobject_cast<QLineEdit *>(widget))
            QVERIFY(widget->font().pointSizeF() >= NSFont.systemFontSize);
    firstWindow->close();
    QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
    activateNativeWindow(secondWindow);
    second->view()->focusDocument();
    QTRY_VERIFY([NSApp.mainMenu itemWithTitle:@"View"] != nil);
    QVERIFY(![NSApp.mainMenu itemWithTitle:@"View"].hidden);

    NSView *view = native(second->view());
    NSWindow *reader = view.window;
    NSMenu *menu = [NSApp.mainMenu itemWithTitle:@"Window"].submenu;
    QVERIFY(menu && NSApp.windowsMenu == menu);
    __block bool hasTilingCommands = false;
    __block bool hasTabCommands = false;
    auto *inspectMenu = [NSTimer
        timerWithTimeInterval:0.15
                      repeats:NO
                        block:^(NSTimer *) {
                          auto *tiling = [menu itemWithTitle:@"Move & Resize"];
                          hasTilingCommands = tiling && !tiling.hidden &&
                                              tiling.submenu.numberOfItems > 0;
                          hasTabCommands =
                              [menu itemWithTitle:@"Select Next Tab"] != nil;
                          [menu cancelTracking];
                        }];
    [NSRunLoop.currentRunLoop addTimer:inspectMenu
                               forMode:NSRunLoopCommonModes];
    [menu popUpMenuPositioningItem:nil
                        atLocation:NSMakePoint(20, 20)
                            inView:view];
    QVERIFY(hasTilingCommands);
    QVERIFY(hasTabCommands);

    sendKey(native(second->view()), @"m", @"m", 46, NSEventModifierFlagCommand);
    QTRY_VERIFY(reader.miniaturized);
    NSMenu *restoreMenu = [NSApp.mainMenu itemWithTitle:@"Window"].submenu;
    QVERIFY(restoreMenu && NSApp.windowsMenu == restoreMenu);
    const auto restoreIndex =
        [restoreMenu indexOfItemWithTarget:reader
                                 andAction:@selector(makeKeyAndOrderFront:)];
    QVERIFY(restoreIndex >= 0);
    [restoreMenu performActionForItemAtIndex:restoreIndex];
    QTRY_VERIFY(!reader.miniaturized);
}

void AdapterTest::fileDropOverPdfPane() {
    QTemporaryDir temp;
    const auto firstPath = temp.filePath("first.pdf");
    const auto secondPath = temp.filePath("second file.pdf");
    const auto bytes = fixture();

    for (const auto &path : {firstPath, secondPath}) {
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        QCOMPARE(file.write(bytes), bytes.size());
    }

    auto *window = application_->createWindow();
    auto *first = application_->openFile(firstPath, window);
    QVERIFY(first->isLoaded());
    QTRY_VERIFY(first->view()->isReady());

    PDFView *pdf = native(first->view());
    QVERIFY(pdf);
    NSView *host = pdf.superview;
    QVERIFY(
        [host.registeredDraggedTypes containsObject:NSPasteboardTypeFileURL]);
    QCOMPARE(pdf.registeredDraggedTypes.count, NSUInteger{0});
    FileDropPayload *payload = [FileDropPayload new];
    payload.draggingPasteboard = [NSPasteboard pasteboardWithUniqueName];
    const auto release =
        qScopeGuard([&] { [payload.draggingPasteboard releaseGlobally]; });
    QVERIFY(([payload.draggingPasteboard writeObjects:@[
        [NSURL fileURLWithPath:secondPath.toNSString()],
        [NSURL fileURLWithPath:temp.path().toNSString() isDirectory:YES]
    ]]));
    auto drop = (id<NSDraggingInfo>)payload;
    QCOMPARE([host draggingEntered:drop], NSDragOperationCopy);
    QCOMPARE([host draggingUpdated:drop], NSDragOperationCopy);
    QVERIFY([host prepareForDragOperation:drop]);
    QVERIFY([host performDragOperation:drop]);
    QCOMPARE(window->tabs().size(), 2);
    QCOMPARE(window->tabs().first(), first);
    QVERIFY(window->activeTab()->isLoaded());
    QCOMPARE(window->activeTab()->document()->path,
             QFileInfo(secondPath).canonicalFilePath());
}

void AdapterTest::applicationShell() {
    QTemporaryDir temp;
    auto write = [&](const QString &name) {
        auto path = temp.filePath(name);
        QFile file(path);
        if (!file.open(QIODevice::WriteOnly)) return QString();
        file.write(fixture());
        return path;
    };
    const auto firstPath = write("first.pdf");
    const auto secondPath = write("second.pdf");
    QVERIFY(!firstPath.isEmpty());
    QVERIFY(!secondPath.isEmpty());
    auto &app = *application_;
    auto *window = app.createWindow();
    activateNativeWindow(window);
    QTRY_VERIFY(window->isActiveWindow());
    auto *source = app.openFile(firstPath, window);
    QVERIFY(source->isLoaded());
    QTRY_VERIFY(source->view()->isReady());
    auto *browse = window->findChild<QAction *>("browseTool");
    auto *selectText = window->findChild<QAction *>("selectTextTool");
    QVERIFY(browse);
    QVERIFY(selectText);
    QVERIFY(browse->isChecked());
    selectText->trigger();
    QVERIFY(selectText->isChecked());
    QVERIFY(!browse->isChecked());
    browse->trigger();
    QVERIFY(browse->isChecked());
    QVERIFY(!selectText->isChecked());
    source->restoreState(
        {{1, {0, 0.32}}, {ZoomMode::Manual, 1.7}, AppearanceMode::Inverted});
    QTRY_COMPARE(source->view()->currentPage(), 2);
    QTRY_COMPARE(source->view()->scaleFactor(), 1.7);
    auto originalState = source->captureState();
    PDFDocument *nativeSource = native(source->view()).document;
    QVERIFY(nativeSource);
    auto *duplicate = app.duplicateTab(source);
    QVERIFY(duplicate);
    QCOMPARE(window->tabs(), QList<TabController *>({source, duplicate}));
    QCOMPARE(window->activeTab(), duplicate);
    QVERIFY(source->id() != duplicate->id());
    QCOMPARE(source->document(), duplicate->document());
    QCOMPARE(source->view()->revision(), duplicate->view()->revision());
    QTRY_VERIFY(duplicate->view()->isReady());
    QTRY_COMPARE(duplicate->view()->currentPage(), 2);
    QCOMPARE(duplicate->captureState().appearance, AppearanceMode::Inverted);
    QCOMPARE(duplicate->captureState().zoom.factor, 1.7);
    QVERIFY(native(duplicate->view()).document != nativeSource);
    QVERIFY((duplicate->captureState().anchor.position -
             originalState.anchor.position)
                .manhattanLength() < 0.02);
    duplicate->view()->goToPage(4);
    duplicate->view()->setScaleFactor(1.25);
    QTRY_COMPARE(duplicate->view()->currentPage(), 4);
    QTRY_COMPARE(duplicate->view()->scaleFactor(), 1.25);
    QCOMPARE(source->view()->currentPage(), 2);
    QCOMPARE(source->view()->scaleFactor(), 1.7);

    // Inactive native notifications must not overwrite active controls.
    auto *page = window->findChild<QLineEdit *>("pageEntry");
    auto *zoom = window->findChild<QDoubleSpinBox *>();
    QTRY_COMPARE(page->text(), QString("21"));
    source->view()->setScaleFactor(2.0);
    QCoreApplication::processEvents();
    QCOMPARE(page->text(), QString("21"));
    QCOMPARE(zoom->value(), 125.0);
    window->selectTab(source);
    QTRY_COMPARE(page->text(), QString("ii"));
    QTRY_COMPARE(zoom->value(), 200.0);
    activateNativeWindow(window);
    QTRY_VERIFY(window->isActiveWindow());
    page->setFocus();
    QTRY_VERIFY(page->hasFocus());
    window->selectTab(duplicate);
    QTRY_VERIFY(!page->hasFocus());
    QCOMPARE(page->text(), QString("21"));
    QCOMPARE(zoom->value(), 125.0);

    // Every open route shares identity and most-recent-view selection.
    const auto alias = temp.filePath("alias.pdf");
    QVERIFY(QFile::link(firstPath, alias));
    QCOMPARE(app.openFile(alias), duplicate);
    window->selectTab(source);
    QFileOpenEvent finder(alias);
    QVERIFY(QCoreApplication::sendEvent(qApp, &finder));
    QCOMPARE(window->activeTab(), source);
    QCOMPARE(window->tabs().size(), 2);
    auto *other = app.openFile(secondPath, window);
    QCOMPARE(window->tabs(),
             QList<TabController *>({source, other, duplicate}));
    auto *bar = window->findChild<QTabBar *>();
    bar->moveTab(1, 2);
    QCOMPARE(window->tabs(),
             QList<TabController *>({source, duplicate, other}));
    window->selectTab(duplicate);

    // Transfer retains logical tab ID and state but replaces the NSView.
    const auto transferredId = duplicate->id();
    const auto transferredState = duplicate->captureState();
    QPointer<TabController> retired(duplicate);
    auto *second = app.createWindow();
    QVERIFY(app.transferTab(duplicate, second));
    QVERIFY(retired.isNull());
    auto *transferred = second->activeTab();
    QCOMPARE(transferred->id(), transferredId);
    QCOMPARE(transferred->document(), source->document());
    QTRY_VERIFY(transferred->view()->isReady());
    QTRY_COMPARE(transferred->view()->currentPage(), 4);
    QCOMPARE(transferred->captureState().zoom.factor,
             transferredState.zoom.factor);
    QVERIFY((transferred->captureState().anchor.position -
             transferredState.anchor.position)
                .manhattanLength() < 0.02);
    QCOMPARE(app.openFile(firstPath, window), transferred);
    QCOMPARE(second->activeTab(), transferred);
    QCOMPARE(window->tabs().size(), 2);

    // Cmd-click creates and selects a destination tab without moving
    // source.
    window->selectTab(source);
    source->restoreState(
        {{0, {}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
    QTRY_COMPARE(source->view()->currentPage(), 1);
    auto departure = source->captureState();
    clickLink(native(source->view()), NSEventModifierFlagCommand);
    QCOMPARE(window->tabs().size(), 3);
    auto *destination = window->activeTab();
    QVERIFY(destination != source);
    QTRY_VERIFY(destination->view()->isReady());
    QTRY_COMPARE(destination->view()->currentPage(), 4);
    QCOMPARE(destination->view()->scaleFactor(), 1.5);
    QCOMPARE(source->captureState().anchor.page, departure.anchor.page);
    QCOMPARE(source->captureState().anchor.position, departure.anchor.position);
    QCOMPARE(source->view()->scaleFactor(), departure.zoom.factor);

    // Selection commands must target the selected tab.
    auto findAction = [&](const QString &text) -> QAction * {
        for (auto *action : window->findChildren<QAction *>())
            if (action->text() == text) return action;
        return nullptr;
    };
    auto *previous = findAction("Select Previous Tab");
    QVERIFY(previous);
    previous->trigger();
    QCOMPARE(window->activeTab(), source);
    auto *selectThird = findAction("Select Tab 3");
    QVERIFY(selectThird);
    selectThird->trigger();
    QCOMPARE(window->activeTab(), other);
    // Real native shortcuts still reach Qt when PDFKit owns focus.
    window->selectTab(source);
    activateNativeWindow(window);
    QTRY_VERIFY(window->isActiveWindow());
    source->focusDocument();
    sendKey(native(source->view()), @"}", @"]", 30,
            NSEventModifierFlagCommand | NSEventModifierFlagShift);
    QTRY_COMPARE(window->activeTab(), destination);
    sendKey(native(destination->view()), @"1", @"1", 18,
            NSEventModifierFlagCommand);
    QTRY_COMPARE(window->activeTab(), source);
    // Closing via Cmd-W removes the active tab, preserving its neighbors.
    window->selectTab(destination);
    QPointer<TabController> closed(destination);
    QTRY_VERIFY([NSApp.mainMenu itemWithTitle:@"File"] != nil);
    QTRY_VERIFY([[[NSApp.mainMenu itemWithTitle:@"File"] submenu]
                    itemWithTitle:@"Close Tab"] != nil);
    sendKey(native(destination->view()), @"w", @"w", 13,
            NSEventModifierFlagCommand);
    QTRY_VERIFY(closed.isNull());
    QCOMPARE(window->tabs().size(), 2);
    // Moving the only tab closes its source window; the app stays alive.
    QPointer<MainWindow> oldWindow(second);
    QVERIFY(app.moveTabToNewWindow(transferred));
    QTRY_VERIFY(oldWindow.isNull());
    QCOMPARE(app.windows().size(), 2);
    QCOMPARE(app.openFile(firstPath)->id(), transferredId);
    // Recognize the same inode after a rename.
    const auto renamed = temp.filePath("renamed.pdf");
    QVERIFY(QFile::rename(firstPath, renamed));
    auto *same = app.openFile(renamed);
    QCOMPARE(same->id(), transferredId);
    QCOMPARE(same->document()->path, QFileInfo(renamed).canonicalFilePath());
}

void AdapterTest::failedOpenAndLifecycle() {
    QTemporaryDir temp;
    const auto path = temp.filePath("later.pdf");
    auto &app = *application_;
    auto *window = app.createWindow();
    activateNativeWindow(window);
    QTRY_VERIFY(window->isActiveWindow());
    auto *failed = app.openFile(path, window);
    QVERIFY(!failed->isLoaded());
    QVERIFY(!failed->error().isEmpty());
    QCOMPARE(app.openFile(path), failed);
    QCOMPARE(window->tabs().size(), 1);

    for (auto *action : window->findChildren<QAction *>())
        if (action->text() == "Duplicate Tab" || action->text() == "Copy" ||
            action->text() == "Zoom in")
            QVERIFY(!action->isEnabled());
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture());
    file.close();
    failed->retry();
    QTRY_VERIFY(failed->isLoaded());
    QTRY_VERIFY(failed->view()->isReady());
    auto revision = failed->view()->revision();
    QVERIFY(QFile::remove(path));
    QCOMPARE(app.openFile(path), failed);
    QCOMPARE(failed->view()->revision(), revision);

    // Invalid opens create a visible error tab and preserve the good view.
    const auto invalidPath = temp.filePath("invalid.pdf");
    QFile invalid(invalidPath);
    QVERIFY(invalid.open(QIODevice::WriteOnly));
    invalid.write("invalid");
    invalid.close();
    auto *invalidTab = app.openFile(invalidPath, window);
    QVERIFY(!invalidTab->isLoaded());
    QCOMPARE(failed->view()->revision(), revision);
    window->closeTab(invalidTab);
    QCOMPARE(window->activeTab(), failed);

    // A close destroys queued callbacks safely. The app retains no PDF
    // bytes.
    std::weak_ptr<DocumentRecord> weak = failed->document();
    QPointer<MainWindow> retired(window);
    window->closeTab(failed);
    QTRY_VERIFY(retired.isNull());
    QVERIFY(weak.expired());
    QVERIFY(app.windows().isEmpty());
    QVERIFY(!qApp->quitOnLastWindowClosed());

    // Cocoa updates its active menu after the window-close notification.
    auto hasNewWindow = [] {
        for (NSMenuItem *root in NSApp.mainMenu.itemArray)
            for (NSMenuItem *item in root.submenu.itemArray)
                if ([item.title isEqualToString:@"New Window"]) return true;
        return false;
    };
    QTRY_VERIFY(hasNewWindow());

    // Invoke the native menu key equivalent with no key window.
    sendKey(nil, @"n", @"n", 45, NSEventModifierFlagCommand);
    QTRY_COMPARE(app.windows().size(), 1);
    QPointer<MainWindow> emptyWindow(app.windows().first());
    emptyWindow->close();
    QTRY_VERIFY(emptyWindow.isNull());

    // Exercise the actual Dock-reopen delegate bridge while already active.
    [NSApp.delegate applicationShouldHandleReopen:NSApp hasVisibleWindows:NO];
    QTRY_COMPARE(app.windows().size(), 1);
    QVERIFY(app.windows().first()->tabs().isEmpty());
    app.reopen();
    QCOMPARE(app.windows().size(), 1);
}

void AdapterTest::appearancePersistence() {
    QTemporaryDir temp;
    const auto path = temp.filePath("session.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    const auto bytes = fixture();
    file.write(bytes);
    file.close();
    const auto data = temp.filePath("state");
    auto restart = [&] {
        application_.reset();
        application_ = std::make_unique<ApplicationController>();
        application_->startPersistence(data);
    };
    restart();
    auto *window = application_->windows().first();
    auto *tab = application_->openFile(path, window);
    QTRY_VERIFY(tab->view()->isReady());
    auto documentId = tab->document()->id;
    const auto tabId = tab->id();
    auto windowId = window->id();
    auto *hints = qApp->styleHints();
    auto originalScheme = hints->colorScheme();

    // Exercise Qt's platform appearance notification and inspect the actual
    // PDFKit page drawing, rather than only the stored mode.
    hints->setColorScheme(Qt::ColorScheme::Light);
    QTRY_COMPARE(hints->colorScheme(), Qt::ColorScheme::Light);
    tab->setAppearance(AppearanceMode::FollowSystem);
    QTRY_VERIFY(!pageIsInverted(native(tab->view())));
    tab->navigate({{1, {0, .3}}, ZoomState{ZoomMode::Manual, 1.4}});
    QTRY_COMPARE(tab->captureState().anchor.page, 1);
    const auto before = tab->captureState();
    hints->setColorScheme(Qt::ColorScheme::Dark);
    QTRY_COMPARE(hints->colorScheme(), Qt::ColorScheme::Dark);
    QTRY_VERIFY(pageIsInverted(native(tab->view())));
    QCOMPARE(native(tab->view()).contentFilters.count, NSUInteger(0));
    auto *scroll = scrollSurface(native(tab->view()));
    auto appearance =
        [scroll.effectiveAppearance bestMatchFromAppearancesWithNames:@[
            NSAppearanceNameAqua, NSAppearanceNameDarkAqua
        ]];
    QVERIFY([appearance isEqualToString:NSAppearanceNameDarkAqua]);
    QCOMPARE(tab->captureState().appearance, AppearanceMode::FollowSystem);
    QCOMPARE(tab->captureState().anchor.page, before.anchor.page);
    QVERIFY(QLineF(tab->captureState().anchor.position, before.anchor.position)
                .length() < .02);
    QVERIFY(std::abs(tab->captureState().zoom.factor - before.zoom.factor) <
            .01);
    auto *duplicate = application_->duplicateTab(tab);
    QTRY_VERIFY(duplicate->view()->isReady());
    duplicate->setAppearance(AppearanceMode::Normal);
    QTRY_VERIFY(!pageIsInverted(native(duplicate->view())));
    hints->setColorScheme(Qt::ColorScheme::Light);
    QTRY_COMPARE(hints->colorScheme(), Qt::ColorScheme::Light);
    duplicate->setAppearance(AppearanceMode::Inverted);
    QTRY_VERIFY(pageIsInverted(native(duplicate->view())));
    duplicate->navigate({{3, {0, .2}}, ZoomState{ZoomMode::FitPage, 1}});
    QTRY_COMPARE(duplicate->captureState().anchor.page, 3);
    duplicate->focusOutlineSearch();
    auto *search = duplicate->findChild<QLineEdit *>();
    search->setText("Second");
    duplicate->toggleSidebar();
    const auto duplicateId = duplicate->id();
    auto *second = application_->createWindow();
    QVERIFY(application_->transferTab(duplicate, second));
    duplicate = second->activeTab();
    QTRY_VERIFY(duplicate->view()->isReady());
    resizeTestWindow(second, 930, 710);
    QVERIFY(application_->checkpoint());
    restart();
    QCOMPARE(application_->windows().size(), 2);
    window = application_->windows()[0];
    second = application_->windows()[1];
    QCOMPARE(window->id(), windowId);
    QCOMPARE(window->tabs().size(), 1);
    tab = window->activeTab();
    duplicate = second->activeTab();
    QCOMPARE(tab->id(), tabId);
    QCOMPARE(tab->document()->id, documentId);
    QCOMPARE(duplicate->id(), duplicateId);
    QCOMPARE(duplicate->document(), tab->document());
    QTRY_VERIFY(duplicate->view()->isReady());
    QCOMPARE(tab->captureState().appearance, AppearanceMode::FollowSystem);
    QCOMPARE(duplicate->captureState().appearance, AppearanceMode::Inverted);
    QTRY_COMPARE(duplicate->captureState().anchor.page, 3);
    QCOMPARE(duplicate->captureState().zoom.mode, ZoomMode::FitPage);
    QCOMPARE(duplicate->captureReading().sidebar["filter"].toString(),
             QString("Second"));
    QVERIFY(!duplicate->sidebarVisible());
    QCOMPARE(second->size(), QSize(930, 710));
    QVERIFY(!duplicate->canBack()); // History is session-memory only.

    // The most recently active view wins even if an older duplicate closes
    // last.
    second->selectTab(duplicate);
    window->closeTab(tab);
    second->closeTab(duplicate);
    QVERIFY(application_->checkpoint());
    auto *reopened = application_->openFile(path);
    QTRY_VERIFY(reopened->view()->isReady());
    QTRY_COMPARE(reopened->captureState().anchor.page, 3);
    QCOMPARE(reopened->captureState().appearance, AppearanceMode::Inverted);
    QCOMPARE(reopened->document()->id, documentId);

    // Quit checkpoint happens before teardown; a later empty snapshot
    // cannot replace it.
    application_->prepareQuit();

    for (auto *w : application_->windows())
        w->close();
    QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
    QVERIFY(!application_->checkpoint());
    QVERIFY(QFile::rename(path, temp.filePath("moved.pdf")));
    restart();
    QCOMPARE(application_->windows().size(), 1);
    auto *missing = application_->windows().first()->activeTab();
    QVERIFY(missing && !missing->isLoaded());
    QCOMPARE(missing->captureState().anchor.page, 3);
    auto *missingCopy =
        new TabController(missing->document(), application_->registry());
    missingCopy->restoreReading(missing->captureReading());
    application_->windows().first()->insertTab(missingCopy);
    QVERIFY(application_->registry().relocate(missing->document(),
                                              temp.filePath("moved.pdf")));
    QVERIFY(missing->isLoaded());
    QVERIFY(missingCopy->isLoaded());
    QTRY_VERIFY(missing->view()->isReady());
    QTRY_COMPARE(missing->captureState().anchor.page, 3);
    QCOMPARE(missing->captureState().appearance, AppearanceMode::Inverted);
    QCOMPARE(missing->captureReading().sidebar["filter"].toString(),
             QString("Second"));
    QFile unchanged(temp.filePath("moved.pdf"));
    QVERIFY(unchanged.open(QIODevice::ReadOnly));
    QCOMPARE(unchanged.readAll(), bytes);
    hints->setColorScheme(originalScheme);
}

void AdapterTest::restorationRecovery() {
    QTemporaryDir temp;
    const auto path = temp.filePath("visible.pdf");
    QFile pdf(path);
    QVERIFY(pdf.open(QIODevice::WriteOnly));
    pdf.write(fixture());
    pdf.close();
    const auto otherPath = temp.filePath("inactive.pdf");
    QFile other(otherPath);
    QVERIFY(other.open(QIODevice::WriteOnly));
    other.write(fixture());
    other.close();
    const auto missingPath = temp.filePath("missing.pdf");
    SessionState seed;
    SavedDocument visible{QUuid::createUuid(), path, 0, 0, {}, 8};
    SavedDocument inactive{QUuid::createUuid(), otherPath, 0, 0, {}, 4};
    SavedDocument missing{QUuid::createUuid(), missingPath, 0, 0, {}, 2};
    SavedTab a{QUuid::createUuid(), visible.id, {}, 5};
    SavedTab b{
        QUuid::createUuid(),
        inactive.id,
        {{{1, {0, .3}}, {ZoomMode::Manual, 1.8}, AppearanceMode::Normal}, {}},
        4};
    SavedTab c{
        QUuid::createUuid(),
        visible.id,
        {{{2, {}}, {ZoomMode::FitWidth, 1}, AppearanceMode::Inverted}, {}},
        8};
    SavedTab d{QUuid::createUuid(),
               missing.id,
               {{{1, {}}, {ZoomMode::Manual, 1.5}, AppearanceMode::Normal}, {}},
               2};
    seed.documents = {visible, inactive, missing};
    seed.windows = {{QUuid::createUuid(),
                     {100000, 100000, 900, 700},
                     false,
                     c.id,
                     {a, b, c, d}}};
    const auto data = temp.filePath("state");
    StateStore store(data);
    QString error;
    QVERIFY(store.write(seed, error));
    application_.reset();
    application_ = std::make_unique<ApplicationController>();
    MainWindow *window = nullptr;
    {
        // Production recovery must remain visible exactly as implemented.
        // Suspend fixture placement until its primary-screen clamp is checked,
        // then move the fixture to the selected display for later interaction.
        TestWindowPlacementSuspension suspension;
        application_->startPersistence(data);
        window = application_->windows().first();
        QVERIFY(QGuiApplication::primaryScreen()->availableGeometry().contains(
            window->geometry().center()));
    }

    placeTestWindow(window);
    auto tabs = window->tabs();
    QCOMPARE(tabs.size(), 4);
    QCOMPARE(tabs[0]->id(), a.id);
    QCOMPARE(tabs[1]->id(), b.id);
    QCOMPARE(tabs[2]->id(), c.id);
    QCOMPARE(tabs[3]->id(), d.id);
    QCOMPARE(window->activeTab(), tabs[2]);
    QVERIFY(!tabs[1]->view());
    QVERIFY(!tabs[1]->document()->loadAttempted);
    QVERIFY(!tabs[3]->view());
    QVERIFY(!tabs[3]->document()->loadAttempted);
    QTRY_VERIFY(tabs[2]->view()->isReady());
    QTRY_COMPARE(tabs[2]->captureState().anchor.page, 2);

    // Finder/CLI opens use the same identity and choose the latest
    // duplicate.
    QCOMPARE(application_->openFile(path), tabs[2]);
    window->selectTab(tabs[1]);
    QTRY_VERIFY(tabs[1]->isLoaded());
    QTRY_VERIFY(tabs[1]->view()->isReady());
    QTRY_COMPARE(tabs[1]->captureState().anchor.page, 1);
    window->selectTab(tabs[3]);
    QVERIFY(!tabs[3]->isLoaded());
    QVERIFY(tabs[3]->document()->loadAttempted);
    QCOMPARE(tabs[3]->captureState().anchor.page, 1);
    QFile recover(missingPath);
    QVERIFY(recover.open(QIODevice::WriteOnly));
    recover.write(fixture());
    recover.close();
    tabs[3]->retry();
    QTRY_VERIFY(tabs[3]->isLoaded());
    QTRY_VERIFY(tabs[3]->view()->isReady());
    QTRY_COMPARE(tabs[3]->captureState().anchor.page, 1);

    // A checkpoint must retain a requested jump even before PDFKit applies
    // its queued update (for example when the user immediately quits).
    tabs[3]->navigate({{2, {0, .2}}, ZoomState{ZoomMode::Manual, 1.2}});
    QVERIFY(application_->checkpoint());
    auto pending = store.read(error);
    QCOMPARE(pending.windows[0].tabs[3].reading.view.anchor.page, 2);
    QTRY_COMPARE(tabs[3]->captureState().anchor.page, 2);

    // The debounce writes an orderly checkpoint without explicit flushing.
    tabs[3]->setAppearance(AppearanceMode::Inverted);
    QTRY_VERIFY([&] {
        auto saved = store.read(error);
        return !saved.windows.isEmpty() &&
               saved.windows[0].tabs[3].reading.view.appearance ==
                   AppearanceMode::Inverted;
    }());

    // A new process can start safely from invalid or future state, and
    // neither the debounce nor shutdown overwrites the original bytes.
    application_.reset();
    const QByteArray unreadable = "{\"schema\":999}";
    QFile bad(store.path());
    QVERIFY(bad.open(QIODevice::WriteOnly | QIODevice::Truncate));
    bad.write(unreadable);
    bad.close();
    application_ = std::make_unique<ApplicationController>();
    application_->startPersistence(data);
    QCOMPARE(application_->windows().size(), 1);
    QVERIFY(application_->windows().first()->tabs().isEmpty());
    QVERIFY(!application_->persistenceWarning().isEmpty());
    application_->prepareQuit();
    QVERIFY(bad.open(QIODevice::ReadOnly));
    QCOMPARE(bad.readAll(), unreadable);
}

void AdapterTest::settingsReading() { checkSettingsReading(fixture()); }

void AdapterTest::settingsMenu() {
    auto *probe = [[MypdfMenuTransitionProbe alloc] init];
    [NSApp addObserver:probe
            forKeyPath:@"mainMenu"
               options:NSKeyValueObservingOptionNew
               context:nullptr];
    const auto stopObserving = qScopeGuard(
        [&] { [NSApp removeObserver:probe forKeyPath:@"mainMenu"]; });
    auto findSettings = []() -> SettingsWindow * {
        for (auto *widget : QApplication::topLevelWidgets())
            if (auto *settings = qobject_cast<SettingsWindow *>(widget))
                return settings;
        return nullptr;
    };
    auto applicationMenuAvailable = [] {
        auto *item = NSApp.mainMenu.itemArray.firstObject;
        if (!item || item.title.length == 0) return false;
        bool about = false, preferences = false, quit = false;
        for (NSMenuItem *action in item.submenu.itemArray) {
            if (action.hidden) continue;
            about |= [action.title hasPrefix:@"About "];
            preferences |= [action.keyEquivalent isEqualToString:@","];
            quit |= [action.keyEquivalent isEqualToString:@"q"];
        }
        return about && preferences && quit;
    };
    auto verifyMenu = [&] {
        auto *appMenu = NSApp.mainMenu.itemArray.firstObject.submenu;
        NSMenuItem *settings = nil;
        for (NSMenuItem *item in appMenu.itemArray) {
            if ([item.keyEquivalent isEqualToString:@","] && !item.hidden) {
                settings = item;
                break;
            }
        }
        QVERIFY(settings);
        [appMenu update];
        QVERIFY(settings.enabled);
        probe.recording = YES;
        QVERIFY([NSApp sendAction:settings.action
                               to:settings.target
                             from:settings]);
        QTRY_VERIFY(findSettings() && findSettings()->isActiveWindow());
        QTest::qWait(100);
        probe.recording = NO;
        QCOMPARE(probe.emptyMenus, NSUInteger(0));
    };
    QTemporaryDir temp;
    const auto path = temp.filePath("settings-menu.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture());
    file.close();
    QPointer window(application_->createWindow());
    auto *tab = application_->openFile(path, window);
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(window);
    tab->focusDocument();
    verifyMenu();
    auto *settings = findSettings();
    QVERIFY(settings);
    activateNativeWindow(settings);
    QTRY_VERIFY(applicationMenuAvailable());
    settings->close();
    activateNativeWindow(window);
    QTRY_VERIFY(applicationMenuAvailable());
    probe.recording = YES;
    auto *key = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                 location:NSZeroPoint
                            modifierFlags:NSEventModifierFlagCommand
                                timestamp:0
                             windowNumber:NSApp.keyWindow.windowNumber
                                  context:nil
                               characters:@","
              charactersIgnoringModifiers:@","
                                isARepeat:NO
                                  keyCode:43];
    QVERIFY([NSApp.mainMenu performKeyEquivalent:key]);
    QTRY_VERIFY(settings->isActiveWindow());
    QTest::qWait(100);
    probe.recording = NO;
    QCOMPARE(probe.emptyMenus, NSUInteger(0));
    QCOMPARE(findSettings(), settings);
    activateNativeWindow(settings);
    QTRY_VERIFY(applicationMenuAvailable());
    auto *closeKey = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                      location:NSZeroPoint
                                 modifierFlags:NSEventModifierFlagCommand
                                     timestamp:0
                                  windowNumber:NSApp.keyWindow.windowNumber
                                       context:nil
                                    characters:@"w"
                   charactersIgnoringModifiers:@"w"
                                     isARepeat:NO
                                       keyCode:13];
    [NSApp sendEvent:closeKey];
    QCOMPARE(window->tabs().size(), 1);
    QTRY_VERIFY(!settings->isVisible());
    QVERIFY(window->isVisible());
    QCOMPARE(window->tabs().size(), 1);
    QCOMPARE(window->activeTab(), tab);
    // The panel must hand the keyboard back, so the same key closes the
    // document now that the panel is hidden.
    QTRY_VERIFY(window->isActiveWindow());
    auto *documentCloseKey =
        [NSEvent keyEventWithType:NSEventTypeKeyDown
                               location:NSZeroPoint
                          modifierFlags:NSEventModifierFlagCommand
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:NSApp.keyWindow.windowNumber
                                context:nil
                             characters:@"w"
            charactersIgnoringModifiers:@"w"
                              isARepeat:NO
                                keyCode:13];
    [NSApp sendEvent:documentCloseKey];
    QTRY_VERIFY(window.isNull());
    QCoreApplication::processEvents();
    verifyMenu();
    QCOMPARE(findSettings(), settings);
    activateNativeWindow(settings);
    QTRY_VERIFY(applicationMenuAvailable());
    // Invoking Settings again must preserve the active window's application
    // menu.
    probe.recording = YES;
    QTest::keySequence(settings, QKeySequence(QKeySequence::Preferences));
    QCOMPARE(findSettings(), settings);
    QTRY_VERIFY(applicationMenuAvailable());
    probe.recording = NO;
    QCOMPARE(probe.emptyMenus, NSUInteger(0));
    QCOMPARE(probe.menuChanges, NSUInteger(0));
    // With no reader windows left, the panel's own shortcut must still close
    // it.
    auto *fallbackCloseKey =
        [NSEvent keyEventWithType:NSEventTypeKeyDown
                               location:NSZeroPoint
                          modifierFlags:NSEventModifierFlagCommand
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:NSApp.keyWindow.windowNumber
                                context:nil
                             characters:@"w"
            charactersIgnoringModifiers:@"w"
                              isARepeat:NO
                                keyCode:13];
    [NSApp sendEvent:fallbackCloseKey];
    QTRY_VERIFY(!settings->isVisible());
}

void AdapterTest::nativeMenuFollowsDocumentFocus() {
    // Qt installs a window's menu bar, and with it the reader's shortcuts, only
    // while its own view holds the first responder. A page that takes the
    // keyboard must lend the responder back, or the application menu bar stays
    // in place and Close Tab / Close Window have no action or shortcut at all.
    QTemporaryDir temp;
    const auto path = temp.filePath("focus.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture());
    file.close();
    auto *tab = application_->openFile(path);
    QPointer<MainWindow> reader = application_->windowFor(tab);
    auto *background = application_->createWindow();
    QTRY_VERIFY(tab->view()->isReady());
    activateNativeWindow(background);
    QTRY_COMPARE(QGuiApplication::focusWindow(), background->windowHandle());
    // Give the page the keyboard while its window is not key, the ordering that
    // a document opened in a background window produces, then let AppKit make
    // the window key on its own: Qt must not be asked to activate it.
    tab->view()->focusDocument();
    auto *readerHost =
        (__bridge NSView *)(reinterpret_cast<void *>(reader->winId()));
    NSWindow *readerWindow = readerHost.window;
    [NSApp activateIgnoringOtherApps:YES];
    [readerWindow makeKeyAndOrderFront:nil];
    QTRY_VERIFY(readerWindow.isKeyWindow);
    QTRY_COMPARE(QGuiApplication::focusWindow(), reader->windowHandle());
    QCOMPARE(QApplication::activeWindow(), reader.data());
    NSMenu *fileMenu = [NSApp.mainMenu itemWithTitle:@"File"].submenu;
    QVERIFY(fileMenu);
    QTRY_VERIFY([fileMenu itemWithTitle:@"Close Tab"] != nil);
    QVERIFY([fileMenu itemWithTitle:@"Close Window"] != nil);
    // The shortcut that belongs to those items must reach the window: closing
    // the only tab closes the window.
    sendKey(native(tab->view()), @"w", @"w", 13, NSEventModifierFlagCommand);
    QTRY_VERIFY(reader.isNull());
    background->close();
}

void AdapterTest::customMenuShortcutWithNativeFocus() {
    application_->resetAllKeyBindings();
    QTemporaryDir temp;
    const auto path = temp.filePath("custom-menu.pdf");
    QFile file(path);
    QVERIFY(file.open(QIODevice::WriteOnly));
    file.write(fixture());
    file.close();
    auto *first = application_->openFile(path);
    QVERIFY(first);
    auto *window = application_->windowFor(first);
    QTRY_VERIFY(first->view()->isReady());
    auto *second = application_->duplicateTab(first);
    QVERIFY(second);
    QCOMPARE(window->tabs().size(), 2);
    activateNativeWindow(window);
    QTRY_VERIFY(window->isActiveWindow());
    window->selectTab(first);
    first->focusDocument();
    PDFView *pdf = native(first->view());
    QVERIFY(pdf);

    QVERIFY(
        application_->setKeyBinding("edit.find", QKeySequence("Ctrl+Alt+J")));
    QVERIFY(application_->setKeyBinding("file.closeTab",
                                        QKeySequence("Ctrl+Alt+X")));

    // The native File and Edit menus expose the rebound equivalents while the
    // PDF page holds the first responder.
    NSMenuItem *find = nil;
    NSMenuItem *closeTab = nil;
    QTRY_VERIFY((find = nativeMenuItem(@"Find…")) != nil);
    QTRY_VERIFY((closeTab = nativeMenuItem(@"Close Tab")) != nil);
    QTRY_COMPARE(QString::fromNSString(find.keyEquivalent), QString("j"));
    QTRY_COMPARE(QString::fromNSString(closeTab.keyEquivalent), QString("x"));
    const auto expectedFlags =
        NSEventModifierFlagCommand | NSEventModifierFlagOption;
    QTRY_COMPARE(find.keyEquivalentModifierMask & expectedFlags, expectedFlags);
    QTRY_COMPARE(closeTab.keyEquivalentModifierMask & expectedFlags,
                 expectedFlags);

    sendChord(@"j", 38, expectedFlags, pdf.window);
    QTRY_VERIFY(first->findVisible());
    first->closeFind();
    QVERIFY(!first->findVisible());
    QTest::qWait(100);
    QVERIFY(!first->findVisible());

    // The new Close Tab chord closes the active tab.
    first->focusDocument();
    sendChord(@"x", 7, expectedFlags, pdf.window);
    QTRY_COMPARE(window->tabs().size(), 1);
    QCOMPARE(window->activeTab(), second);

    // The Preferences role still follows a customized Settings binding.
    QVERIFY(application_->setKeyBinding("app.settings",
                                        QKeySequence("Ctrl+Alt+P")));
    NSMenuItem *settingsItem = nil;
    QTRY_VERIFY((settingsItem = nativeSettingsItem()) != nil);
    QTRY_COMPARE(QString::fromNSString(settingsItem.keyEquivalent),
                 QString("p"));
    QTRY_COMPARE(settingsItem.keyEquivalentModifierMask & expectedFlags,
                 expectedFlags);
    sendChord(@"p", 35, expectedFlags, pdf.window);
    QTRY_VERIFY(findSettingsWindow() != nullptr);
    auto *panel = findSettingsWindow();
    QTRY_VERIFY(panel->isActiveWindow());
    panel->close();
    QTRY_VERIFY(!panel->isVisible());
    QTRY_VERIFY((settingsItem = nativeSettingsItem()) != nil);
    QTRY_COMPARE(QString::fromNSString(settingsItem.keyEquivalent),
                 QString("p"));
    sendChord(@",", 43, NSEventModifierFlagCommand, pdf.window);
    QTest::qWait(100);
    QVERIFY(!panel->isVisible());
    application_->resetAllKeyBindings();
}

void AdapterTest::fallbackMenuShortcuts() {
    application_->resetAllKeyBindings();
    for (auto *window : application_->windows())
        window->close();
    QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
    QVERIFY(application_->windows().isEmpty());
    QVERIFY(application_->setKeyBinding("app.settings",
                                        QKeySequence("Ctrl+Alt+J")));
    NSMenuItem *settings = nil;
    QTRY_VERIFY((settings = nativeSettingsItem()) != nil);
    QTRY_COMPARE(QString::fromNSString(settings.keyEquivalent), QString("j"));
    const auto expectedFlags =
        NSEventModifierFlagCommand | NSEventModifierFlagOption;
    QTRY_COMPARE(settings.keyEquivalentModifierMask & expectedFlags,
                 expectedFlags);

    // Without a key window AppKit cannot dispatch responder-chain menu items,
    // so only the native key equivalent is checked here. The reader window
    // test above covers dispatch through the same Preferences item.
    QVERIFY(settings.isEnabled);
    application_->resetAllKeyBindings();
}
