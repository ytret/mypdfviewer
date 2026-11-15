#include "test_display.h"

#include "app/window_preparation.h"

#include <QApplication>
#include <QEvent>
#include <QGuiApplication>
#include <QPointer>
#include <QScreen>
#include <QTest>
#include <QTextStream>
#include <QWidget>

#import <AppKit/AppKit.h>

#include <algorithm>
#include <cmath>
#include <cstdio>

namespace adapter_test {
namespace {
constexpr int placementMargin = 32;
constexpr auto placedProperty = "_mypdfviewer_test_window_placed";

struct DisplayInfo {
    NSScreen *native = nil;
    QScreen *qt = nullptr;
    CGDirectDisplayID id = 0;
    bool builtin = false;
    bool primary = false;
    QRect geometry;
    QRect available;
    qreal scaleFactor = 1;
    int maximumRefreshRate = 0;
    QString name;
};

QList<DisplayInfo> displays_;
CGDirectDisplayID selectedId_ = 0;
QPointer<QScreen> selectedQtScreen_;
QString selectedQtScreenName_;
QString selector_ = QStringLiteral("primary");
QString selectedDescription_;
bool initialized_ = false;
bool displayRemoved_ = false;
bool removalReported_ = false;
int placementSuspensions_ = 0;

QRect qtRect(NSRect frame, NSScreen *primary) {
    const QPoint topLeft(qRound(NSMinX(frame)),
                         qRound(NSMaxY(primary.frame) - NSMaxY(frame)));
    const QSize size(qRound(NSWidth(frame)), qRound(NSHeight(frame)));
    return QRect(topLeft, size);
}

QString identifier(CGDirectDisplayID id) {
    return QStringLiteral("id:%1").arg(id);
}

QList<DisplayInfo> currentDisplays() {
    QList<DisplayInfo> result;
    NSArray<NSScreen *> *screens = NSScreen.screens;
    NSScreen *primaryNative = screens.firstObject;
    QScreen *primaryQt = QGuiApplication::primaryScreen();

    for (NSScreen *screen in screens) {
        DisplayInfo info;
        info.native = screen;
        info.id = [[screen.deviceDescription objectForKey:@"NSScreenNumber"]
            unsignedIntValue];
        info.builtin = CGDisplayIsBuiltin(info.id);
        info.geometry = qtRect(screen.frame, primaryNative);
        info.scaleFactor = screen.backingScaleFactor;
        info.maximumRefreshRate = screen.maximumFramesPerSecond;
        info.name = QString::fromNSString(screen.localizedName);

        // Qt exposes AppKit displays in the same point coordinate space, but
        // its primary display is not necessarily the first NSScreen. Match by
        // geometry first, then by name, so an explicit selector never
        // silently resolves to another monitor.
        for (QScreen *candidate : QGuiApplication::screens()) {
            if (candidate->geometry() == info.geometry) {
                info.qt = candidate;
                break;
            }
        }
        if (!info.qt) {
            for (QScreen *candidate : QGuiApplication::screens()) {
                if (candidate->name() == info.name) {
                    info.qt = candidate;
                    break;
                }
            }
        }
        if (!info.qt && screen == primaryNative) info.qt = primaryQt;
        info.primary =
            (primaryQt && info.qt == primaryQt) || screen == primaryNative;
        info.available = info.qt ? info.qt->availableGeometry()
                                 : qtRect(screen.visibleFrame, primaryNative);
        result.append(info);
    }

    return result;
}

QString describe(const DisplayInfo &info) {
    return QStringLiteral("%1 %2%3 available=%4,%5 %6x%7 scale=%8 "
                          "max-refresh=%9Hz name=%10")
        .arg(identifier(info.id),
             info.builtin ? QStringLiteral("builtin")
                          : QStringLiteral("external"),
             info.primary ? QStringLiteral(" primary") : QString(),
             QString::number(info.available.x()),
             QString::number(info.available.y()))
        .arg(info.available.width())
        .arg(info.available.height())
        .arg(info.scaleFactor, 0, 'g', 3)
        .arg(info.maximumRefreshRate)
        .arg(info.name);
}

const DisplayInfo *selectedDisplay() {
    if (!initialized_ || !selectedId_) return nullptr;
    displays_ = currentDisplays();
    for (const auto &info : displays_)
        if (info.id == selectedId_) return &info;
    return nullptr;
}

void noteDisplayRemoval() {
    displayRemoved_ = true;

    if (removalReported_) return;
    removalReported_ = true;
    QTest::qFail("The selected test display was disconnected; refusing to "
                 "continue on another display",
                 __FILE__, __LINE__);
}

// Abandon a test whose fixture cannot fit the selected display. QSKIP alone
// would only return to its caller, so the adapter test target enables
// QTEST_THROW_ON_SKIP and the skip unwinds the whole test function.
void skipUnsuitable(QWidget *window, QSize required, const QRect &available) {
    const QString message =
        QStringLiteral("%1 requires %2x%3 but the selected display %4 only "
                       "has %5x%6 available; use a larger display or "
                       "MYPDFVIEWER_TEST_SCREEN")
            .arg(window->windowTitle().isEmpty()
                     ? QString::fromLatin1(window->metaObject()->className())
                     : window->windowTitle())
            .arg(required.width())
            .arg(required.height())
            .arg(selectedId_)
            .arg(available.width())
            .arg(available.height());

    QSKIP(qPrintable(message));
}

void moveFrameTo(QWidget *window, QPoint frameTopLeft) {
    const QPoint current = window->frameGeometry().topLeft();
    if (current == frameTopLeft) return;
    window->move(window->pos() + frameTopLeft - current);
}

void placeWindow(QWidget *window, bool strict, bool center) {
    if (!initialized_ || placementSuspensions_ || !window ||
        !window->isWindow())
        return;
    const DisplayInfo *display = selectedDisplay();
    if (!display || !display->qt) {
        noteDisplayRemoval();
        return;
    }

    const QRect available = display->qt->availableGeometry();
    if (available.width() <= 0 || available.height() <= 0) return;
    QRect usable = available.adjusted(placementMargin, placementMargin,
                                      -placementMargin, -placementMargin);
    if (usable.width() <= 0 || usable.height() <= 0) usable = available;

    QSize frame = window->frameGeometry().size();
    if (frame.isEmpty()) frame = window->size();
    const bool fitsDisplay = frame.width() <= available.width() &&
                             frame.height() <= available.height();
    if (!fitsDisplay && strict) {
        skipUnsuitable(window, frame, available);
        return;
    }
    const bool fitsMargin =
        frame.width() <= usable.width() && frame.height() <= usable.height();
    const QRect bounds = fitsMargin ? usable : available;

    QPoint topLeft;
    if (center && fitsDisplay) {
        topLeft =
            bounds.center() - QPoint(frame.width() / 2, frame.height() / 2);
    } else if (!fitsDisplay) {
        topLeft = available.topLeft();
    } else {
        const QRect current = window->frameGeometry();
        topLeft = current.topLeft();
        topLeft.setX(std::clamp(
            topLeft.x(), bounds.left(),
            std::max(bounds.left(), bounds.right() - frame.width() + 1)));
        topLeft.setY(std::clamp(
            topLeft.y(), bounds.top(),
            std::max(bounds.top(), bounds.bottom() - frame.height() + 1)));
    }
    moveFrameTo(window, topLeft);
}

class PlacementFilter : public QObject {
    bool eventFilter(QObject *watched, QEvent *event) override {
        auto *window = qobject_cast<QWidget *>(watched);

        if (!window || !window->isWindow()) return false;

        if (placementSuspensions_) return false;

        const bool popup = window->windowType() & (Qt::Popup | Qt::ToolTip);

        if (event->type() == QEvent::Show) {
            if (popup) {
                placeWindow(window, false, false);
            } else if (window->property(placedProperty).toBool()) {
                placeWindow(window, false, false);
            } else {
                prepareTestWindowForShow(window);
            }
        } else if (event->type() == QEvent::Resize && !popup &&
                   window->isVisible()) {
            placeWindow(window, false, false);
        }

        return false;
    }
};

void reportDisplayRemovalIfNeeded(QScreen *removed) {
    if (!removed) return;
    if ((selectedQtScreen_ && removed == selectedQtScreen_) ||
        (!selectedQtScreen_ && removed->name() == selectedQtScreenName_))
        noteDisplayRemoval();
}
} // namespace

bool initializeTestDisplay(QString *error) {
    if (initialized_) return true;
    selector_ = qEnvironmentVariable("MYPDFVIEWER_TEST_SCREEN").trimmed();
    if (selector_.isEmpty()) selector_ = QStringLiteral("primary");

    displays_ = currentDisplays();
    if (displays_.isEmpty()) {
        if (error) *error = QStringLiteral("no displays are connected");
        return false;
    }

    const DisplayInfo *chosen = nullptr;
    if (selector_ == QStringLiteral("primary")) {
        QScreen *primary = QGuiApplication::primaryScreen();
        for (const auto &info : displays_)
            if (primary && info.qt == primary) chosen = &info;
        if (!chosen)
            for (const auto &info : displays_)
                if (info.native == NSScreen.screens.firstObject) chosen = &info;
        if (!chosen && displays_.size() == 1) chosen = &displays_.first();
    } else if (selector_ == QStringLiteral("builtin")) {
        QList<const DisplayInfo *> matches;
        for (const auto &info : displays_)
            if (info.builtin) matches.append(&info);
        if (matches.size() == 1)
            chosen = matches.first();
        else if (matches.isEmpty()) {
            if (error)
                *error = QStringLiteral(
                    "MYPDFVIEWER_TEST_SCREEN=builtin: no built-in display is "
                    "connected");
        } else {
            QString ids;
            for (auto *info : matches)
                ids += (ids.isEmpty() ? QString() : QStringLiteral(", ")) +
                       identifier(info->id);
            if (error)
                *error = QStringLiteral("MYPDFVIEWER_TEST_SCREEN=builtin is "
                                        "ambiguous: %1")
                             .arg(ids);
        }
    } else if (selector_ == QStringLiteral("external")) {
        QList<const DisplayInfo *> matches;
        for (const auto &info : displays_)
            if (!info.builtin) matches.append(&info);
        if (matches.size() == 1)
            chosen = matches.first();
        else if (matches.isEmpty()) {
            if (error)
                *error = QStringLiteral(
                    "MYPDFVIEWER_TEST_SCREEN=external: no external display is "
                    "connected");
        } else {
            QString ids;
            for (auto *info : matches)
                ids += (ids.isEmpty() ? QString() : QStringLiteral(", ")) +
                       identifier(info->id);
            if (error)
                *error = QStringLiteral("MYPDFVIEWER_TEST_SCREEN=external is "
                                        "ambiguous: %1")
                             .arg(ids);
        }
    } else if (selector_.startsWith(QStringLiteral("id:"))) {
        const auto text = selector_.mid(3).trimmed();
        bool ok = false;
        const auto id = text.toUInt(&ok, 0);
        if (!ok) {
            if (error)
                *error = QStringLiteral("MYPDFVIEWER_TEST_SCREEN=%1: invalid "
                                        "display identifier")
                             .arg(selector_);
            return false;
        }
        for (const auto &info : displays_)
            if (info.id == id) chosen = &info;
        if (!chosen && error)
            *error = QStringLiteral("MYPDFVIEWER_TEST_SCREEN=%1: display is "
                                    "not connected")
                         .arg(selector_);
    } else {
        if (error)
            *error = QStringLiteral("MYPDFVIEWER_TEST_SCREEN=%1: expected "
                                    "primary, builtin, external, or id:<id>")
                         .arg(selector_);
        return false;
    }

    if (!chosen) {
        if (error && error->isEmpty())
            *error = QStringLiteral("MYPDFVIEWER_TEST_SCREEN=%1 could not be "
                                    "resolved")
                         .arg(selector_);
        return false;
    }
    if (!chosen->qt) {
        if (error)
            *error = QStringLiteral("MYPDFVIEWER_TEST_SCREEN=%1 selected %2, "
                                    "but Qt did not expose that display")
                         .arg(selector_, identifier(chosen->id));
        return false;
    }

    selectedId_ = chosen->id;
    selectedQtScreen_ = chosen->qt;
    selectedQtScreenName_ = chosen->qt->name();
    selectedDescription_ = describe(*chosen);
    initialized_ = true;
    displayRemoved_ = false;
    removalReported_ = false;

    static PlacementFilter filter;
    qApp->installEventFilter(&filter);
    QObject::connect(qApp, &QGuiApplication::screenRemoved, qApp,
                     &reportDisplayRemovalIfNeeded);
    window_preparation::setHook(&prepareTestWindowForShow);
    return true;
}

bool listTestScreens(QString *error) {
    const auto displays = currentDisplays();

    if (displays.isEmpty()) {
        if (error) *error = QStringLiteral("no displays are connected");
        return false;
    }

    QTextStream out(stdout);

    for (const auto &info : displays)
        out << describe(info) << '\n';

    return true;
}

bool testDisplayIsAvailable() {
    if (!initialized_ || displayRemoved_) return false;

    if (!selectedDisplay()) {
        displayRemoved_ = true;
        return false;
    }

    return !selectedQtScreen_.isNull();
}

QString testDisplayDescription() {
    if (!initialized_) return QStringLiteral("test display not initialized");
    if (const auto *display = selectedDisplay()) return describe(*display);
    return QStringLiteral("%1 (%2, disconnected)")
        .arg(selectedDescription_, selector_);
}

QScreen *selectedTestScreen() {
    if (!initialized_) return nullptr;
    if (const auto *display = selectedDisplay()) return display->qt;
    return nullptr;
}

QRect selectedTestAvailableGeometry() {
    if (const auto *screen = selectedTestScreen())
        return screen->availableGeometry();
    return {};
}

qreal selectedTestScaleFactor() {
    if (const auto *display = selectedDisplay()) return display->scaleFactor;
    return 0;
}

int selectedTestMaximumRefreshRate() {
    if (const auto *display = selectedDisplay())
        return display->maximumRefreshRate;
    return 0;
}

QPoint qtPointFromScreenPoint(double x, double y) {
    NSScreen *primary = NSScreen.screens.firstObject;
    const double top = primary ? NSMaxY(primary.frame) : 0;
    return QPoint(qRound(x), qRound(top - y));
}

void prepareTestWindowForShow(QWidget *window) {
    if (placementSuspensions_ || !window || !window->isWindow()) return;
    placeWindow(window, false, true);
    window->setProperty(placedProperty, true);
}

void placeTestWindow(QWidget *window) {
    if (!window || !window->isWindow()) return;
    placeWindow(window, true, true);
    window->setProperty(placedProperty, true);
}

void showTestWindow(QWidget *window) {
    placeTestWindow(window);
    window->show();
}

void resizeTestWindow(QWidget *window, QSize size) {
    if (!window) return;
    window->resize(size);
    placeTestWindow(window);
}

TestWindowPlacementSuspension::TestWindowPlacementSuspension() {
    ++placementSuspensions_;
}

TestWindowPlacementSuspension::~TestWindowPlacementSuspension() {
    --placementSuspensions_;
}
} // namespace adapter_test
