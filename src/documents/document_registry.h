#pragma once

#include "pdf_document.h"
#include <QObject>
#include <QUuid>
#include <memory>

class OutlineModel;
using DocumentId = QUuid;

struct DocumentRecord {
    DocumentId id = QUuid::createUuid();
    QString path;
    quint64 device = 0;
    quint64 inode = 0;
    PdfRevision revision;
    std::shared_ptr<OutlineModel> outline;
    QString error;
    bool loadAttempted = false;
    RevisionId generation = 0;
};
using DocumentHandle = std::shared_ptr<DocumentRecord>;

// GUI-thread ownership and identity only. Watching/reload scheduling is step 5.
class DocumentRegistry final : public QObject {
    Q_OBJECT
  public:
    using QObject::QObject;
    DocumentHandle resolve(const QString &path);
    DocumentHandle restore(const DocumentId &id, const QString &path,
                           quint64 device, quint64 inode);
    bool relocate(const DocumentHandle &document, const QString &path);
    bool load(const DocumentHandle &document);

  signals:
    void documentChanged(DocumentRecord *document);

  private:
    QList<std::weak_ptr<DocumentRecord>> records_;
};
