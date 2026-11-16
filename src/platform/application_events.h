#pragma once
#include <QKeySequence>
#include <functional>
#include <memory>
class QObject;
class QMenu;

// Use the platform's regular control text size throughout the shared shell.
void configureApplicationUi();

#ifdef __APPLE__
void setNativeWindowMenu(QMenu *menu);
// Qt's Preferences role pins the native key equivalent to Command+,. Keep the
// application-menu item in sync with a customized Settings binding.
void updateNativeSettingsShortcut(const QKeySequence &sequence);
#endif

class ApplicationEvents {
  public:
    virtual ~ApplicationEvents() = default;
};

std::unique_ptr<ApplicationEvents>
observeApplicationReopen(QObject *context, std::function<void()> reopen);
