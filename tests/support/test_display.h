#pragma once

#include <QPoint>
#include <QRect>
#include <QSize>
#include <QString>
#include <QtGlobal>

class QScreen;
class QWidget;

namespace adapter_test {
// Resolve MYPDFVIEWER_TEST_SCREEN and prepare the selected native display for
// the suite. Must run after QApplication exists and before test windows open.
bool initializeTestDisplay(QString *error);

// Print every connected display with the identifier accepted by
// MYPDFVIEWER_TEST_SCREEN=id:<display-id>.
bool listTestScreens(QString *error);

bool testDisplayIsAvailable();
QString testDisplayDescription();

QScreen *selectedTestScreen();
QRect selectedTestAvailableGeometry();
qreal selectedTestScaleFactor();
int selectedTestMaximumRefreshRate();

// AppKit global points have a bottom-left origin. Qt and QCursor use the
// primary display's top-left origin.
QPoint qtPointFromScreenPoint(double x, double y);

// Presentation hook installed through window_preparation. It is deliberately
// lenient about a window's initial production size; the test-specific helpers
// below report an unsuitable display for required fixture geometry.
void prepareTestWindowForShow(QWidget *window);

// Place a required fixture before its first presentation or after a move back
// from production geometry recovery.
void placeTestWindow(QWidget *window);
void showTestWindow(QWidget *window);
void resizeTestWindow(QWidget *window, QSize size);
inline void resizeTestWindow(QWidget *window, int width, int height) {
    resizeTestWindow(window, QSize(width, height));
}

// Keep production geometry assertions independent from fixture relocation.
class TestWindowPlacementSuspension {
  public:
    TestWindowPlacementSuspension();
    ~TestWindowPlacementSuspension();
    TestWindowPlacementSuspension(const TestWindowPlacementSuspension &) =
        delete;
    TestWindowPlacementSuspension &
    operator=(const TestWindowPlacementSuspension &) = delete;
};
} // namespace adapter_test
