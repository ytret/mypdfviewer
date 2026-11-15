#include "scroll_session.h"
#include <stdexcept>

namespace preview {
Point fromNative(Point p, double height, double viewportHeight, bool flipped) {
    return {p.x, flipped ? p.y : height - p.y - viewportHeight};
}

Point aligned(Point p, double scale) {
    return {std::round(p.x * scale) / scale, std::round(p.y * scale) / scale};
}

Geometry::Geometry(std::vector<PageLayout> pages, Size content)
    : pages_(std::move(pages)), content_(content) {
    double bottom = -INFINITY;
    for (const auto &p : pages_) {
        if (p.crop.origin.y < bottom || p.crop.size.width <= 0 ||
            p.crop.size.height <= 0)
            throw std::invalid_argument("Invalid continuous page layout");

        bottom = p.crop.origin.y + p.crop.size.height;
    }
}

Point Geometry::clamp(Point p, Size v) const {
    return {std::clamp(p.x, 0.0, std::max(0.0, content_.width - v.width)),
            std::clamp(p.y, 0.0, std::max(0.0, content_.height - v.height))};
}

std::vector<unsigned> Geometry::visible(Point p, Size v) const {
    std::vector<unsigned> result;
    auto it = std::lower_bound(
        pages_.begin(), pages_.end(), p.y,
        [](const PageLayout &page, double y) {
            return page.crop.origin.y + page.crop.size.height <= y;
        });
    for (; it != pages_.end() && it->crop.origin.y < p.y + v.height; ++it)
        if (it->crop.origin.x < p.x + v.width &&
            it->crop.origin.x + it->crop.size.width > p.x)
            result.push_back(it->index);

    return result;
}

std::optional<Anchor> Geometry::anchor(Point p) const {
    if (pages_.empty()) return {};

    auto it = std::upper_bound(pages_.begin(), pages_.end(), p.y,
                               [](double y, const PageLayout &page) {
                                   return y < page.crop.origin.y;
                               });
    if (it != pages_.begin()) --it;

    // Preserve positions in page gaps and margins as well as inside paper.
    return Anchor{it->index,
                  {(p.x - it->crop.origin.x) / it->crop.size.width,
                   (p.y - it->crop.origin.y) / it->crop.size.height}};
}

std::optional<Point> Geometry::restore(Anchor a) const {
    for (const auto &p : pages_)
        if (p.index == a.page)
            return Point{p.crop.origin.x + a.normalized.x * p.crop.size.width,
                         p.crop.origin.y + a.normalized.y * p.crop.size.height};

    return {};
}

void ScrollSession::input(Point p, double now) {
    if (state_ != State::Scrolling) ++generation_;

    state_ = State::Scrolling;
    offset_ = p;
    lastInput_ = now;
    failed_ = false;
}

void ScrollSession::stop() {
    if (state_ == State::Scrolling) state_ = State::Settling;
}

void ScrollSession::tick(double now) {
    if (state_ == State::Scrolling) stop();

    if (state_ == State::Settling && now - lastInput_ >= settleDelay)
        state_ = State::PreviewIdle;
}

void ScrollSession::invalidate(std::uint64_t revision, std::uint64_t layout,
                               Point p) {
    ++generation_;
    revision_ = revision;
    layout_ = layout;
    offset_ = p;

    state_ = State::PreviewIdle;
    failed_ = false;
}

std::optional<Target> ScrollSession::demand() {
    if (state_ == State::Syncing) return {};

    if (state_ == State::Scrolling || state_ == State::Settling) ++generation_;

    state_ = State::Syncing;
    return Target{generation_, revision_, layout_, ++attempt_, offset_};
}

bool ScrollSession::current(const Target &t) const {
    return state_ == State::Syncing &&
           t == Target{generation_, revision_, layout_, attempt_, offset_};
}

std::optional<Target> ScrollSession::retry(const Target &t) {
    if (!current(t)) return {};

    Target next = t;
    next.attempt = ++attempt_;
    return next;
}

bool ScrollSession::settle(const Target &t) {
    if (!current(t)) return false;

    state_ = State::Settled;
    failed_ = false;
    return true;
}

void ScrollSession::fail(const Target &t) {
    if (current(t)) {
        state_ = State::PreviewIdle;
        failed_ = true;
    }
}

SyncController::SyncController(ScrollSession &s,
                               std::function<void(Point, bool)> move,
                               std::function<bool()> ready,
                               std::function<void(bool)> completed)
    : session_(s), move_(std::move(move)), ready_(std::move(ready)),
      completed_(std::move(completed)) {}

bool SyncController::demand(double now) {
    auto target = session_.demand();
    if (!target) return false;

    target_ = target;
    started_ = now;
    retries_ = 0;
    evidence_ = retryPending_ = false;
    move_(target->offset, false);

    return true;
}

void SyncController::poll(double now) {
    if (!target_) return;

    const auto target = *target_;
    if (!session_.current(target)) {
        target_.reset();
        return;
    }

    if (retryPending_) {
        retryPending_ = false;
        started_ = now;
        target_ = session_.retry(target);
        if (!target_) return;

        move_(target_->offset, true);
        return;
    }

    const bool ready = ready_();
    if (!session_.current(target)) {
        target_.reset();
        return;
    }

    if (ready && evidence_) {
        target_.reset();
        if (session_.settle(target)) completed_(true);
    } else if (ready)
        evidence_ = true;
    else {
        evidence_ = false;
        if (now - started_ >= readinessTimeout) {
            if (retries_++ == 0)
                retryPending_ = true;
            else {
                target_.reset();
                session_.fail(target);
                completed_(false);
            }
        }
    }
}
} // namespace preview
