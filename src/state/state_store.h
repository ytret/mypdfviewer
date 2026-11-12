#pragma once
#include "documents/pdf_document.h"
#include <QJsonObject>
#include <QRect>
#include <QUuid>

struct ReadingState {
    ViewState view;
    QJsonObject sidebar;
};

struct SavedDocument {
    QUuid id;
    QString path;
    quint64 device = 0;
    quint64 inode = 0;
    ReadingState resume;
    quint64 activity = 0;
};

struct SavedTab {
    QUuid id;
    QUuid document;
    ReadingState reading;
    quint64 activity = 0;
};

struct SavedWindow {
    QUuid id;
    QRect geometry;
    bool maximized = false;
    QUuid active;
    QList<SavedTab> tabs;
};

struct SessionState {
    QList<SavedDocument> documents;
    QList<SavedWindow> windows;
};

// One atomic checkpoint keeps session and resume index consistent. On invalid
// input writes are disabled for this run, leaving the original file untouched.
class StateStore final {
  public:
    explicit StateStore(QString directory);
    SessionState read(QString &warning);
    bool write(const SessionState &state, QString &error);
    QString path() const;
    static QByteArray encode(const SessionState &state);
    static std::optional<SessionState> decode(const QByteArray &bytes,
                                              QString &error);

  private:
    QString directory_;
    bool writable_ = true;
};
