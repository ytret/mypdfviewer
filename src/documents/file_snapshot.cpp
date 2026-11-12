#include "file_snapshot.h"
#include <QFile>
#include <sys/stat.h>

namespace {
FileStamp stampOf(const struct stat &s) {
#ifdef Q_OS_MACOS
    const auto m = s.st_mtimespec, c = s.st_ctimespec;
#else
    const auto m = s.st_mtim, c = s.st_ctim;
#endif
    return {quint64(s.st_dev), quint64(s.st_ino), s.st_size, m.tv_sec,
            m.tv_nsec,         c.tv_sec,          c.tv_nsec};
}
} // namespace

bool inspectFile(const QString &path, FileStamp &stamp) {
    struct stat info{};
    if (::stat(QFile::encodeName(path).constData(), &info) != 0 ||
        !S_ISREG(info.st_mode))
        return false;

    stamp = stampOf(info);
    return true;
}

FileSnapshot readFileSnapshot(const QString &path) {
    FileSnapshot result;
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) {
        result.error = file.errorString();
        return result;
    }

    struct stat before{}, after{};
    if (::fstat(file.handle(), &before) != 0 || !S_ISREG(before.st_mode)) {
        result.error = "Cannot inspect the PDF.";
        return result;
    }

    result.bytes = file.readAll();
    FileStamp location;
    if (file.error() != QFileDevice::NoError) {
        result.error = file.errorString();
    } else if (::fstat(file.handle(), &after) != 0 ||
               !inspectFile(path, location) ||
               stampOf(before) != stampOf(after) ||
               stampOf(after) != location ||
               result.bytes.size() != after.st_size) {
        result.error = "The PDF changed while being read.";
    }

    result.stamp = stampOf(before);
    if (!result.error.isEmpty()) result.bytes.clear();

    return result;
}
