#pragma once
#include <functional>
#include <memory>
class QObject;
class QMenu;

// Use the platform's regular control text size throughout the shared shell.
void configureApplicationUi();

#ifdef __APPLE__
void setNativeWindowMenu(QMenu *menu);
#endif

class ApplicationEvents {
  public:
    virtual ~ApplicationEvents() = default;
};

std::unique_ptr<ApplicationEvents>
observeApplicationReopen(QObject *context, std::function<void()> reopen);
