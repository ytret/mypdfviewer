#include "document_registry.h"
#include "navigation/outline_model.h"
#include <QDir>
#include <QFile>
#include <QFileInfo>
#ifdef Q_OS_UNIX
#include <sys/stat.h>
#endif

namespace {
void identity(const QString &path, quint64 &device, quint64 &inode) {
    device = inode = 0;
#ifdef Q_OS_UNIX
    struct stat info{};
    if (::stat(QFile::encodeName(path).constData(), &info) == 0) {
        device = info.st_dev;
        inode = info.st_ino;
    }
#endif
}
} // namespace

DocumentHandle DocumentRegistry::resolve(const QString &path) {
    QFileInfo info(path);
    QString resolved = info.canonicalFilePath();
    if (resolved.isEmpty()) {
        const auto parent = info.dir().canonicalPath();
        resolved = parent.isEmpty() ? QDir::cleanPath(info.absoluteFilePath())
                                    : QDir(parent).filePath(info.fileName());
    }
    quint64 device, inode;
    identity(resolved, device, inode);
    for (auto it = records_.begin(); it != records_.end();) {
        auto record = it->lock();
        if (!record) {
            it = records_.erase(it);
            continue;
        }
        ++it;
        if (record->path == resolved ||
            (inode && record->inode == inode && record->device == device)) {
            // A rename keeps the document ID; same-path replacement does too.
            const bool moved = record->path != resolved;
            record->path = resolved;
            if (inode) {
                record->device = device;
                record->inode = inode;
            }
            if (moved) emit documentChanged(record.get());
            return record;
        }
    }
    auto record = std::make_shared<DocumentRecord>();
    record->path = resolved;
    record->device = device;
    record->inode = inode;
    records_.append(record);
    load(record);
    return record;
}

bool DocumentRegistry::load(const DocumentHandle &document) {
    document->loadAttempted = true;
    auto revision = preparePdfDocument(document->path, ++document->generation,
                                       document->error);
    if (revision) {
        document->revision = std::move(revision);
        document->outline = std::make_shared<OutlineModel>(document->revision);
        document->error.clear();
        identity(document->path, document->device, document->inode);
    }
    emit documentChanged(document.get());
    return bool(document->revision);
}

DocumentHandle DocumentRegistry::restore(const DocumentId &id,
                                         const QString &path, quint64 device,
                                         quint64 inode) {
    for (const auto &weak : records_)
        if (auto record = weak.lock();
            record && (record->id == id || record->path == path))
            return record;
    auto record = std::make_shared<DocumentRecord>();
    record->id = id;
    record->path = path;
    record->device = device;
    record->inode = inode;
    record->error = "PDF has not been loaded. Use Retry or Locate.";
    records_.append(record);
    return record;
}
bool DocumentRegistry::relocate(const DocumentHandle &document,
                                const QString &path) {
    QFileInfo info(path);
    auto canonical = info.canonicalFilePath();
    if (canonical.isEmpty()) return false;
    // Validate before replacing the shared record, so a bad Locate retains
    // state.
    QString error;
    auto revision =
        preparePdfDocument(canonical, document->generation + 1, error);
    if (!revision) {
        document->error = error;
        emit documentChanged(document.get());
        return false;
    }
    document->loadAttempted = true;
    document->path = canonical;
    document->generation++;
    document->revision = std::move(revision);
    document->outline = std::make_shared<OutlineModel>(document->revision);
    document->error.clear();
    identity(canonical, document->device, document->inode);
    emit documentChanged(document.get());
    return true;
}
