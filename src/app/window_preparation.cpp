#include "window_preparation.h"

namespace window_preparation {
namespace {
Hook installedHook = nullptr;
} // namespace

void setHook(Hook hook) { installedHook = hook; }

void prepare(QWidget *window) {
    if (installedHook && window) installedHook(window);
}
} // namespace window_preparation
