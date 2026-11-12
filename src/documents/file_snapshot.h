#pragma once
#include <QByteArray>
#include <QString>

// Identity plus nanosecond timestamps, for both in-place and rename-over
// writes.
struct FileStamp {
    quint64 device = 0, inode = 0;
    qint64 size = 0, modifiedSeconds = 0, modifiedNanos = 0;
    qint64 changedSeconds = 0, changedNanos = 0;
    bool operator==(const FileStamp &) const = default;
};

struct FileSnapshot {
    QByteArray bytes;
    FileStamp stamp;
    QString error;
};

bool inspectFile(const QString &path, FileStamp &stamp);
FileSnapshot readFileSnapshot(const QString &path);
