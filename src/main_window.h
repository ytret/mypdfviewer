#pragma once

#include <QMainWindow>
#include <QMetaObject>
#include <QUuid>

class ApplicationController;
class TabController;
class QLineEdit;
class QDoubleSpinBox;
class QLabel;
class QAction;
class QMenu;
class QTabWidget;
class QStackedWidget;
using WindowId = QUuid;

class MainWindow final : public QMainWindow {
    Q_OBJECT
  public:
    explicit MainWindow(ApplicationController &application);
    void setPersistentId(WindowId id) { id_ = id; }
    void showPersistenceWarning(const QString &text);
    bool openFile(const QString &path);
    const WindowId &id() const { return id_; }
    QList<TabController *> tabs() const;
    TabController *activeTab() const;
    void insertTab(TabController *tab, int index = -1);
    void selectTab(TabController *tab);
    void removeTab(TabController *tab);
    void closeTab(TabController *tab);
    bool isClosing() const { return closing_; }

  protected:
    void closeEvent(QCloseEvent *event) override;
    void dragEnterEvent(QDragEnterEvent *event) override;
    void dropEvent(QDropEvent *event) override;
    bool event(QEvent *event) override;

  private:
    void bindActiveTab();
    void refreshControls();
    void rebuildWindowMenu();
    void openDialog();
    void openDroppedFiles(const QStringList &paths);
    void cycleTab(int direction);
    ApplicationController &application_;
    WindowId id_ = QUuid::createUuid();
    bool closing_ = false;
    QStackedWidget *pages_;
    QTabWidget *tabs_;
    QWidget *empty_;
    QMetaObject::Connection activeConnection_;
    QLineEdit *page_;
    QString pageError_;
    QDoubleSpinBox *zoom_;
    QLabel *pageCount_;
    QAction *previous_;
    QAction *next_;
    QAction *fitWidth_;
    QAction *fitPage_;
    QAction *back_;
    QAction *forward_;
    QAction *filterContents_ = nullptr;
    QAction *find_ = nullptr;
    QAction *findNext_ = nullptr;
    QAction *findPrevious_ = nullptr;
    QAction *sidebar_;
    QAction *followReading_;
    QAction *goToPage_;
    QAction *actualSize_;
    QAction *invert_;
    QAction *browse_;
    QAction *selectText_;
    QList<QAction *> appearance_;
    QLabel *persistenceWarning_;
    QAction *copy_;
    QAction *zoomIn_;
    QAction *zoomOut_;
    QAction *duplicate_;
    QAction *closeTab_;
    QAction *retry_;
    QAction *nextTab_;
    QAction *previousTab_;
    QMenu *windowMenu_;
    QList<QAction *> tabSelection_;
};
