#pragma once
#include <functional>
#include <memory>
class QObject;

class ApplicationEvents {
  public:
    virtual ~ApplicationEvents() = default;
};
std::unique_ptr<ApplicationEvents>
observeApplicationReopen(QObject *context, std::function<void()> reopen);
