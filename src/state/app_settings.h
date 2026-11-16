#pragma once

#include "documents/pdf_document.h"

#include <QKeySequence>
#include <QMap>
#include <QString>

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
    // Overrides only, keyed by command ID. Empty sequences mean unbound;
    // entries equal to the default are normalized away by KeyBindings.
    QMap<QString, QKeySequence> keyBindings;

    bool operator==(const AppSettings &) const = default;
};
