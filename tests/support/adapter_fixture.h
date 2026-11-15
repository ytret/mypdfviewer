#pragma once

#include "app/application_controller.h"
#include "main_window.h"
#include "pdf_view.h"
#include "test_display.h"
#include "ui/tab_controller.h"

#include "navigation/outline_model.h"
#include "platform/macos/rendering/preview_host.h"
#include "platform/macos/view/pdf_readiness.h"
#include "platform/macos/view/read_only_pdf_view.h"
#include <QAction>
#include <QContextMenuEvent>
#include <QCryptographicHash>
#include <QCursor>
#include <QDoubleSpinBox>
#include <QElapsedTimer>
#include <QEventLoop>
#include <QFile>
#include <QFileInfo>
#include <QFileOpenEvent>
#include <QHeaderView>
#include <QImage>
#include <QJsonArray>
#include <QLabel>
#include <QLineEdit>
#include <QMenu>
#include <QMessageBox>
#include <QMouseEvent>
#include <QPointer>
#include <QPushButton>
#include <QSaveFile>
#include <QScopeGuard>
#include <QScreen>
#include <QScrollBar>
#include <QSignalSpy>
#include <QSplitter>
#include <QStyleHints>
#include <QTabBar>
#include <QTabWidget>
#include <QTemporaryDir>
#include <QTest>
#include <QToolButton>
#include <QTreeView>
#include <QVBoxLayout>
#include <QtMath>
#include <algorithm>
#include <array>
#include <atomic>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <numeric>
#include <utility>
#include <vector>

#import <AppKit/AppKit.h>
#import <IOSurface/IOSurface.h>
#import <PDFKit/PDFKit.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

@interface FileDropPayload : NSObject
@property(nonatomic, strong) NSPasteboard *draggingPasteboard;
- (NSDragOperation)draggingSourceOperationMask;
@end

struct CapturedFrames {
    std::mutex mutex;
    std::vector<QImage> frames;
    std::vector<double> times;
    // ScreenCaptureKit reports each sample's status (SCFrameStatus). Idle and
    // blank samples repeat an older surface; only Complete carries a new one.
    std::vector<long long> statuses;
};

@interface FrameCollector : NSObject <SCStreamOutput> {
  @public
    std::shared_ptr<CapturedFrames> captured;
}
@end

// Browse pointer state lives on the AppKit view; the tests read which hand it
// would show without waiting for AppKit to repaint the cursor.
@interface PDFView (BrowsePointer)
- (NSCursor *)browseCursor;
- (void)refreshHoverArea;
@end

// Fixtures and probes shared by the adapter test groups.
namespace adapter_test {
// A connection that is dropped when the guard leaves scope. Test-local
// observers on the shared registry must be owned this way: a slot that
// abandons itself, through QSKIP under QTEST_THROW_ON_SKIP or a failed
// comparison, returns without reaching a trailing disconnect(). Whatever it
// armed would then apply to every later slot in the process.
class ScopedConnection {
  public:
    ScopedConnection() = default;
    explicit ScopedConnection(QMetaObject::Connection connection)
        : connection_(std::move(connection)) {}
    ~ScopedConnection() { QObject::disconnect(connection_); }
    // Release the connection before the scope ends.
    void reset() { QObject::disconnect(std::exchange(connection_, {})); }
    ScopedConnection(const ScopedConnection &) = delete;
    ScopedConnection &operator=(const ScopedConnection &) = delete;
    ScopedConnection(ScopedConnection &&other) noexcept
        : connection_(std::exchange(other.connection_, {})) {}
    ScopedConnection &operator=(ScopedConnection &&other) noexcept {
        if (this != &other) {
            QObject::disconnect(connection_);
            connection_ = std::exchange(other.connection_, {});
        }
        return *this;
    }

  private:
    QMetaObject::Connection connection_;
};

// Reject every revision staged through the shared registry until the return
// value dies. This vetoes document loads process-wide, so it must stay owned
// by the slot that is testing the rejection path.
ScopedConnection vetoRevisionStaging(ApplicationController &application,
                                     QObject *context);

QByteArray
fixture(bool withOutline = true, int pages = 4, const QByteArray &extra = {},
        const QByteArray &font = "Helvetica", const QList<int> &rotations = {},
        QSizeF pageSize = QSizeF(600, 800), const QByteArray &pageLabels = {});

PDFView *findPdf(NSView *root);

PDFView *native(PdfView *view);

// Compare the prepared metadata with PDFKit's original, lazy lookup path.
void compareRevisionMetadata(PdfRevision revision, PDFDocument *document);

constexpr int visibleWhitePaper = 24;

int whitePaperBand(const QImage &frame, double left = .25, double right = .75);

// --- PDFKit handoff readiness experiment --------------------------------
//
// A handoff writes PDFView's clip origin and then waits for PDFKit to become
// drawable before revealing it. These helpers capture the frames the window
// server presents after such a move and check which candidate readiness
// signal was already true once the frames stopped changing. See
// docs/architecture/macos/scrolling.md for the measurements and the resolved
// signal.

// One distinct background color per page, so a captured frame shows which
// page PDFKit actually drew, and whether it drew a page at all. Pages stay
// below the production large-document threshold and avoid crop boxes and
// rotation, so page space, document space, and the reference bitmap agree.
QByteArray readinessFixture(int pages);

// Most frequent color in an area, quantized so antialiasing and color
// management cannot split one page background into many buckets.
QRgb dominantColor(const QImage &image, const QRect &region);

// Fraction of an area painted near `target`. A blank page is white, a stale
// frame shows the previous page, and a page PDFKit drew matches its own
// background, so this separates those three cases without depending on where
// fine content falls inside the area.
double colorShare(const QImage &image, const QRect &region, QRgb target,
                  int tolerance = 24);

// The page as PDFKit draws it outside its tile pipeline, which is also what
// the preview raster pipeline shows. Used as the reference for a handoff.
QImage referencePage(PDFPage *page);

// Page geometry in document coordinates, independent of the clip origin.
NSRect pageDocumentRect(PDFView *pdf, PDFPage *page);

// Pages intersecting a document-space rect. Unlike a viewport query this
// does not depend on where the clip currently is.
QList<NSUInteger> pagesInDocumentRect(PDFView *pdf, NSRect target);

struct HandoffPage {
    NSUInteger index = 0;
    NSRect viewRect = NSZeroRect; // PDFView coordinates, unflipped
    QImage reference;
    QRgb background = 0; // dominant color of the visible portion
};

struct HandoffRun {
    QString name;
    QList<NSUInteger> pages;
    int framesCaptured = 0;
    int framesAfterAction = 0;
    double convergence =
        -1; // seconds from the clip move to the first drawn frame
    double worstShare = 1;       // lowest page-color share once drawn
    QMap<QString, double> fires; // signal -> seconds after the move
    QMap<QString, int>
        falsePositives; // signal -> undrawn frames after the fire settled
    QString details;    // last frame, per page
    QString frames;     // one entry per captured frame after the move
};

// Visible portion of a page as a fraction of its crop box, measured from the
// page's top edge.
void visibleFractions(NSRect pageRect, NSRect viewport, double &top,
                      double &bottom);

QRect referenceArea(const QImage &reference, double top, double bottom);

// Maps a page rect in PDFView coordinates onto captured frame pixels.
QRect frameRegion(PDFView *pdf, NSRect viewRect, NSRect sourceRect,
                  double density, QSize frameSize);

// ScreenCaptureKit only delivers a frame when the window changes, so a
// static handoff would produce a single frame. Keep a tiny off-page square
// alternating to force recomposition during the capture.
struct FrameFlicker {
    NSView *__strong view = nil;
    NSTimer *__strong timer = nil;
    ~FrameFlicker() {
        [timer invalidate];
        [view removeFromSuperview];
    }
};

std::unique_ptr<FrameFlicker> startFlicker(NSView *host, NSView *pdf);

// Captures the window for `duration` seconds after running `action`.
std::shared_ptr<CapturedFrames>
captureHandoff(PDFView *pdf, double density, double duration,
               void (^action)(void), NSRect &sourceRect, QString &error,
               int captureRate = 60);

// Writes a new clip origin for `page` the way a demand sync will, then
// measures which readiness signals fire and which presented frames are
// incomplete. `pageFraction` places that fraction of the page above the
// viewport's top edge.
HandoffRun runHandoff(PDFView *pdf, PdfReadinessProbe *probe, NSUInteger page,
                      double pageFraction, const QString &name, QString &error);

QString describeHandoff(const HandoffRun &run);

// Keep AppKit running continuously through warmup, capture, and scrolling.
// ScreenCaptureKit only records the test process's window.
std::shared_ptr<CapturedFrames>
captureScroll(PDFView *pdf, int steps, double density, void (^scroll)(int),
              QString &error, double interval = .032, int captureRate = 60);

QImage snapshot(NSView *view);

double byRound(double value);

// Device-resolution tiles drawn above the bounded page rasters.
NSArray<CALayer *> *sliceLayers(PreviewHost *host);

size_t bitmapExtent(id pixels, bool width);

NSScrollView *scrollSurface(PDFView *pdf);

PreviewHost *previewSurface(PDFView *pdf);

// QTRY_* polls in 50 ms steps, so every wait pays a full step even when the
// condition became true after one frame. These helpers process events and poll
// through QtTest's 10 ms qWaitFor() instead.
template <typename Predicate>
bool waitFor(Predicate &&predicate, int timeout = 2000) {
    return QTest::qWaitFor(std::forward<Predicate>(predicate), timeout);
}

// True once the overlay has revealed native PDFKit again.
bool previewHidden(PDFView *pdf);

bool waitForPreviewHidden(PDFView *pdf, int timeout = 2000);

// True once no queued navigation, sync, or handoff still owns the native
// surface. A probe that writes the clip origin itself must not race their
// deferred layout: it would measure the target page at the new origin and
// stall PDFKit while it corrects the native surface.
bool nativeSettled(PDFView *pdf);

bool waitForNativeSettled(PDFView *pdf, int timeout = 2000);

// True while the preview holds a settled offset without a handoff in flight.
bool previewIdle(PDFView *pdf);

bool waitForPreviewIdle(PDFView *pdf, int timeout = 2000);

// True once the overlay draws page rasters, not just the sharp crops above
// them.
bool previewRasterReady(PDFView *pdf);

NSRect logicalPageRect(PDFView *pdf, NSUInteger index);

bool pageIsInverted(PDFView *view);

void activateNativeWindow(QWidget *window);

void sendKey(PDFView *view, NSString *characters, NSString *unmodified,
             unsigned short code, NSEventModifierFlags flags);

void clickLink(PDFView *view, NSEventModifierFlags modifiers,
               NSPoint pagePoint = NSMakePoint(100, 625));
} // namespace adapter_test
