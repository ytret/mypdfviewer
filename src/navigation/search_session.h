#pragma once

#include "documents/search.h"

#include <QObject>
#include <QSet>
#include <QString>
#include <optional>

// GUI-free accumulation and navigation state for one find session. The
// adapter owns native match objects and highlight geometry; this class owns
// only the public search results and the current result ID.
class SearchSession final : public QObject {
    Q_OBJECT
  public:
    enum class State { Idle, Searching, Finished, Failed };

    explicit SearchSession(QObject *parent = nullptr);

    void start(const SearchRequest &request);
    void addResults(const QVector<SearchResult> &results);
    void finish(bool truncated);
    void fail(const QString &message);
    void clear();

    bool next();
    bool previous();
    // Stop the one-time automatic reveal without moving the current result.
    void markAutoJumpComplete();

    State state() const { return state_; }
    const SearchRequest &request() const { return request_; }
    const QVector<SearchResult> &results() const { return results_; }
    const SearchResult *currentResult() const;
    SearchResultId currentId() const { return currentId_; }
    int currentIndex() const;
    bool hasResults() const { return !results_.isEmpty(); }
    bool truncated() const { return truncated_; }
    bool canNext() const { return !results_.isEmpty(); }
    bool canPrevious() const { return !results_.isEmpty(); }
    QString statusText() const;

  signals:
    void changed();
    // The current result changed. When reveal is true the shell should bring
    // the result into view.
    void currentChanged(SearchResultId id, bool reveal);

  private:
    void select(SearchResultId id, bool reveal);
    void selectFallback();

    SearchRequest request_;
    QVector<SearchResult> results_;
    QSet<SearchResultId> ids_;
    SearchResultId currentId_ = 0;
    State state_ = State::Idle;
    bool truncated_ = false;
    bool autoJumped_ = false;
    bool autoJumpDismissed_ = false;
    QString error_;
};
