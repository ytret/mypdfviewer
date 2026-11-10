#pragma once

#include "documents/document_registry.h"
#include <QWidget>

class PdfView;
class QLabel;
class QStackedLayout;
using TabId = QUuid;

class TabController final : public QWidget {
    Q_OBJECT
  public:
    TabController(DocumentHandle document, DocumentRegistry &registry,
                  TabId id = QUuid::createUuid());
    const TabId &id() const { return id_; }
    DocumentHandle document() const { return document_; }
    PdfView *view() const { return view_; }
    bool isLoaded() const;
    QString title() const;
    QString error() const;
    ViewState captureState() const;
    void restoreState(const ViewState &state);
    void retry();
    void focusDocument();
    quint64 lastActive = 0;

  signals:
    void changed();
    void destinationTabRequested(Destination destination);

  private:
    void bindDocument();
    TabId id_;
    DocumentHandle document_;
    DocumentRegistry &registry_;
    PdfView *view_ = nullptr;
    QStackedLayout *layout_;
    QWidget *failure_;
    QLabel *error_;
    ViewState state_;
    QString attachError_;
};
