#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <functional>
#include <optional>
#include <vector>

namespace preview {
struct Point {
    double x = 0, y = 0;
    bool operator==(const Point &) const = default;
};
struct Size {
    double width = 0, height = 0;
};
struct Rect {
    Point origin;
    Size size;
};
struct PageLayout {
    unsigned index;
    Rect crop;
    int rotation = 0;
    double backingScale = 1;
};
struct Anchor {
    unsigned page;
    Point normalized;
};
// Canonical document coordinates are top-left, including in unflipped AppKit
// views.
Point fromNative(Point point, double height, double viewportHeight,
                 bool flipped);
Point aligned(Point point, double backingScale);
class Geometry {
  public:
    // Layout is captured outside scrolling, sorted top to bottom, with
    // nonoverlapping rows.
    Geometry(std::vector<PageLayout> pages, Size content);
    Point clamp(Point offset, Size viewport) const;
    std::vector<unsigned> visible(Point offset, Size viewport) const;
    std::optional<Anchor> anchor(Point offset) const;
    std::optional<Point> restore(Anchor anchor) const;
    const std::vector<PageLayout> &pages() const { return pages_; }

  private:
    std::vector<PageLayout> pages_;
    Size content_;
};
enum class State { Settled, Scrolling, Settling, PreviewIdle, Syncing };
struct Target {
    std::uint64_t generation, revision, layout, attempt;
    Point offset;
    bool operator==(const Target &) const = default;
};

// Clock values are monotonic milliseconds, supplied by the adapter (and
// deterministic tests).
class ScrollSession {
  public:
    static constexpr double settleDelay = 120;
    State state() const { return state_; }
    Point offset() const { return offset_; }
    std::uint64_t generation() const { return generation_; }
    bool previewsVisible() const { return state_ != State::Settled; }
    bool handoffFailed() const { return failed_; }
    void input(Point offset, double now);
    void stop();
    void tick(double now);
    void invalidate(std::uint64_t revision, std::uint64_t layout, Point offset);
    std::optional<Target> demand();
    bool current(const Target &target) const;
    std::optional<Target> retry(const Target &target);
    bool settle(const Target &target);
    void fail(const Target &target);

  private:
    State state_ = State::Settled;
    Point offset_;
    std::uint64_t generation_ = 0, revision_ = 0, layout_ = 0, attempt_ = 0;
    double lastInput_ = 0;
    bool failed_ = false;
};

// Adapter callbacks run on the main thread. poll() is called once per run-loop
// turn. move applies the bounded target. Its retry argument preserves draw
// evidence from the first attempt at that same target instead of resetting the
// probe.
class SyncController {
  public:
    static constexpr double readinessTimeout = 250;
    SyncController(ScrollSession &session,
                   std::function<void(Point, bool)> move,
                   std::function<bool()> ready,
                   std::function<void(bool)> completed);
    bool demand(double now);
    void poll(double now);

  private:
    ScrollSession &session_;
    std::function<void(Point, bool)> move_;
    std::function<bool()> ready_;
    std::function<void(bool)> completed_;
    std::optional<Target> target_;
    double started_ = 0;
    unsigned retries_ = 0;
    bool evidence_ = false, retryPending_ = false;
};
} // namespace preview
