#pragma once
#include <functional>
#include <memory>
class QObject;

// Use the platform's regular control text size throughout the shared shell.
void configureApplicationUi();

class ApplicationEvents {
  public:
    virtual ~ApplicationEvents() = default;
};
std::unique_ptr<ApplicationEvents>
observeApplicationReopen(QObject *context, std::function<void()> reopen);
