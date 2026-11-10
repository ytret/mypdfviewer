#pragma once

#include <QMainWindow>

class PdfView;
class QSpinBox;
class QDoubleSpinBox;
class QLabel;
class QAction;

class MainWindow : public QMainWindow {
  public:
    MainWindow();
    bool openFile(const QString &path);

  private:
    void refreshControls();
    PdfView *pdf_;
    QSpinBox *page_;
    QDoubleSpinBox *zoom_;
    QLabel *pageCount_;
    QAction *previous_;
    QAction *next_;
    QAction *fitWidth_;
    QAction *actualSize_;
    QAction *invert_;
};
