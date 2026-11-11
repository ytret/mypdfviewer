#include "platform/application_events.h"

void configureApplicationUi() {}

std::unique_ptr<ApplicationEvents>
observeApplicationReopen(QObject *, std::function<void()>) {
    return std::make_unique<ApplicationEvents>();
}
