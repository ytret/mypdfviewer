#pragma once

#include "documents/pdf_document.h"

struct AppSettings {
    bool reopenSession = true;
    bool restoreReadingState = true;
    ZoomMode zoom = ZoomMode::FitWidth;
    int customZoomPercent = 100;
    AppearanceMode pageColors = AppearanceMode::FollowSystem;
    bool showContents = true;
    bool followReading = true;

    bool operator==(const AppSettings &) const = default;
};
