#pragma once

#include "documents/document_registry.h"
#include <QObject>
#include <memory>

class MainWindow;
class TabController;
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
    DocumentRegistry &registry() { return registry_; }

  protected:
    bool eventFilter(QObject *watched, QEvent *event) override;

  private:
    MainWindow *preferredWindow() const;
    void openDialog();
    DocumentRegistry registry_;
    QList<MainWindow *> windows_;
    quint64 activity_ = 0;
    bool shuttingDown_ = false;
    QMenuBar *defaultMenu_;
    std::unique_ptr<ApplicationEvents> events_;
};
