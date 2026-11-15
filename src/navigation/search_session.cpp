#include "navigation/search_session.h"

#include <algorithm>

namespace {
bool before(const SearchResult &a, const SearchResult &b) {
    if (a.page != b.page) return a.page < b.page;
    return a.indexOnPage < b.indexOnPage;
}
} // namespace

SearchSession::SearchSession(QObject *parent) : QObject(parent) {}

void SearchSession::start(const SearchRequest &request) {
    request_ = request;
    results_.clear();
    ids_.clear();
    currentId_ = 0;
    state_ = State::Searching;
    truncated_ = false;
    autoJumped_ = false;
    autoJumpDismissed_ = false;
    error_.clear();
    emit changed();
}

void SearchSession::addResults(const QVector<SearchResult> &results) {
    if (state_ == State::Idle || state_ == State::Failed) return;

    std::optional<SearchResultId> autoTarget;
    for (const auto &result : results) {
        if (!autoJumped_ && !autoJumpDismissed_ && !autoTarget &&
            result.page >= request_.originPage)
            autoTarget = result.id;

        if (ids_.contains(result.id)) continue;
        ids_.insert(result.id);
        results_.append(result);
    }
    if (results.isEmpty()) return;

    std::stable_sort(results_.begin(), results_.end(), before);
    if (autoTarget) {
        autoJumped_ = true;
        select(*autoTarget, true);
    }
    emit changed();
}

void SearchSession::finish(bool truncated) {
    if (state_ == State::Idle || state_ == State::Failed) return;

    state_ = State::Finished;
    truncated_ = truncated;
    if (!currentId_ && !autoJumped_ && !autoJumpDismissed_) selectFallback();
    emit changed();
}

void SearchSession::fail(const QString &message) {
    if (state_ == State::Idle) return;

    state_ = State::Failed;
    error_ = message;
    emit changed();
}

void SearchSession::clear() {
    request_ = {};
    results_.clear();
    ids_.clear();
    currentId_ = 0;
    state_ = State::Idle;
    truncated_ = false;
    autoJumped_ = false;
    autoJumpDismissed_ = false;
    error_.clear();
    emit changed();
}

const SearchResult *SearchSession::currentResult() const {
    const int index = currentIndex();
    return index < 0 ? nullptr : &results_[index];
}

int SearchSession::currentIndex() const {
    if (!currentId_) return -1;
    for (int i = 0; i < results_.size(); ++i)
        if (results_[i].id == currentId_) return i;
    return -1;
}

bool SearchSession::next() {
    if (results_.isEmpty()) return false;

    markAutoJumpComplete();
    int index = currentIndex();
    index = index < 0 ? 0 : (index + 1) % results_.size();
    select(results_[index].id, true);
    return true;
}

bool SearchSession::previous() {
    if (results_.isEmpty()) return false;

    markAutoJumpComplete();
    int index = currentIndex();
    index = index < 0 ? results_.size() - 1
                      : (index - 1 + results_.size()) % results_.size();
    select(results_[index].id, true);
    return true;
}

void SearchSession::markAutoJumpComplete() { autoJumpDismissed_ = true; }

void SearchSession::select(SearchResultId id, bool reveal) {
    if (id == currentId_) return;

    currentId_ = id;
    emit currentChanged(currentId_, reveal);
}

void SearchSession::selectFallback() {
    if (results_.isEmpty()) return;

    auto first = std::find_if(results_.cbegin(), results_.cend(),
                              [this](const SearchResult &result) {
                                  return result.page >= request_.originPage;
                              });
    if (first == results_.cend()) first = results_.cbegin();
    autoJumped_ = true;
    select(first->id, true);
}

QString SearchSession::statusText() const {
    switch (state_) {
    case State::Idle:
        return {};
    case State::Failed:
        return error_.isEmpty() ? QStringLiteral("Search failed.") : error_;
    case State::Searching:
        return results_.isEmpty()
                   ? QStringLiteral("Searching…")
                   : QStringLiteral("Searching… (%1)").arg(results_.size());
    case State::Finished:
        break;
    }

    if (results_.isEmpty())
        return truncated_ ? QStringLiteral("1000+ matches")
                          : QStringLiteral("No matches");

    const int index = currentIndex();
    if (truncated_)
        return index < 0 ? QStringLiteral("1000+ matches")
                         : QStringLiteral("%1 of 1000+").arg(index + 1);
    return index < 0
               ? QStringLiteral("%1 matches").arg(results_.size())
               : QStringLiteral("%1 of %2").arg(index + 1).arg(results_.size());
}
