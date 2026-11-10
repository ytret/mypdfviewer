#pragma once
#include "documents/pdf_document.h"

// Scrolling changes the current location, not the history. Every jump supplies
// its actual departure; Back/Forward therefore retain within-page positions.
class NavigationHistory {
  public:
    void record(const ViewState &departure) {
        back_.append(departure);
        forward_.clear();
    }
    bool canBack() const { return !back_.isEmpty(); }
    bool canForward() const { return !forward_.isEmpty(); }
    std::optional<ViewState> back(const ViewState &departure) {
        if (!canBack()) return {};
        forward_.append(departure);
        return back_.takeLast();
    }
    std::optional<ViewState> forward(const ViewState &departure) {
        if (!canForward()) return {};
        back_.append(departure);
        return forward_.takeLast();
    }

    void prune(int pageCount) {
        auto invalid = [pageCount](const ViewState &state) {
            return state.anchor.page < 0 || state.anchor.page >= pageCount;
        };
        back_.removeIf(invalid);
        forward_.removeIf(invalid);
    }

  private:
    QVector<ViewState> back_, forward_;
};
