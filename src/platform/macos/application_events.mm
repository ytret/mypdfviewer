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

std::unique_ptr<ApplicationEvents>
observeApplicationReopen(QObject *context, std::function<void()> reopen) {
    return std::make_unique<MacApplicationEvents>(context, std::move(reopen));
}
