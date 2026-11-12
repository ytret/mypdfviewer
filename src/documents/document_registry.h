#pragma once

#include "file_snapshot.h"
#include "pdf_document.h"
#include <QFileSystemWatcher>
#include <QObject>
#include <QThreadPool>
#include <QTimer>
#include <QUuid>
#include <memory>

class OutlineModel;
using DocumentId = QUuid;

struct DocumentRecord : QObject {
    DocumentId id = QUuid::createUuid();
    QString path;
    quint64 device = 0;
    quint64 inode = 0;
    PdfRevision revision;
    std::shared_ptr<OutlineModel> outline;
    QString error;
    bool loadAttempted = false;
    RevisionId generation = 0;
    FileStamp stamp;
    QTimer reloadTimer;
    int retries = 0;
    bool preparing = false;
};

using DocumentHandle = std::shared_ptr<DocumentRecord>;

class DocumentRegistry final : public QObject {
    Q_OBJECT
  public:
    explicit DocumentRegistry(QObject *parent = nullptr);
    ~DocumentRegistry() override;
    DocumentHandle resolve(const QString &path);
    DocumentHandle restore(const DocumentId &id, const QString &path,
                           quint64 device, quint64 inode);
    bool relocate(const DocumentHandle &document, const QString &path);
    bool load(const DocumentHandle &document);
    // Immediate asynchronous request. New requests/events supersede older
    // reads.
    void reload(const DocumentHandle &document);

  signals:
    void documentChanged(DocumentRecord *document);
    // Direct GUI-thread transaction: every view stages or vetoes the candidate.
    void revisionStaging(DocumentRecord *document, PdfRevision candidate,
                         bool &accepted);
    void revisionFinished(DocumentRecord *document, bool committed);

  private:
    void track(const DocumentHandle &document);
    void refreshWatches();
    void fileChanged(const QString &path);
    void schedule(const DocumentHandle &document, int delay, bool newEvent);
    void failed(const DocumentHandle &document, const QString &error);
    bool publish(const DocumentHandle &document, PdfRevision revision,
                 const QString &path, const FileStamp &stamp);
    bool findRename(const DocumentHandle &document);
    QList<std::weak_ptr<DocumentRecord>> records_;
    QFileSystemWatcher watcher_;
    QThreadPool readers_;
};
