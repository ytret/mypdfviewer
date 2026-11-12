#include "document_registry.h"
#include "navigation/outline_model.h"
#include <QDir>
#include <QFileInfo>
#include <QSet>

namespace {
QString resolvedPath(const QString &path) {
    QFileInfo info(path);
    auto canonical = info.canonicalFilePath();
    if (!canonical.isEmpty()) return canonical;

    const auto parent = info.dir().canonicalPath();
    return parent.isEmpty() ? QDir::cleanPath(info.absoluteFilePath())
                            : QDir(parent).filePath(info.fileName());
}
} // namespace

DocumentRegistry::DocumentRegistry(QObject *parent) : QObject(parent) {
    readers_.setMaxThreadCount(2);
    connect(&watcher_, &QFileSystemWatcher::fileChanged, this,
            &DocumentRegistry::fileChanged);
    connect(&watcher_, &QFileSystemWatcher::directoryChanged, this,
            &DocumentRegistry::fileChanged);
}

DocumentRegistry::~DocumentRegistry() {
    // Workers only read bytes. Queued completions are receiver-bound and Qt
    // removes them when this QObject dies; never hold a record alive for a
    // read.
    readers_.clear();
    readers_.waitForDone();

    for (const auto &weak : records_)
        if (auto record = weak.lock())
            disconnect(record.get(), nullptr, this, nullptr);
}

void DocumentRegistry::track(const DocumentHandle &document) {
    records_.append(document);
    document->reloadTimer.setSingleShot(true);
    std::weak_ptr<DocumentRecord> weak = document;
    connect(&document->reloadTimer, &QTimer::timeout, this, [this, weak] {
        if (auto record = weak.lock()) reload(record);
    });
    connect(document.get(), &QObject::destroyed, this,
            [this] { refreshWatches(); });

    refreshWatches();
}

void DocumentRegistry::refreshWatches() {
    QSet<QString> paths, directories;
    for (auto it = records_.begin(); it != records_.end();) {
        auto record = it->lock();
        if (!record) {
            it = records_.erase(it);
            continue;
        }

        ++it;
        if (!record->loadAttempted) continue;

        if (QFileInfo::exists(record->path)) paths.insert(record->path);

        // Also observe the closest existing ancestor if the parent disappeared.
        QDir parent = QFileInfo(record->path).dir();
        while (!parent.exists() && parent.cdUp()) {}

        if (parent.exists()) directories.insert(parent.absolutePath());
    }

    auto sync = [this](const QStringList &current,
                       const QSet<QString> &desired) {
        for (const auto &path : current)
            if (!desired.contains(path)) watcher_.removePath(path);

        for (const auto &path : desired)
            if (!current.contains(path)) watcher_.addPath(path);
    };
    sync(watcher_.files(), paths);
    sync(watcher_.directories(), directories);
}

bool DocumentRegistry::findRename(const DocumentHandle &document) {
    if (!document->inode || QFileInfo::exists(document->path)) return false;

    // Only inspect siblings in the watched directory, never search the disk.
    for (const auto &entry :
         QFileInfo(document->path)
             .dir()
             .entryInfoList(QDir::Files | QDir::Hidden | QDir::NoSymLinks)) {
        FileStamp stamp;
        if (inspectFile(entry.absoluteFilePath(), stamp) &&
            stamp.inode == document->inode &&
            stamp.device == document->device) {
            document->path = entry.absoluteFilePath();
            emit documentChanged(document.get());
            return true;
        }
    }

    return false;
}

void DocumentRegistry::fileChanged(const QString &path) {
    // An event invalidates an in-flight result immediately, before debounce.
    const auto records = records_;
    for (const auto &weak : records) {
        auto record = weak.lock();
        if (!record || !record->loadAttempted) continue;

        const auto parent = QFileInfo(record->path).absolutePath();
        if (record->path != path && parent != path &&
            !parent.startsWith(path + '/'))
            continue;

        findRename(record);

        FileStamp stamp;
        if (!record->preparing && record->error.isEmpty() &&
            inspectFile(record->path, stamp) && stamp == record->stamp)
            continue;

        schedule(record, 250, true);
    }

    refreshWatches(); // QFileSystemWatcher drops a replaced/unlinked file
                      // watch.
}

void DocumentRegistry::schedule(const DocumentHandle &document, int delay,
                                bool newEvent) {
    ++document->generation;
    document->preparing = false;
    if (newEvent) document->retries = 0;

    document->reloadTimer.start(delay);
}

void DocumentRegistry::failed(const DocumentHandle &document,
                              const QString &error) {
    document->preparing = false;
    document->error = error;

    // Four retries (0.5, 1, 2, 4 seconds), then wait for an event or explicit
    // Retry.
    if (document->retries < 4)
        schedule(document, 500 << document->retries++, false);

    emit documentChanged(document.get());
    refreshWatches();
}

bool DocumentRegistry::publish(const DocumentHandle &document,
                               PdfRevision revision, const QString &path,
                               const FileStamp &stamp) {
    // Retain both old revision and outline until every native view accepts.
    bool accepted = true;
    emit revisionStaging(document.get(), revision, accepted);
    if (!accepted) {
        emit revisionFinished(document.get(), false);
        failed(document, "The updated PDF could not be attached. The previous "
                         "version is still open.");
        return false;
    }

    const auto previousRevision = document->revision;
    const auto previousOutline = document->outline;
    document->path = path;
    document->revision = std::move(revision);
    document->outline = std::make_shared<OutlineModel>(document->revision);
    document->stamp = stamp;
    document->device = stamp.device;
    document->inode = stamp.inode;
    document->error.clear();
    document->preparing = false;
    document->retries = 0;

    emit revisionFinished(document.get(), true);
    emit documentChanged(document.get());
    refreshWatches();

    return true;
}

void DocumentRegistry::reload(const DocumentHandle &document) {
    document->reloadTimer.stop();
    document->loadAttempted = true;
    document->preparing = true;
    const auto generation = ++document->generation;
    const auto path = document->path;
    std::weak_ptr<DocumentRecord> weak = document;

    refreshWatches();
    readers_.start([this, weak, generation, path] {
        auto snapshot = readFileSnapshot(path);
        QMetaObject::invokeMethod(
            this,
            [this, weak, generation, path,
             snapshot = std::move(snapshot)]() mutable {
                auto record = weak.lock();
                if (!record || record->generation != generation ||
                    record->path != path)
                    return;

                if (!snapshot.error.isEmpty()) {
                    failed(record, snapshot.error);
                    return;
                }

                FileStamp current;
                if (!inspectFile(path, current) || current != snapshot.stamp) {
                    failed(record,
                           "The PDF changed while preparing its update.");
                    return;
                }

                QString error;
                auto revision = preparePdfDocumentBytes(
                    std::move(snapshot.bytes), generation, error);
                // PDFKit stays on the GUI thread. Check disk again after
                // metadata work.
                if (!revision) {
                    failed(record, error);
                    return;
                }

                if (record->generation != generation) return;

                if (!inspectFile(path, current) || current != snapshot.stamp) {
                    failed(record,
                           "The PDF changed while preparing its update.");
                    return;
                }

                publish(record, std::move(revision), path, snapshot.stamp);
            },
            Qt::QueuedConnection);
    });
}

DocumentHandle DocumentRegistry::resolve(const QString &path) {
    const auto resolved = resolvedPath(path);
    FileStamp stamp;
    const bool exists = inspectFile(resolved, stamp);

    for (const auto &weak : records_) {
        auto record = weak.lock();
        if (!record) continue;

        if (record->path == resolved ||
            (exists && record->inode == stamp.inode &&
             record->device == stamp.device)) {
            if (record->path != resolved) {
                record->path = resolved;
                schedule(record, 0, true);
                refreshWatches();
                emit documentChanged(record.get());
            }

            return record;
        }
    }

    auto record = std::make_shared<DocumentRecord>();
    record->path = resolved;
    record->device = stamp.device;
    record->inode = stamp.inode;
    track(record);
    load(record);

    return record;
}

bool DocumentRegistry::load(const DocumentHandle &document) {
    document->reloadTimer.stop();
    document->loadAttempted = true;
    document->preparing = false;
    document->retries = 0;
    const auto generation = ++document->generation;

    auto snapshot = readFileSnapshot(document->path);
    QString error = snapshot.error;
    auto revision = error.isEmpty()
                        ? preparePdfDocumentBytes(std::move(snapshot.bytes),
                                                  generation, error)
                        : PdfRevision{};

    FileStamp current;
    if (revision &&
        (!inspectFile(document->path, current) || current != snapshot.stamp)) {
        revision.reset();
        error = "The PDF changed while preparing its update.";
    }

    if (!revision) {
        failed(document, error);
        return false;
    }

    return publish(document, std::move(revision), document->path,
                   snapshot.stamp);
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
    track(record);

    return record;
}

bool DocumentRegistry::relocate(const DocumentHandle &document,
                                const QString &path) {
    const auto canonical = resolvedPath(path);
    document->reloadTimer.stop();
    const auto generation = ++document->generation;
    document->preparing = false;
    document->retries = 0;

    auto snapshot = readFileSnapshot(canonical);
    QString error = snapshot.error;
    auto revision = error.isEmpty()
                        ? preparePdfDocumentBytes(std::move(snapshot.bytes),
                                                  generation, error)
                        : PdfRevision{};

    FileStamp current;
    if (revision &&
        (!inspectFile(canonical, current) || current != snapshot.stamp)) {
        revision.reset();
        error = "The PDF changed while preparing its update.";
    }

    if (!revision) {
        failed(document, error);
        return false;
    }

    document->loadAttempted = true;

    return publish(document, std::move(revision), canonical, snapshot.stamp);
}
