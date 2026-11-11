#pragma once

#include "documents/document_registry.h"
#include "state/state_store.h"
#include <QHash>
#include <QObject>
#include <QTimer>
#include <memory>

class MainWindow;
class TabController;
class QMenu;
class QMenuBar;
class ApplicationEvents;

class ApplicationController final : public QObject {
    Q_OBJECT
  public:
    explicit ApplicationController(QObject *parent = nullptr);
    ~ApplicationController() override;
    MainWindow *createWindow();
    QList<MainWindow *> windows() const;
    TabController *openFile(const QString &path,
                            MainWindow *preferred = nullptr);
    TabController *duplicateTab(TabController *source,
                                std::optional<Destination> destination = {});
    bool transferTab(TabController *source, MainWindow *target);
    bool moveTabToNewWindow(TabController *source);
    MainWindow *windowFor(TabController *tab) const;
    void markActive(TabController *tab);
    void reopen();
    void startPersistence(const QString &directory = {});
    bool checkpoint();
    void stateChanged();
    void remember(TabController *tab);
    void prepareQuit();
    void addAboutAction(QMenuBar *menuBar);
    QString persistenceWarning() const { return persistenceWarning_; }
    DocumentRegistry &registry() { return registry_; }

  protected:
    bool eventFilter(QObject *watched, QEvent *event) override;

  private:
    MainWindow *preferredWindow() const;
    SessionState snapshot();
    std::unique_ptr<StateStore> store_;
    QHash<QUuid, SavedDocument> resumes_;
    QHash<QUuid, quint64> resumeActivity_;
    QTimer saveTimer_;
    bool restoring_ = false;
    bool quitting_ = false;
    QString persistenceWarning_;
    void openDialog();
    DocumentRegistry registry_;
    QList<MainWindow *> windows_;
    quint64 activity_ = 0;
    bool shuttingDown_ = false;
    QMenuBar *defaultMenu_;
#ifdef Q_OS_MACOS
    QMenu *defaultWindowMenu_;
#endif
    std::unique_ptr<ApplicationEvents> events_;
};
