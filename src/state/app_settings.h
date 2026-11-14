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
    // Always select the section at the reading position. Settings-only; it
    // is not restored per tab.
    bool highlightReading = true;

    bool operator==(const AppSettings &) const = default;
};
