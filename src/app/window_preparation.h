#pragma once

class QWidget;

// Narrow presentation hook for tests that need to place application-created
// windows on a selected display before they become visible. Production leaves
// the hook unset, so normal window placement is unchanged.
namespace window_preparation {
using Hook = void (*)(QWidget *);

void setHook(Hook hook);
void prepare(QWidget *window);
} // namespace window_preparation
