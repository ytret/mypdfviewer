#include "platform/application_events.h"
#import <AppKit/AppKit.h>
#include <QApplication>
#include <QFontDatabase>
#include <QMenu>
#include <QPointer>
#include <QTimer>
#import <objc/runtime.h>

namespace {
// Qt owns NSApplication's delegate. Wrap only its reopen method and retain its
// original behavior; the callback is queued with a guarded QObject lifetime.
class MacApplicationEvents final : public ApplicationEvents {
  public:
    MacApplicationEvents(QObject *context, std::function<void()> reopen) {
        target_ = [NSApp.delegate class];
        selector_ = @selector(applicationShouldHandleReopen:hasVisibleWindows:);
        Method method = class_getInstanceMethod(target_, selector_);
        original_ = method ? method_getImplementation(method) : nullptr;

        IMP original = original_;
        QPointer<QObject> guard(context);
        replacement_ = imp_implementationWithBlock(^BOOL(
            id delegate, NSApplication *application, BOOL visible) {
          BOOL result = YES;
          if (original)
              result = ((BOOL (*)(id, SEL, NSApplication *, BOOL))original)(
                  delegate,
                  @selector(applicationShouldHandleReopen:hasVisibleWindows:),
                  application, visible);
          if (!visible && guard) QTimer::singleShot(0, guard, reopen);
          return result;
        });

        class_replaceMethod(target_, selector_, replacement_, "B@:@B");
    }
    ~MacApplicationEvents() override {
        class_replaceMethod(target_, selector_,
                            original_ ? original_
                                      : reinterpret_cast<IMP>(defaultReopen),
                            "B@:@B");

        imp_removeBlock(replacement_);
    }

  private:
    static BOOL defaultReopen(id, SEL, NSApplication *, BOOL) { return YES; }
    Class target_;
    SEL selector_;
    IMP original_;
    IMP replacement_;
};
} // namespace

void configureApplicationUi() {
    auto font = QFontDatabase::systemFont(QFontDatabase::GeneralFont);

    // An explicit application font also replaces Qt's smaller per-class fonts
    // (notably 11-point tab/tool/status text). Points remain display
    // independent.
    font.setPointSizeF(NSFont.systemFontSize);

    QApplication::setFont(font);
}

void setNativeWindowMenu(QMenu *menu) {
    NSMenu *nativeMenu = menu ? menu->toNSMenu() : nil;
    const SEL minimizeAction = @selector(performMiniaturize:);

    if (nativeMenu && [nativeMenu indexOfItemWithTarget:nil
                                              andAction:minimizeAction] == -1) {
        // AppKit augments these standard items with the system tiling commands.
        auto *minimize = [[NSMenuItem alloc] initWithTitle:@"Minimize"
                                                    action:minimizeAction
                                             keyEquivalent:@"m"];
        auto *zoom = [[NSMenuItem alloc] initWithTitle:@"Zoom"
                                                action:@selector(performZoom:)
                                         keyEquivalent:@""];
        auto *front =
            [[NSMenuItem alloc] initWithTitle:@"Bring All to Front"
                                       action:@selector(arrangeInFront:)
                                keyEquivalent:@""];

        [nativeMenu insertItem:minimize atIndex:0];
        [nativeMenu insertItem:zoom atIndex:1];
        [nativeMenu insertItem:front atIndex:2];
        [nativeMenu insertItem:NSMenuItem.separatorItem atIndex:3];
    }

    if (NSApp.windowsMenu != nativeMenu) NSApp.windowsMenu = nativeMenu;
}

namespace {
constexpr NSInteger settingsItemTag = 0x534554;

NSMenuItem *settingsMenuItem() {
    NSMenu *appMenu = NSApp.mainMenu.itemArray.firstObject.submenu;
    for (NSMenuItem *item in appMenu.itemArray)
        if (item.tag == settingsItemTag) return item;

    // Qt creates the role item with the conventional Command+, until a custom
    // binding replaces it, so that is the reliable way to find it first.
    for (NSMenuItem *item in appMenu.itemArray)
        if (item.action == @selector(qt_itemFired:) &&
            [item.keyEquivalent isEqualToString:@","] &&
            (item.keyEquivalentModifierMask & NSEventModifierFlagCommand)) {
            item.tag = settingsItemTag;
            return item;
        }

    // macOS may already have localized or renamed the item.
    for (NSMenuItem *item in appMenu.itemArray)
        if (item.action == @selector(qt_itemFired:) &&
            ([item.title containsString:@"Preferences"] ||
             [item.title containsString:@"Settings"])) {
            item.tag = settingsItemTag;
            return item;
        }
    return nil;
}

NSEventModifierFlags nativeModifiers(Qt::KeyboardModifiers modifiers) {
    NSEventModifierFlags result = 0;
    if (modifiers & Qt::ControlModifier) result |= NSEventModifierFlagCommand;
    if (modifiers & Qt::AltModifier) result |= NSEventModifierFlagOption;
    if (modifiers & Qt::MetaModifier) result |= NSEventModifierFlagControl;
    if (modifiers & Qt::ShiftModifier) result |= NSEventModifierFlagShift;
    return result;
}
} // namespace

namespace {
QKeySequence &settingsSequence() {
    static QKeySequence sequence;
    return sequence;
}

void applyNativeSettingsShortcut();

void observeNativeMenuChanges() {
    static bool installed = false;
    if (installed) return;
    installed = true;

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:NSWindowDidBecomeKeyNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *) {
                      applyNativeSettingsShortcut();
                    }];
    [center addObserverForName:NSMenuDidAddItemNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *) {
                      applyNativeSettingsShortcut();
                    }];
}

void applyNativeSettingsShortcut() {
    const QKeySequence sequence = settingsSequence();
    NSMenuItem *item = settingsMenuItem();
    if (!item) return;

    if (sequence.isEmpty()) {
        item.keyEquivalent = @"";
        item.keyEquivalentModifierMask = 0;
        return;
    }

    const QKeyCombination combination = sequence[0];
    const int key = combination.key();
    NSEventModifierFlags modifiers =
        nativeModifiers(combination.keyboardModifiers());
    unichar character = 0;
    if (key >= Qt::Key_A && key <= Qt::Key_Z) {
        character = 'a' + (key - Qt::Key_A);
    } else if (key >= Qt::Key_0 && key <= Qt::Key_9) {
        character = '0' + (key - Qt::Key_0);
    } else if (key >= Qt::Key_F1 && key <= Qt::Key_F12) {
        character = NSF1FunctionKey + (key - Qt::Key_F1);
        modifiers |= NSEventModifierFlagFunction;
    } else {
        const QString text = sequence.toString(QKeySequence::NativeText);
        if (text.isEmpty()) return;
        character = text.at(text.size() - 1).toLower().unicode();
    }

    item.keyEquivalent =
        QString::fromUtf16(reinterpret_cast<const char16_t *>(&character), 1)
            .toNSString();
    item.keyEquivalentModifierMask = modifiers;
}
} // namespace

void updateNativeSettingsShortcut(const QKeySequence &sequence) {
    settingsSequence() = sequence;
    observeNativeMenuChanges();
    applyNativeSettingsShortcut();
}

std::unique_ptr<ApplicationEvents>
observeApplicationReopen(QObject *context, std::function<void()> reopen) {
    return std::make_unique<MacApplicationEvents>(context, std::move(reopen));
}
