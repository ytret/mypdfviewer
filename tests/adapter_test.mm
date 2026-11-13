#include "app/application_controller.h"
#include "main_window.h"
#include "pdf_view.h"
#include "ui/tab_controller.h"

#include "navigation/outline_model.h"
#include "platform/macos/pdf_readiness.h"
#include "platform/macos/preview_host.h"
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

@implementation FileDropPayload
- (NSDragOperation)draggingSourceOperationMask {
    return NSDragOperationCopy | NSDragOperationMove;
}
@end

struct CapturedFrames {
    std::mutex mutex;
    std::vector<QImage> frames;
    std::vector<double> times;
};
@interface FrameCollector : NSObject <SCStreamOutput> {
  @public
    std::shared_ptr<CapturedFrames> captured;
}
@end
@implementation FrameCollector
- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)buffer
                   ofType:(SCStreamOutputType)type {
    (void)stream;
    if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(buffer))
        return;
    CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(buffer);
    if (!pixels) return;
    CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
    QImage image((uchar *)CVPixelBufferGetBaseAddress(pixels),
                 CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels),
                 CVPixelBufferGetBytesPerRow(pixels), QImage::Format_ARGB32);
    {
        std::lock_guard lock(captured->mutex);
        if (captured->frames.size() < 1024) {
            captured->frames.push_back(image.copy());
            // PTS describes the delivered sample. DisplayTime records when
            // WindowServer actually displayed the frame (mach host units).
            NSArray *attachments =
                (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(
                    buffer, false);
            NSNumber *displayTime = [attachments.firstObject
                objectForKey:SCStreamFrameInfoDisplayTime];
            captured->times.push_back(CMTimeGetSeconds(
                displayTime.unsignedLongLongValue
                    ? CMClockMakeHostTimeFromSystemUnits(
                          displayTime.unsignedLongLongValue)
                    : CMSampleBufferGetPresentationTimeStamp(buffer)));
        }
    }
    CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
}
@end

// Browse pointer state lives on the AppKit view; the tests read which hand it
// would show without waiting for AppKit to repaint the cursor.
@interface PDFView (BrowsePointer)
- (NSCursor *)browseCursor;
- (void)refreshHoverArea;
@end

namespace {
QByteArray fixture(bool withOutline = true, int pages = 4,
                   const QByteArray &extra = {},
                   const QByteArray &font = "Helvetica",
                   const QList<int> &rotations = {},
                   QSizeF pageSize = QSizeF(600, 800)) {
    QList<QByteArray> objects{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 12 0 R /PageLabels << /Nums "
        "[0 << /S /r >> 2 << /S /D /St 20 >>] >> >>",
        "<< /Type /Pages /Count 4 /Kids [3 0 R 4 0 R 5 0 R 6 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Resources << "
        "/Font << /F1 7 0 R >> >> /Contents 8 0 R /Annots [9 0 R 11 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Resources << "
        "/Font << /F1 7 0 R >> >> /Contents 8 0 R >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /CropBox [20 30 "
        "520 730] /Rotate 90 /Resources << /Font << /F1 7 0 R >> >> /Contents "
        "8 0 R >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Resources << "
        "/Font << /F1 7 0 R >> >> /Contents 8 0 R >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        "", // Contents filled below.
        "<< /Type /Annot /Subtype /Link /Rect [50 600 300 650] /Dest [6 0 R "
        "/XYZ 70 650 1.5] >>",
        "<< /Type /Annot /Subtype /Link /Rect [350 600 550 650] /A << /S "
        "/GoToR /F (other.pdf) /D [0 /Fit] >> >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (field) /Rect [50 500 200 "
        "550] /V (readonly) >>",
        "<< /Type /Outlines /First 13 0 R /Last 13 0 R /Count 1 >>",
        "<< /Title (Last section) /Parent 12 0 R /Dest [6 0 R /XYZ 70 650 1.5] "
        "/First 14 0 R /Last 14 0 R /Count 1 >>",
        "<< /Title (Second section) /Parent 13 0 R /Dest [4 0 R /XYZ 0 800 0] "
        ">>"};
    if (pageSize != QSizeF(600, 800))
        for (auto &object : objects)
            object.replace(
                "/MediaBox [0 0 600 800]",
                "/MediaBox [0 0 " +
                    QByteArray::number(pageSize.width(), 'f', 4) + " " +
                    QByteArray::number(pageSize.height(), 'f', 4) + "]");
    objects[6].replace("Helvetica", font);
    for (int index = 0; index < std::min(4, int(rotations.size())); ++index) {
        objects[2 + index].replace(" /Rotate 90", "");
        objects[2 + index].replace(
            " /Resources",
            " /Rotate " + QByteArray::number(rotations[index]) + " /Resources");
    }
    if (pages == 2) {
        objects[1] = "<< /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] >>";
        objects[12].replace("6 0 R", "4 0 R");
    } else if (pages > 4) {
        QByteArray kids = "3 0 R 4 0 R 5 0 R 6 0 R";
        for (int i = 4; i < pages; ++i) {
            kids += ' ' + QByteArray::number(objects.size() + 1) + " 0 R";
            objects.append(objects[5]);
        }
        objects[1] = "<< /Type /Pages /Count " + QByteArray::number(pages) +
                     " /Kids [" + kids + "] >>";
    }
    if (!withOutline) objects[0].replace(" /Outlines 12 0 R", "");
    objects[3].replace("/Contents 8 0 R", "/Contents 8 0 R /Annots [11 0 R]");
    objects[2].replace("9 0 R 11", "9 0 R 10 0 R 11");
    QByteArray content =
        "BT /F1 24 Tf 50 700 Td (Adapter fixture text) Tj ET\n" + extra;
    objects[7] = "<< /Length " + QByteArray::number(content.size()) +
                 " >>\nstream\n" + content + "endstream";
    QByteArray pdf = "%PDF-1.7\n";
    QList<int> offsets{0};
    for (int i = 0; i < objects.size(); ++i) {
        offsets.append(pdf.size());
        pdf +=
            QByteArray::number(i + 1) + " 0 obj\n" + objects[i] + "\nendobj\n";
    }
    int xref = pdf.size();
    pdf += "xref\n0 " + QByteArray::number(objects.size() + 1) +
           "\n0000000000 65535 f \n";
    for (int i = 1; i < offsets.size(); ++i)
        pdf += QByteArray::number(offsets[i]).rightJustified(10, '0') +
               " 00000 n \n";
    pdf += "trailer\n<< /Size " + QByteArray::number(objects.size() + 1) +
           " /Root 1 0 R >>\nstartxref\n" + QByteArray::number(xref) +
           "\n%%EOF\n";
    return pdf;
}
PDFView *findPdf(NSView *root) {
    if (root.isHiddenOrHasHiddenAncestor) return nil;
    if ([root isKindOfClass:[PDFView class]]) return (PDFView *)root;
    for (NSView *child in root.subviews)
        if (auto *found = findPdf(child)) return found;
    return nil;
}
PDFView *native(PdfView *view) {
    auto *host =
        (__bridge NSView *)(reinterpret_cast<void *>(view->window()->winId()));
    return findPdf(host);
}
constexpr int visibleWhitePaper = 24;
int whitePaperBand(const QImage &frame, double left = .25, double right = .75) {
    // Paper flashes occupy a wide, continuous band across the viewport.
    int band = 0;
    int longest = 0;
    for (int y = 0; y < frame.height(); y += 2) {
        int white = 0, samples = 0;
        for (int x = frame.width() * left; x < frame.width() * right; x += 4) {
            const auto pixel = frame.pixel(x, y);
            white += qRed(pixel) >= 249 && qGreen(pixel) >= 249 &&
                     qBlue(pixel) >= 249;
            ++samples;
        }
        band = white * 100 >= samples * 97 ? band + 2 : 0;
        longest = std::max(longest, band);
    }
    return longest;
}

// --- PDFKit handoff readiness experiment (SPEC-v2 section 15.1) ------------
//
// A handoff writes PDFView's clip origin and then waits for PDFKit to become
// drawable before revealing it. These helpers capture the frames the window
// server presents after such a move and check which candidate readiness
// signal was already true once the frames stopped changing. See
// docs/v2/readiness.md for the measurements and the resolved signal.

// One distinct background color per page, so a captured frame shows which
// page PDFKit actually drew, and whether it drew a page at all. Pages stay
// below the production large-document threshold and avoid crop boxes and
// rotation, so page space, document space, and the reference bitmap agree.
QByteArray readinessFixture(int pages) {
    static const double palette[][3] = {{0.85, 0.25, 0.25}, {0.20, 0.65, 0.30},
                                        {0.25, 0.35, 0.80}, {0.85, 0.70, 0.15},
                                        {0.60, 0.25, 0.70}, {0.20, 0.70, 0.70},
                                        {0.80, 0.45, 0.20}, {0.45, 0.45, 0.45}};
    QList<QByteArray> objects;
    QByteArray kids;
    for (int index = 0; index < pages; ++index)
        kids += QByteArray::number(3 + index) + " 0 R ";
    objects.append("<< /Type /Catalog /Pages 2 0 R >>");
    objects.append("<< /Type /Pages /Count " + QByteArray::number(pages) +
                   " /Kids [" + kids + "] >>");
    const QByteArray font = QByteArray::number(3 + 2 * pages) + " 0 R";
    for (int index = 0; index < pages; ++index) {
        objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] "
                       "/Resources << /Font << /F1 " +
                       font + " >> >> /Contents " +
                       QByteArray::number(3 + pages + index) + " 0 R >>");
    }
    for (int index = 0; index < pages; ++index) {
        const auto &color = palette[index % 8];
        const QByteArray content = QByteArray::number(color[0]) + ' ' +
                                   QByteArray::number(color[1]) + ' ' +
                                   QByteArray::number(color[2]) +
                                   " rg 0 0 600 800 re f\n"
                                   "1 1 1 rg 24 372 552 56 re f\n"
                                   "0 0 0 rg BT /F1 96 Tf 40 600 Td (p" +
                                   QByteArray::number(index) +
                                   ") Tj ET\n"
                                   "0 0 0 rg 0 96 600 4 re f\n";
        objects.append("<< /Length " + QByteArray::number(content.size()) +
                       " >>\nstream\n" + content + "endstream");
    }
    objects.append("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>");
    QByteArray pdf = "%PDF-1.7\n";
    QList<int> offsets{0};
    for (int index = 0; index < objects.size(); ++index) {
        offsets.append(pdf.size());
        pdf += QByteArray::number(index + 1) + " 0 obj\n" + objects[index] +
               "\nendobj\n";
    }
    const int xref = pdf.size();
    pdf += "xref\n0 " + QByteArray::number(objects.size() + 1) +
           "\n0000000000 65535 f \n";
    for (int index = 1; index < offsets.size(); ++index)
        pdf += QByteArray::number(offsets[index]).rightJustified(10, '0') +
               " 00000 n \n";
    pdf += "trailer\n<< /Size " + QByteArray::number(objects.size() + 1) +
           " /Root 1 0 R >>\nstartxref\n" + QByteArray::number(xref) +
           "\n%%EOF\n";
    return pdf;
}

// Most frequent color in an area, quantized so antialiasing and color
// management cannot split one page background into many buckets.
QRgb dominantColor(const QImage &image, const QRect &region) {
    if (region.isEmpty()) return qRgb(255, 255, 255);
    QHash<QRgb, int> counts;
    QRgb best = qRgb(255, 255, 255);
    int bestCount = 0;
    for (int y = region.top(); y < region.bottom(); y += 2) {
        for (int x = region.left(); x < region.right(); x += 2) {
            const QRgb pixel = image.pixel(x, y);
            const QRgb bucket = qRgb(qRed(pixel) & 0xf0, qGreen(pixel) & 0xf0,
                                     qBlue(pixel) & 0xf0);
            const int count = ++counts[bucket];
            if (count > bestCount) {
                bestCount = count;
                best = bucket;
            }
        }
    }
    return qRgb(qRed(best) + 8, qGreen(best) + 8, qBlue(best) + 8);
}

// Fraction of an area painted near `target`. A blank page is white, a stale
// frame shows the previous page, and a page PDFKit drew matches its own
// background, so this separates those three cases without depending on where
// fine content falls inside the area.
double colorShare(const QImage &image, const QRect &region, QRgb target,
                  int tolerance = 24) {
    if (region.isEmpty()) return 0;
    int matching = 0, samples = 0;
    for (int y = region.top(); y < region.bottom(); y += 2) {
        for (int x = region.left(); x < region.right(); x += 2) {
            const QRgb pixel = image.pixel(x, y);
            ++samples;
            if (std::abs(qRed(pixel) - qRed(target)) <= tolerance &&
                std::abs(qGreen(pixel) - qGreen(target)) <= tolerance &&
                std::abs(qBlue(pixel) - qBlue(target)) <= tolerance)
                ++matching;
        }
    }
    return samples ? double(matching) / samples : 0;
}

// The page as PDFKit draws it outside its tile pipeline, which is also what
// the preview raster pipeline shows. Used as the reference for a handoff.
QImage referencePage(PDFPage *page) {
    const NSRect box = [page boundsForBox:kPDFDisplayBoxCropBox];
    const int width = std::max(1, int(std::lround(box.size.width)));
    const int height = std::max(1, int(std::lround(box.size.height)));
    QImage image(width, height, QImage::Format_ARGB32);
    image.fill(Qt::white);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(
        image.bits(), width, height, 8, image.bytesPerLine(), space,
        static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst) |
            kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    if (!context) return {};
    CGContextSetRGBFillColor(context, 1, 1, 1, 1);
    CGContextFillRect(context, CGRectMake(0, 0, width, height));
    [page drawWithBox:kPDFDisplayBoxCropBox toContext:context];
    CGContextRelease(context);
    return image;
}

// Page geometry in document coordinates, independent of the clip origin.
NSRect pageDocumentRect(PDFView *pdf, PDFPage *page) {
    const NSRect rect =
        [pdf convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                fromPage:page];
    return [pdf.documentView convertRect:rect fromView:pdf];
}

// Pages intersecting a document-space rect. Unlike a viewport query this
// does not depend on where the clip currently is.
QList<NSUInteger> pagesInDocumentRect(PDFView *pdf, NSRect target) {
    QList<NSUInteger> pages;
    PDFDocument *document = pdf.document;
    NSView *documentView = pdf.documentView;
    if (!document || !documentView || NSIsEmptyRect(target)) return pages;
    const bool flipped = documentView.isFlipped;
    const double top = flipped ? NSMinY(target) : NSMaxY(target);
    NSUInteger lower = 0, upper = document.pageCount;
    while (lower < upper) {
        const auto middle = lower + (upper - lower) / 2;
        const NSRect rect =
            pageDocumentRect(pdf, [document pageAtIndex:middle]);
        if (NSIsEmptyRect(rect)) return pages;
        const bool before = flipped ? NSMaxY(rect) <= top : NSMinY(rect) >= top;
        if (before)
            lower = middle + 1;
        else
            upper = middle;
    }
    for (auto index = lower; index < document.pageCount; ++index) {
        const NSRect rect = pageDocumentRect(pdf, [document pageAtIndex:index]);
        if (NSIsEmptyRect(rect)) break;
        if (flipped ? NSMinY(rect) >= NSMaxY(target)
                    : NSMaxY(rect) <= NSMinY(target))
            break;
        if (NSIntersectsRect(rect, target)) pages.append(index);
    }
    return pages;
}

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
        falsePositives; // signal -> undrawn frames after it fired
    QString details;    // last frame, per page
};

// Visible portion of a page as a fraction of its crop box, measured from the
// page's top edge.
void visibleFractions(NSRect pageRect, NSRect viewport, double &top,
                      double &bottom) {
    const NSRect visible = NSIntersectionRect(pageRect, viewport);
    if (NSIsEmptyRect(visible) || pageRect.size.height <= 0) {
        top = 0;
        bottom = 1;
        return;
    }
    top = (NSMaxY(pageRect) - NSMaxY(visible)) / pageRect.size.height;
    bottom = (NSMaxY(pageRect) - NSMinY(visible)) / pageRect.size.height;
}

QRect referenceArea(const QImage &reference, double top, double bottom) {
    if (reference.isNull()) return {};
    const double height = reference.height();
    const QRect area(0, qRound(top * height), reference.width(),
                     qRound((bottom - top) * height));
    return area.intersected(reference.rect());
}

// Maps a page rect in PDFView coordinates onto captured frame pixels.
QRect frameRegion(PDFView *pdf, NSRect viewRect, NSRect sourceRect,
                  double density, QSize frameSize) {
    const NSRect visible = NSIntersectionRect(viewRect, pdf.bounds);
    if (NSIsEmptyRect(visible)) return {};
    const NSRect inWindow = [pdf convertRect:visible toView:nil];
    const double windowHeight = pdf.window.frame.size.height;
    const QRect region(
        qRound((NSMinX(inWindow) - sourceRect.origin.x) * density),
        qRound((windowHeight - NSMaxY(inWindow) - sourceRect.origin.y) *
               density),
        qRound(inWindow.size.width * density),
        qRound(inWindow.size.height * density));
    return region.intersected(QRect(QPoint(0, 0), frameSize));
}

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

std::unique_ptr<FrameFlicker> startFlicker(NSView *host, NSView *pdf) {
    auto flicker = std::make_unique<FrameFlicker>();
    flicker->view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 2, 2)];
    flicker->view.wantsLayer = YES;
    flicker->view.layer.backgroundColor = NSColor.redColor.CGColor;
    [host addSubview:flicker->view positioned:NSWindowAbove relativeTo:pdf];
    FrameFlicker *raw = flicker.get();
    __block BOOL bright = YES;
    flicker->timer =
        [NSTimer scheduledTimerWithTimeInterval:.004
                                        repeats:YES
                                          block:^(NSTimer *) {
                                            bright = !bright;
                                            raw->view.layer.backgroundColor =
                                                (bright ? NSColor.redColor
                                                        : NSColor.greenColor)
                                                    .CGColor;
                                          }];
    return flicker;
}

// Captures the window for `duration` seconds after running `action`.
std::shared_ptr<CapturedFrames>
captureHandoff(PDFView *pdf, double density, double duration,
               void (^action)(void), NSRect &sourceRect, QString &error,
               int captureRate = 60) {
    FrameCollector *collector = [FrameCollector new];
    collector->captured = std::make_shared<CapturedFrames>();
    const auto windowId = pdf.window.windowNumber;
    const int displayRate = pdf.window.screen.maximumFramesPerSecond;
    const int frameRate =
        displayRate > 0 ? std::min(captureRate, displayRate) : captureRate;
    NSRect rect = [pdf convertRect:pdf.bounds toView:nil];
    rect.origin.y = pdf.window.frame.size.height - NSMaxY(rect);
    sourceRect = rect;

    QEventLoop capture;
    QPointer<QEventLoop> loop(&capture);
    SCStream *__block stream = nil;
    NSTimer *__block actionTimer = nil;
    NSTimer *__block stopTimer = nil;
    QString __block failure;
    const char *__block stage = "finding the test window";
    bool __block completed = false;
    auto finish = ^(NSError *captureError) {
      if (!loop) return;
      if (captureError)
          failure = QString::fromNSString(captureError.localizedDescription);
      completed = true;
      loop->quit();
    };
    auto stop = ^(NSTimer *) {
      stage = "stopping the stream";
      [stream stopCaptureWithCompletionHandler:^(NSError *captureError) {
        dispatch_async(dispatch_get_main_queue(), ^{ finish(captureError); });
      }];
    };
    auto startCapture = ^(SCWindow *window) {
      stage = "starting the stream";
      SCContentFilter *filter =
          [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
      SCStreamConfiguration *config = [SCStreamConfiguration new];
      config.sourceRect = rect;
      config.width = std::max(2, qRound(rect.size.width * density));
      config.height = std::max(2, qRound(rect.size.height * density));
      config.minimumFrameInterval = CMTimeMake(1, frameRate);
      // referencePage renders into sRGB. The default capture profile follows
      // the monitor and can shift fixture colors beyond the oracle tolerance.
      config.colorSpaceName = kCGColorSpaceSRGB;
      config.pixelFormat = kCVPixelFormatType_32BGRA;
      config.showsCursor = NO;
      config.ignoreShadowsSingleWindow = YES;
      stream = [[SCStream alloc] initWithFilter:filter
                                  configuration:config
                                       delegate:nil];
      NSError *captureError = nil;
      if (![stream addStreamOutput:collector
                              type:SCStreamOutputTypeScreen
                sampleHandlerQueue:dispatch_queue_create("handoff.probe",
                                                         DISPATCH_QUEUE_SERIAL)
                             error:&captureError]) {
          finish(captureError);
          return;
      }
      [stream startCaptureWithCompletionHandler:^(NSError *startError) {
        dispatch_async(dispatch_get_main_queue(), ^{
          if (!loop) {
              if (!startError) [stream stopCaptureWithCompletionHandler:nil];
              return;
          }
          if (startError) {
              finish(startError);
              return;
          }
          stage = "moving the view";
          actionTimer = [NSTimer
              scheduledTimerWithTimeInterval:.25
                                     repeats:NO
                                       block:^(NSTimer *) {
                                         action();
                                         stopTimer = [NSTimer
                                             scheduledTimerWithTimeInterval:
                                                 duration
                                                                    repeats:NO
                                                                      block:
                                                                          stop];
                                       }];
        });
      }];
    };
    auto findWindow = ^(SCShareableContent *content, NSError *captureError) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (!loop) return;
        if (captureError) {
            finish(captureError);
            return;
        }
        for (SCWindow *window in content.windows) {
            if (window.windowID != windowId) continue;
            startCapture(window);
            return;
        }
        failure = QStringLiteral("Test window unavailable for capture");
        finish(nil);
      });
    };
    auto requestWindow = ^(NSTimer *) {
      [SCShareableContent
          getCurrentProcessShareableContentWithCompletionHandler:findWindow];
    };
    NSTimer *warmup = [NSTimer scheduledTimerWithTimeInterval:.5
                                                      repeats:NO
                                                        block:requestWindow];
    QTimer::singleShot(20000, &capture, &QEventLoop::quit);
    capture.exec();
    [warmup invalidate];
    [actionTimer invalidate];
    [stopTimer invalidate];
    if (!completed) {
        [stream stopCaptureWithCompletionHandler:nil];
        failure = QStringLiteral("Native capture timed out while %1")
                      .arg(QString::fromLatin1(stage));
    }
    error = failure;
    if (!failure.isEmpty()) return {};
    return collector->captured;
}

// Writes a new clip origin for `page` the way a demand sync will, then
// measures which readiness signals fire and which presented frames are
// incomplete. `pageFraction` places that fraction of the page above the
// viewport's top edge.
HandoffRun runHandoff(PDFView *pdf, PdfReadinessProbe *probe, NSUInteger page,
                      double pageFraction, const QString &name,
                      QString &error) {
    HandoffRun run;
    run.name = name;
    __block double actionTime = 0;
    __block double fireLimit = 0;
    __block QList<NSUInteger> pageNumbers;
    __block NSMutableArray<NSValue *> *viewRects = [NSMutableArray array];
    __block NSMutableDictionary<NSString *, NSNumber *> *fires =
        [NSMutableDictionary dictionary];
    __block NSTimer *poller = nil;
    NSRect sourceRect = NSZeroRect;
    auto captured = captureHandoff(
        pdf, pdf.window.backingScaleFactor, .5,
        ^{
          NSClipView *clip = pdf.documentView.enclosingScrollView.contentView;
          NSView *document = pdf.documentView;
          PDFPage *target = [pdf.document pageAtIndex:page];
          const NSRect documentRect = pageDocumentRect(pdf, target);
          const double top = document.isFlipped
                                 ? NSMinY(documentRect) +
                                       pageFraction * documentRect.size.height
                                 : NSMaxY(documentRect) -
                                       pageFraction * documentRect.size.height;
          NSRect bounds = clip.bounds;
          bounds.origin =
              NSMakePoint(NSMinX(documentRect),
                          document.isFlipped ? top : top - bounds.size.height);
          bounds = [clip constrainBoundsRect:bounds];
          // The target page set comes from document geometry, not from a
          // layout PDFKit may not have produced yet.
          pageNumbers = pagesInDocumentRect(pdf, bounds);
          [probe resetAtCurrentViewport];
          actionTime =
              CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()));
          fireLimit = actionTime + .4;
          [clip scrollToPoint:bounds.origin];
          [[document enclosingScrollView] reflectScrolledClipView:clip];
          for (NSUInteger index : pageNumbers) {
              PDFPage *visible = [pdf.document pageAtIndex:index];
              [viewRects
                  addObject:[NSValue
                                valueWithRect:[pdf convertRect:pageDocumentRect(
                                                                   pdf, visible)
                                                      fromView:document]]];
          }
          // A run-loop turn in place of PDFKit's own readiness callback.
          poller = [NSTimer
              scheduledTimerWithTimeInterval:.002
                                     repeats:YES
                                       block:^(NSTimer *timer) {
                                         for (int signal = 0;
                                              signal < PdfReadinessSignalCount;
                                              ++signal) {
                                             NSString *key =
                                                 PdfReadinessSignalName((
                                                     PdfReadinessSignal)signal);
                                             if (fires[key]) continue;
                                             if ([probe isReadyForSignal:
                                                            (PdfReadinessSignal)
                                                                signal])
                                                 fires[key] = @(CMTimeGetSeconds(
                                                     CMClockGetTime(
                                                         CMClockGetHostTimeClock())));
                                         }
                                         const double now =
                                             CMTimeGetSeconds(CMClockGetTime(
                                                 CMClockGetHostTimeClock()));
                                         if (now > fireLimit ||
                                             probe.secondsSinceReset > .4)
                                             [timer invalidate];
                                       }];
        },
        sourceRect, error);
    [poller invalidate];
    if (!captured || captured->frames.empty()) return run;

    QList<HandoffPage> pages;
    for (int i = 0; i < pageNumbers.size(); ++i) {
        HandoffPage entry;
        entry.index = pageNumbers[i];
        entry.viewRect = [viewRects[i] rectValue];
        entry.reference = referencePage([pdf.document pageAtIndex:entry.index]);
        double top = 0, bottom = 1;
        visibleFractions(entry.viewRect, pdf.bounds, top, bottom);
        entry.background = dominantColor(
            entry.reference, referenceArea(entry.reference, top, bottom));
        pages.append(entry);
        run.pages.append(entry.index);
    }

    const double density = pdf.window.backingScaleFactor;
    const double frameInterval =
        1.0 / std::max(1, int(pdf.window.screen.maximumFramesPerSecond));
    QVector<double> frameTimes;
    QVector<bool> frameDrawn;
    {
        std::lock_guard lock(captured->mutex);
        const QSize frameSize = captured->frames.front().size();
        for (size_t index = 0; index < captured->frames.size(); ++index) {
            const double time = captured->times[index];
            if (time < actionTime) continue;
            bool drawn = !pages.isEmpty();
            double worst = 1;
            for (const HandoffPage &entry : pages) {
                const QRect region = frameRegion(
                    pdf, entry.viewRect, sourceRect, density, frameSize);
                const double share = colorShare(captured->frames[index], region,
                                                entry.background);
                if (region.isEmpty() || share < .5) drawn = false;
                worst = std::min(worst, share);
                if (index + 1 == captured->frames.size()) {
                    run.details +=
                        QStringLiteral("p%1 view=%2,%3 %4x%5 region=%6,%7 "
                                       "%8x%9 background=%10,%11,%12 "
                                       "share=%13 ")
                            .arg(entry.index)
                            .arg(NSMinX(entry.viewRect), 0, 'f', 0)
                            .arg(NSMinY(entry.viewRect), 0, 'f', 0)
                            .arg(entry.viewRect.size.width, 0, 'f', 0)
                            .arg(entry.viewRect.size.height, 0, 'f', 0)
                            .arg(region.x())
                            .arg(region.y())
                            .arg(region.width())
                            .arg(region.height())
                            .arg(qRed(entry.background))
                            .arg(qGreen(entry.background))
                            .arg(qBlue(entry.background))
                            .arg(share, 0, 'f', 2);
                }
            }
            frameTimes.append(time);
            frameDrawn.append(drawn);
            if (drawn) run.worstShare = std::min(run.worstShare, worst);
        }
    }
    run.framesCaptured = int(captured->frames.size());
    run.framesAfterAction = frameTimes.size();
    for (int index = 0; index < frameTimes.size(); ++index) {
        if (!frameDrawn[index]) continue;
        run.convergence = frameTimes[index] - actionTime;
        break;
    }
    for (NSString *key in fires) {
        const double fire = [fires[key] doubleValue];
        const QString name = QString::fromNSString(key);
        run.fires[name] = fire - actionTime;
        int falsePositives = 0;
        for (int index = 0; index < frameTimes.size(); ++index) {
            if (frameTimes[index] < fire + frameInterval * .5) continue;
            if (!frameDrawn[index]) ++falsePositives;
        }
        run.falsePositives[name] = falsePositives;
    }
    for (int signal = 0; signal < PdfReadinessSignalCount; ++signal) {
        const QString key = QString::fromNSString(
            PdfReadinessSignalName(static_cast<PdfReadinessSignal>(signal)));
        if (!run.fires.contains(key)) run.fires[key] = -1;
        if (!run.falsePositives.contains(key)) run.falsePositives[key] = -1;
    }
    if (run.convergence < 0) {
        const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
        if (!output.isEmpty()) {
            QDir().mkpath(output);
            captured->frames.back().save(output + "/handoff-" + name + ".png");
        }
    }
    return run;
}

QString describeHandoff(const HandoffRun &run) {
    QString fires, falsePositives;
    for (auto it = run.fires.cbegin(); it != run.fires.cend(); ++it)
        fires += QStringLiteral("%1=%2ms ")
                     .arg(it.key())
                     .arg(it.value() * 1000, 0, 'f', 1);
    for (auto it = run.falsePositives.cbegin(); it != run.falsePositives.cend();
         ++it)
        falsePositives +=
            QStringLiteral("%1=%2 ").arg(it.key()).arg(it.value());
    return QStringLiteral("handoff %1 pages=%2 frames=%3/%8 convergence=%4ms "
                          "share=%5 fires[%6] falsePositives[%7]")
               .arg(run.name)
               .arg(run.pages.size())
               .arg(run.framesAfterAction)
               .arg(run.convergence * 1000, 0, 'f', 1)
               .arg(run.worstShare, 0, 'f', 2)
               .arg(fires, falsePositives)
               .arg(run.framesCaptured) +
           (run.convergence < 0 ? QStringLiteral(" [%1]").arg(run.details)
                                : QString());
}

// Keep AppKit running continuously through warmup, capture, and scrolling.
// ScreenCaptureKit only records the test process's window.
std::shared_ptr<CapturedFrames>
captureScroll(PDFView *pdf, int steps, double density, void (^scroll)(int),
              QString &error, double interval = .032, int captureRate = 60) {
    FrameCollector *collector = [FrameCollector new];
    collector->captured = std::make_shared<CapturedFrames>();
    const auto windowId = pdf.window.windowNumber;
    const int displayRate = pdf.window.screen.maximumFramesPerSecond;
    // Requesting frames faster than the display can present them produces
    // repeated captures. Keep the input timer at its independent test rate.
    const int frameRate =
        displayRate > 0 ? std::min(captureRate, displayRate) : captureRate;
    NSRect rect = [pdf convertRect:pdf.bounds toView:nil];
    rect.origin.y = pdf.window.frame.size.height - NSMaxY(rect);

    QEventLoop rendering;
    QPointer<QEventLoop> loop(&rendering);
    SCStream *__block stream = nil;
    NSTimer *__block scrollTimer = nil;
    NSTimer *__block stopTimer = nil;
    QString __block failure;
    const char *__block captureStage = "finding the test window";
    bool __block completed = false;
    auto finish = ^(NSError *captureError) {
      if (!loop) return;
      if (captureError)
          failure = QString::fromNSString(captureError.localizedDescription);
      completed = true;
      loop->quit();
    };
    auto stop = ^(NSTimer *) {
      captureStage = "stopping the stream";
      [stream stopCaptureWithCompletionHandler:^(NSError *captureError) {
        dispatch_async(dispatch_get_main_queue(), ^{ finish(captureError); });
      }];
    };
    auto startScrolling = ^(NSTimer *) {
      int __block step = 0;
      scroll(0);
      if (steps == 1) {
          stopTimer = [NSTimer scheduledTimerWithTimeInterval:.8
                                                      repeats:NO
                                                        block:stop];
          return;
      }
      scrollTimer = [NSTimer
          scheduledTimerWithTimeInterval:interval
                                 repeats:YES
                                   block:^(NSTimer *timer) {
                                     scroll(++step);
                                     if (step != steps - 1) return;
                                     [timer invalidate];
                                     stopTimer = [NSTimer
                                         scheduledTimerWithTimeInterval:.4
                                                                repeats:NO
                                                                  block:stop];
                                   }];
    };
    auto startCapture = ^(SCWindow *window) {
      captureStage = "starting the stream";
      SCContentFilter *filter =
          [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
      SCStreamConfiguration *config = [SCStreamConfiguration new];
      config.sourceRect = rect;
      config.width = qRound(rect.size.width * density);
      config.height = qRound(rect.size.height * density);
      config.minimumFrameInterval = CMTimeMake(1, frameRate);
      config.pixelFormat = kCVPixelFormatType_32BGRA;
      config.showsCursor = NO;
      config.ignoreShadowsSingleWindow = YES;
      stream = [[SCStream alloc] initWithFilter:filter
                                  configuration:config
                                       delegate:nil];
      NSError *captureError = nil;
      if (![stream addStreamOutput:collector
                              type:SCStreamOutputTypeScreen
                sampleHandlerQueue:dispatch_queue_create("render.probe",
                                                         DISPATCH_QUEUE_SERIAL)
                             error:&captureError]) {
          finish(captureError);
          return;
      }
      [stream startCaptureWithCompletionHandler:^(NSError *startError) {
        dispatch_async(dispatch_get_main_queue(), ^{
          if (!loop) {
              if (!startError) [stream stopCaptureWithCompletionHandler:nil];
              return;
          }
          if (startError)
              finish(startError);
          else {
              captureStage = "capturing the scroll";
              scrollTimer =
                  [NSTimer scheduledTimerWithTimeInterval:.2
                                                  repeats:NO
                                                    block:startScrolling];
          }
        });
      }];
    };
    auto findWindow = ^(SCShareableContent *content, NSError *captureError) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (!loop) return;
        if (captureError) {
            finish(captureError);
            return;
        }
        for (SCWindow *window in content.windows) {
            if (window.windowID != windowId) continue;
            startCapture(window);
            return;
        }
        failure = QStringLiteral("Test window unavailable for capture");
        finish(nil);
      });
    };
    auto requestWindow = ^(NSTimer *) {
      [SCShareableContent
          getCurrentProcessShareableContentWithCompletionHandler:findWindow];
    };
    NSTimer *warmup = [NSTimer scheduledTimerWithTimeInterval:.5
                                                      repeats:NO
                                                        block:requestWindow];
    // WindowServer can take several seconds to start or stop a stream during
    // the suite. Measure scroll event delays separately from that setup.
    QTimer::singleShot(20000, &rendering, &QEventLoop::quit);
    rendering.exec();
    [warmup invalidate];
    [scrollTimer invalidate];
    [stopTimer invalidate];
    if (!completed) {
        [stream stopCaptureWithCompletionHandler:nil];
        failure = QStringLiteral("Native capture timed out while %1")
                      .arg(QString::fromLatin1(captureStage));
    }
    error = failure;
    if (!failure.isEmpty()) return {};
    return collector->captured;
}

QImage snapshot(NSView *view) {
    struct Capture {
        std::atomic_bool done = false;
        CGImageRef image = nullptr;
        ~Capture() {
            if (image) CGImageRelease(image);
        }
    };
    auto result = std::make_shared<Capture>();
    const auto windowId = view.window.windowNumber;
    const auto frame = view.window.frame;
    const auto scale = view.window.backingScaleFactor;
    // Current-process capture never requests access to other applications.
    [SCShareableContent
        getCurrentProcessShareableContentWithCompletionHandler:^(
            SCShareableContent *content, NSError *) {
          for (SCWindow *window in content.windows) {
              if (window.windowID != windowId) continue;
              SCContentFilter *filter = [[SCContentFilter alloc]
                  initWithDesktopIndependentWindow:window];
              SCStreamConfiguration *config = [SCStreamConfiguration new];
              config.width = qRound(frame.size.width * scale);
              config.height = qRound(frame.size.height * scale);
              config.showsCursor = NO;
              config.ignoreShadowsSingleWindow = YES;
              [SCScreenshotManager
                  captureImageWithFilter:filter
                           configuration:config
                       completionHandler:^(CGImageRef image, NSError *) {
                         if (image) result->image = CGImageRetain(image);
                         result->done.store(true);
                       }];
              return;
          }
          result->done.store(true);
        }];
    QElapsedTimer timeout;
    timeout.start();
    while (!result->done.load() && timeout.elapsed() < 5000)
        QTest::qWait(10);
    if (!result->done.load() || !result->image) return {};
    NSBitmapImageRep *bitmap =
        [[NSBitmapImageRep alloc] initWithCGImage:result->image];
    NSData *data = [bitmap representationUsingType:NSBitmapImageFileTypePNG
                                        properties:@{}];
    QImage image = QImage::fromData(static_cast<const uchar *>(data.bytes),
                                    data.length, "PNG");
    NSRect rect = [view convertRect:view.bounds toView:nil];
    return image.copy(
        qRound(rect.origin.x * scale),
        qRound((view.window.frame.size.height - NSMaxY(rect)) * scale),
        qRound(rect.size.width * scale), qRound(rect.size.height * scale));
}
double byRound(double value) { return std::round(value * 100) / 100; }
// Device-resolution tiles drawn above the bounded page rasters.
NSArray<CALayer *> *sliceLayers(PreviewHost *host) {
    NSMutableArray<CALayer *> *slices = [NSMutableArray new];
    for (CALayer *layer in host.layer.sublayers)
        if ([layer.name hasPrefix:@"T:"]) [slices addObject:layer];
    return slices;
}
size_t bitmapExtent(id pixels, bool width) {
    CFTypeRef ref = (__bridge CFTypeRef)pixels;
    if (!ref) return 0;
    if (CFGetTypeID(ref) == IOSurfaceGetTypeID())
        return width ? IOSurfaceGetWidth((IOSurfaceRef)ref)
                     : IOSurfaceGetHeight((IOSurfaceRef)ref);
    if (CFGetTypeID(ref) == CGImageGetTypeID())
        return width ? CGImageGetWidth((CGImageRef)ref)
                     : CGImageGetHeight((CGImageRef)ref);
    return 0;
}
NSScrollView *scrollSurface(PDFView *pdf) {
    for (NSView *view in pdf.superview.subviews)
        if ([NSStringFromClass(view.class)
                isEqualToString:@"OverlayScrollView"])
            return (NSScrollView *)view;
    return nil;
}
PreviewHost *previewSurface(PDFView *pdf) {
    for (NSView *view in pdf.superview.subviews)
        if ([view isKindOfClass:PreviewHost.class]) return (PreviewHost *)view;
    return nil;
}
NSRect logicalPageRect(PDFView *pdf, NSUInteger index) {
    NSView *document = pdf.documentView;
    const auto rect = pageDocumentRect(pdf, [pdf.document pageAtIndex:index]);
    const double factor = NSWidth([pdf convertRect:document.bounds
                                          fromView:document]) /
                          NSWidth(document.bounds);
    const auto viewport = scrollSurface(pdf).contentView.bounds.size;
    const double xPad =
        std::max(0.0, (viewport.width - NSWidth(document.bounds) * factor) / 2);
    const double yPad = std::max(
        0.0, (viewport.height - NSHeight(document.bounds) * factor) / 2);
    return NSMakeRect(NSMinX(rect) * factor + xPad,
                      (document.isFlipped
                           ? NSMinY(rect)
                           : NSHeight(document.bounds) - NSMaxY(rect)) *
                              factor +
                          yPad,
                      NSWidth(rect) * factor, NSHeight(rect) * factor);
}
bool pageIsInverted(PDFView *view) {
    return [[view valueForKey:@"invertPageColors"] boolValue];
}
void activateNativeWindow(QWidget *window) {
    QCoreApplication::processEvents();
    auto *host = (__bridge NSView *)(reinterpret_cast<void *>(window->winId()));
    [NSApp activateIgnoringOtherApps:YES];
    [host.window makeKeyAndOrderFront:nil];
    window->activateWindow();
    // Native activation is asynchronous. QtTest's manual event pumping can
    // leave it pending; let the real AppKit loop deliver its notifications.
    QEventLoop activation;
    QTimer poll;
    QObject::connect(&poll, &QTimer::timeout, &activation, [&] {
        if (NSApp.isActive && host.window.isKeyWindow &&
            window->isActiveWindow())
            activation.quit();
        else {
            // An unbundled test process can still be registering its regular
            // activation policy when the first request is sent. Retry from
            // the native loop; keep the real native/Qt activation assertions.
            [NSApp activateIgnoringOtherApps:YES];
            [host.window makeKeyAndOrderFront:nil];
            window->activateWindow();
        }
    });
    poll.start(100);
    QTimer::singleShot(2000, &activation, &QEventLoop::quit);
    activation.exec();
    if (!NSApp.isActive || !host.window.isKeyWindow ||
        !window->isActiveWindow())
        qWarning() << "Activation incomplete: policy/app/key/Qt"
                   << NSApp.activationPolicy << NSApp.isActive
                   << host.window.isKeyWindow << window->isActiveWindow();
}
void sendKey(PDFView *view, NSString *characters, NSString *unmodified,
             unsigned short code, NSEventModifierFlags flags) {
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                      location:NSZeroPoint
                                 modifierFlags:flags
                                     timestamp:0
                                  windowNumber:view.window.windowNumber
                                       context:nil
                                    characters:characters
                   charactersIgnoringModifiers:unmodified
                                     isARepeat:NO
                                       keyCode:code];
    if (view) {
        [view.window makeKeyAndOrderFront:nil];
        [NSApp sendEvent:event];
    } else
        [NSApp.mainMenu performKeyEquivalent:event];
}
void clickLink(PDFView *view, NSEventModifierFlags modifiers,
               NSPoint pagePoint = NSMakePoint(100, 625)) {
    QTRY_VERIFY_WITH_TIMEOUT(previewSurface(view).hidden, 1500);
    PDFPage *page = [view.document pageAtIndex:0];
    NSPoint point = [view convertPoint:pagePoint fromPage:page];
    point = [view convertPoint:point toView:nil];
    NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                       location:point
                                  modifierFlags:modifiers
                                      timestamp:0
                                   windowNumber:view.window.windowNumber
                                        context:nil
                                    eventNumber:1
                                     clickCount:1
                                       pressure:1];
    [view mouseDown:down];
    NSEvent *up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp
                                     location:point
                                modifierFlags:modifiers
                                    timestamp:0
                                 windowNumber:view.window.windowNumber
                                      context:nil
                                  eventNumber:2
                                   clickCount:1
                                     pressure:0];
    [view mouseUp:up];
}
} // namespace

class AdapterTest : public QObject {
    Q_OBJECT
    // Match production: one controller and one native default menu per process.
    std::unique_ptr<ApplicationController> application_;
  private slots:
    void commandWheelZoom_data() {
        QTest::addColumn<bool>("precise");
        QTest::addColumn<bool>("inverted");
        QTest::addColumn<int>("direction");
        QTest::addColumn<double>("scale");
        for (double scale : {.72, 1.77})
            for (bool precise : {false, true})
                for (bool inverted : {false, true})
                    for (int direction : {-1, 1})
                        QTest::newRow(qPrintable(
                            QString("%1-%2-%3-%4")
                                .arg(precise ? "pixels" : "lines")
                                .arg(inverted ? "inverted" : "normal")
                                .arg(direction > 0 ? "in" : "out")
                                .arg(scale)))
                            << precise << inverted << direction << scale;
    }
    void commandWheelZoom() {
        QFETCH(bool, precise);
        QFETCH(bool, inverted);
        QFETCH(int, direction);
        QFETCH(double, scale);
        QTemporaryDir temp;
        QString path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty()) {
            path = temp.filePath("command-wheel.pdf");
            QFile file(path);
            QVERIFY(file.open(QIODevice::WriteOnly));
            QByteArray text;
            for (int y = 40; y < 780; y += 40)
                text += "BT /F1 18 Tf 50 " + QByteArray::number(y) +
                        " Td (Wheel zoom preview text) Tj ET\n";
            file.write(fixture(false, 40, text));
        }
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        auto *window = application_->windowFor(tab);
        window->resize(950, 850);
        activateNativeWindow(window);
        tab->setAppearance(inverted ? AppearanceMode::Inverted
                                    : AppearanceMode::Normal);
        const int page = tab->view()->pageCount() > 8350 ? 8344 : 10;
        QVERIFY(tab->navigate(
            {{page, {0, .25}}, ZoomState{ZoomMode::Manual, scale}}));
        PDFView *pdf = native(tab->view());
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
        NSScrollView *overlay = scrollSurface(pdf);
        CGEventRef ordinary = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -30);
        auto scroll = [&] {
            [overlay scrollWheel:[NSEvent eventWithCGEvent:ordinary]];
            QCoreApplication::processEvents();
        };
        auto releaseWheel = qScopeGuard([&] { CFRelease(ordinary); });
        const auto initialOrigin = overlay.contentView.bounds.origin;
        scroll();
        QTRY_VERIFY(
            !NSEqualPoints(initialOrigin, overlay.contentView.bounds.origin));
        auto stopped = overlay.contentView.bounds.origin;
        const double initialScale = pdf.scaleFactor;
        const NSPoint point = [pdf convertPoint:NSMakePoint(250, 300)
                                         toView:nil];
        auto commandWheel = [&] {
            // Start with a window-bound mouse event, then convert its CGEvent
            // to a wheel packet. AppKit's mouse constructor rejects scroll
            // types.
            NSEvent *event = [NSEvent
                mouseEventWithType:NSEventTypeMouseMoved
                          location:point
                     modifierFlags:NSEventModifierFlagCommand
                         timestamp:NSProcessInfo.processInfo.systemUptime
                      windowNumber:pdf.window.windowNumber
                           context:nil
                       eventNumber:1
                        clickCount:0
                          pressure:0];
            CGEventRef cg = event.CGEvent;
            CGEventSetType(cg, kCGEventScrollWheel);
            CGEventSetIntegerValueField(cg, kCGScrollWheelEventIsContinuous,
                                        precise);
            CGEventSetIntegerValueField(cg, kCGScrollWheelEventDeltaAxis1,
                                        direction * 10);
            CGEventSetDoubleValueField(cg, kCGScrollWheelEventFixedPtDeltaAxis1,
                                       direction * 10);
            CGEventSetIntegerValueField(cg, kCGScrollWheelEventPointDeltaAxis1,
                                        direction * 400);
            event = [NSEvent eventWithCGEvent:cg];
            QCOMPARE(event.windowNumber, pdf.window.windowNumber);
            QCOMPARE(bool(event.hasPreciseScrollingDeltas), precise);
            QVERIFY(direction * event.scrollingDeltaY > 0);
            [NSApp postEvent:event atStart:NO];
            QCoreApplication::processEvents();
        };
        NSView *zoomPreview = nil;
        for (int step = 0; step < 2; ++step) {
            commandWheel();
            // The takeover position is sampled after dispatch; an earlier
            // animated wheel step may finish before Command reaches the router.
            if (step == 0) stopped = overlay.contentView.bounds.origin;
            QTest::qWait(25);
            scroll(); // Residual wheel events without Command must be ignored.
            QCOMPARE(pdf.scaleFactor, initialScale);
            QVERIFY(NSEqualPoints(stopped, overlay.contentView.bounds.origin));
            NSView *current = nil;
            for (NSView *child in pdf.superview.subviews)
                if ([NSStringFromClass(child.class) isEqual:@"ResizePreview"])
                    current = child;
            QVERIFY(current);
            if (zoomPreview) QVERIFY(current == zoomPreview);
            zoomPreview = current;
        }
        [overlay.contentView
            scrollToPoint:NSMakePoint(stopped.x, stopped.y + 8)];
        QVERIFY(NSEqualPoints(stopped, overlay.contentView.bounds.origin));
        QTRY_VERIFY(direction * (pdf.scaleFactor - initialScale) > 0);
        // Layout completion must keep the composed zoom visible until either
        // sibling page rasters or native tiles are ready.
        if (!previewSurface(pdf).hidden) {
            bool covered = false;
            for (NSView *child in pdf.superview.subviews)
                covered |=
                    [NSStringFromClass(child.class) isEqual:@"ResizePreview"];
            if (!covered)
                for (CALayer *paper in previewSurface(pdf).layer.sublayers)
                    QVERIFY2(paper.contents,
                             "Zoom cover removed before page rasters arrived");
        }
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
        for (NSView *child in pdf.superview.subviews)
            QVERIFY(![NSStringFromClass(child.class) isEqual:@"ResizePreview"]);
        QTest::qWait(100);
        const QImage rendered = snapshot(pdf.superview);
        QVERIFY(!rendered.isNull());
        int renderedInk = 0;
        for (int y = 30; y < rendered.height() - 30; ++y)
            for (int x = rendered.width() / 4; x < rendered.width() * 3 / 4;
                 ++x) {
                const int gray = qGray(rendered.pixel(x, y));
                renderedInk += inverted ? gray > 128 : gray < 128;
            }
        QVERIFY2(renderedInk > 100, "Native wheel zoom handoff lost its text");
        const double ratio = pdf.scaleFactor / initialScale;
        QVERIFY(direction * (ratio - 1) > 0);
        // Even two heavily accelerated packets stay within roughly 12%.
        QVERIFY(ratio > .88 && ratio < 1.125);
        for (CALayer *paper in previewSurface(pdf).layer.sublayers)
            QCOMPARE(paper.sublayers.count, NSUInteger(0));
        if (scale > 1 && !precise) {
            QString error;
            auto *sendWheel = &commandWheel;
            const auto frames = captureScroll(
                pdf, 8, pdf.window.backingScaleFactor,
                ^(int) { (*sendWheel)(); }, error, .25);
            QVERIFY2(frames, qPrintable(error));
            std::lock_guard lock(frames->mutex);
            QVERIFY(frames->frames.size() > 2);
            for (const QImage &frame : frames->frames) {
                int ink = 0;
                for (int y = 30; y < frame.height() - 30; ++y)
                    for (int x = frame.width() / 4; x < frame.width() * 3 / 4;
                         ++x) {
                        const int gray = qGray(frame.pixel(x, y));
                        ink += inverted ? gray > 128 : gray < 128;
                    }
                QVERIFY2(ink > 100, "Blank frame during repeated wheel zoom");
            }
        }
        const auto before = overlay.contentView.bounds.origin;
        scroll();
        QTRY_VERIFY(!NSEqualPoints(before, overlay.contentView.bounds.origin));
    }

    void scrollingToMiddleZoom_data() {
        QTest::addColumn<bool>("inverted");
        QTest::addColumn<int>("direction");
        QTest::newRow("normal-in") << false << 1;
        QTest::newRow("normal-out") << false << -1;
        QTest::newRow("inverted-in") << true << 1;
        QTest::newRow("inverted-out") << true << -1;
    }
    void scrollingToMiddleZoom() {
        QFETCH(bool, inverted);
        QFETCH(int, direction);
        QTemporaryDir temp;
        QString path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty()) {
            path = temp.filePath("scroll-zoom.pdf");
            QFile file(path);
            QVERIFY(file.open(QIODevice::WriteOnly));
            file.write(fixture(false, 40));
        }
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        auto *window = application_->windowFor(tab);
        window->resize(950, 850);
        activateNativeWindow(window);
        tab->setAppearance(inverted ? AppearanceMode::Inverted
                                    : AppearanceMode::Normal);
        const int page = tab->view()->pageCount() > 8350 ? 8344 : 10;
        QVERIFY(tab->navigate(
            {{page, {0, .25}}, ZoomState{ZoomMode::Manual, .72}}));
        PDFView *pdf = native(tab->view());
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
        NSScrollView *overlay = scrollSurface(pdf);
        const NSPoint point = [pdf convertPoint:NSMakePoint(250, 300)
                                         toView:nil];
        auto wheel = [&] {
            CGEventRef cg = CGEventCreateScrollWheelEvent(
                nullptr, kCGScrollEventUnitPixel, 1, -30);
            CGEventSetLocation(
                cg, NSPointToCGPoint([pdf.window convertPointToScreen:point]));
            [overlay scrollWheel:[NSEvent eventWithCGEvent:cg]];
            CFRelease(cg);
            QCoreApplication::processEvents();
        };
        auto mouse = [&](NSEventType type, double dy) {
            NSEvent *event = [NSEvent
                mouseEventWithType:type
                          location:NSMakePoint(point.x, point.y + dy)
                     modifierFlags:0
                         timestamp:NSProcessInfo.processInfo.systemUptime
                      windowNumber:pdf.window.windowNumber
                           context:nil
                       eventNumber:1
                        clickCount:1
                          pressure:type == NSEventTypeOtherMouseUp ? 0 : 1];
            CGEventRef cg = event.CGEvent;
            CGEventSetType(cg, type == NSEventTypeOtherMouseDown
                                   ? kCGEventOtherMouseDown
                               : type == NSEventTypeOtherMouseUp
                                   ? kCGEventOtherMouseUp
                                   : kCGEventOtherMouseDragged);
            CGEventSetIntegerValueField(cg, kCGMouseEventButtonNumber, 2);
            event = [NSEvent eventWithCGEvent:cg];
            QCOMPARE(event.windowNumber, pdf.window.windowNumber);
            QCOMPARE(event.buttonNumber, NSInteger(2));
            [NSApp postEvent:event atStart:NO];
            QCoreApplication::processEvents();
        };
        const auto initial = overlay.contentView.bounds.origin;
        wheel();
        QTRY_VERIFY(!NSEqualPoints(initial, overlay.contentView.bounds.origin));
        QVERIFY(!previewSurface(pdf).hidden);
        mouse(NSEventTypeOtherMouseDown, 0);
        const auto stopped = overlay.contentView.bounds.origin;
        const double initialScale = pdf.scaleFactor;
        NSView *zoomPreview = nil;
        for (int step = 1; step <= 12; ++step) {
            mouse(NSEventTypeOtherMouseDragged, direction * step * 3);
            QTest::qWait(20);
            // Mos can keep producing ordinary (unphased) wheel events after
            // the button press. They must not commit/restart interactive zoom.
            wheel();
            QCOMPARE(pdf.scaleFactor, initialScale);
            QVERIFY(NSEqualPoints(stopped, overlay.contentView.bounds.origin));
            NSView *current = nil;
            for (NSView *child in pdf.superview.subviews)
                if ([NSStringFromClass(child.class) isEqual:@"ResizePreview"])
                    current = child;
            QVERIFY(current);
            if (zoomPreview) QVERIFY(current == zoomPreview);
            zoomPreview = current;
        }
        // A delayed AppKit scroll animation must not move the logical anchor
        // underneath a zoom already in progress.
        [overlay.contentView
            scrollToPoint:NSMakePoint(stopped.x, stopped.y + 8)];
        QVERIFY(NSEqualPoints(stopped, overlay.contentView.bounds.origin));
        QTest::qWait(600); // Longer than both native readiness attempts.
        for (CALayer *paper in previewSurface(pdf).layer.sublayers)
            QCOMPARE(paper.sublayers.count, NSUInteger(0));
        mouse(NSEventTypeOtherMouseUp, direction * 36);
        QTRY_VERIFY(direction * (pdf.scaleFactor - initialScale) > 0);
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
        for (NSView *child in pdf.superview.subviews)
            QVERIFY(![NSStringFromClass(child.class) isEqual:@"ResizePreview"]);
    }

    void lowZoomNativeHandoff_data() {
        QTest::addColumn<double>("zoom");
        for (double zoom : {.25, .22, .21, .20, .15, .10})
            QTest::newRow(qPrintable(QString::number(zoom))) << zoom;
    }
    void lowZoomNativeHandoff() {
        QFETCH(double, zoom);
        QTemporaryDir temp;
        QString path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty()) {
            path = temp.filePath("low-zoom.pdf");
            QFile file(path);
            QVERIFY(file.open(QIODevice::WriteOnly));
            // Fractional page dimensions expose PDFKit's pixel snapping in
            // document coordinates, as in the ARM architecture manual.
            file.write(
                fixture(false, 40, {}, "Helvetica", {}, QSizeF(595.28, 792)));
        }
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        auto *window = application_->windowFor(tab);
        window->resize(950, 850);
        activateNativeWindow(window);
        const int middle = tab->view()->pageCount() > 8350 ? 8344 : 10;
        for (int page : {middle, 0, tab->view()->pageCount() - 1}) {
            QVERIFY(tab->navigate(
                {{page, {0, .25}}, ZoomState{ZoomMode::Manual, zoom}}));
            auto *pdf = native(tab->view());
            QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
            QTest::qWait(100); // Drain deferred native layout notifications.
            NSScrollView *overlay = scrollSurface(pdf);
            const auto origin = overlay.contentView.bounds.origin;
            CGEventRef wheel = CGEventCreateScrollWheelEvent(
                nullptr, kCGScrollEventUnitPixel, 1, page == 0 ? -30 : 30);
            [overlay scrollWheel:[NSEvent eventWithCGEvent:wheel]];
            CFRelease(wheel);
            QVERIFY(!previewSurface(pdf).hidden);
            QTRY_VERIFY(
                !NSEqualPoints(origin, overlay.contentView.bounds.origin));
            [pdf accessibilityHitTest:NSZeroPoint];
            QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
        }
    }

    void overlayScrollLifecycle() {
        QTemporaryDir temp;
        QFile file(temp.filePath("overlay.pdf"));
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture(false, 40));
        file.close();
        auto *tab = application_->openFile(file.fileName());
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        activateNativeWindow(application_->windowFor(tab));
        QVERIFY(
            tab->navigate({{10, {0, .25}}, ZoomState{ZoomMode::Manual, 1.2}}));
        auto *pdf = native(tab->view());
        QTRY_VERIFY(std::abs(pdf.scaleFactor - 1.2) < .001);
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
        NSScrollView *overlay = scrollSurface(pdf);
        QVERIFY(overlay);
        NSScrollView *frozen = pdf.documentView.enclosingScrollView;
        QCOMPARE(frozen.verticalScroller.alphaValue, 0.0);
        QVERIFY(!frozen.verticalScroller.enabled);
        const auto nativeOrigin = frozen.contentView.bounds.origin;
        const auto original = overlay.contentView.bounds.origin;
        auto wheel = [&] {
            CGEventRef cg = CGEventCreateScrollWheelEvent(
                nullptr, kCGScrollEventUnitPixel, 1, -30);
            // Direct delivery verifies the overlay begins before AppKit moves
            // it.
            NSPoint point = [pdf convertPoint:NSMakePoint(100, 100) toView:nil];
            CGEventSetLocation(
                cg, NSPointToCGPoint([pdf.window convertPointToScreen:point]));
            NSEvent *event = [NSEvent eventWithCGEvent:cg];
            [overlay scrollWheel:event];
            CFRelease(cg);
        };
        wheel();
        QVERIFY(!previewSurface(pdf).hidden);
        QTRY_VERIFY_WITH_TIMEOUT(
            !NSEqualPoints(original, overlay.contentView.bounds.origin), 200);
        QVERIFY(NSEqualPoints(nativeOrigin, frozen.contentView.bounds.origin));
        QTest::qWait(80);
        wheel();
        QTest::qWait(250); // PreviewIdle must never synchronize simply because
                           // time passed.
        QVERIFY(!previewSurface(pdf).hidden);
        QVERIFY(NSEqualPoints(nativeOrigin, frozen.contentView.bounds.origin));
        const auto anchor = tab->captureState().anchor;

        tab->setAppearance(AppearanceMode::Inverted);
        QVERIFY(native(tab->view()) == pdf);
        QVERIFY(NSEqualPoints(nativeOrigin, frozen.contentView.bounds.origin));
        QCOMPARE(tab->captureState().anchor.position, anchor.position);
        wheel();
        QVERIFY(NSEqualPoints(nativeOrigin, frozen.contentView.bounds.origin));
        QTest::qWait(160);
        // Keyboard input reaches the router through normal AppKit dispatch.
        tab->view()->focusDocument();
        const auto beforeKey = overlay.contentView.bounds.origin;
        NSEvent *key = [NSEvent
                       keyEventWithType:NSEventTypeKeyDown
                               location:NSZeroPoint
                          modifierFlags:0
                              timestamp:NSProcessInfo.processInfo.systemUptime
                           windowNumber:pdf.window.windowNumber
                                context:nil
                             characters:@" "
            charactersIgnoringModifiers:@" "
                              isARepeat:NO
                                keyCode:125];
        [NSApp sendEvent:key];
        QCOMPARE(overlay.contentView.bounds.origin.y, beforeKey.y + 40);
        QVERIFY(NSEqualPoints(nativeOrigin, frozen.contentView.bounds.origin));
        QTest::qWait(160);
        // New scroll input invalidates a demand target before readiness can
        // reveal it.
        [pdf accessibilityHitTest:NSZeroPoint];
        const auto syncOrigin = frozen.contentView.bounds.origin;
        wheel();
        QTest::qWait(250);
        QVERIFY(!previewSurface(pdf).hidden);
        QVERIFY(NSEqualPoints(syncOrigin, frozen.contentView.bounds.origin));
        // Explicit navigation forces a covered sync and restores click-through.
        QVERIFY(tab->navigate({{12, {0, .25}}, std::nullopt}));
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
        QCOMPARE(tab->view()->captureState().anchor.page, 12);
        QVERIFY(!NSEqualPoints(nativeOrigin, frozen.contentView.bounds.origin));

        // Scrolling and a selection click must keep the same shadow-free
        // page edges across the preview-to-PDFKit handoff.
        QVERIFY(!pdf.pageShadowsEnabled);
        tab->view()->setPointerTool(PointerTool::SelectText);
        wheel();
        QTest::qWait(250);
        QVERIFY(!previewSurface(pdf).hidden);
        for (CALayer *page in previewSurface(pdf).layer.sublayers)
            QCOMPARE(page.shadowOpacity, 0.0f);
        const NSPoint point = [pdf convertPoint:NSMakePoint(100, 100)
                                         toView:nil];
        for (NSEventType type :
             {NSEventTypeLeftMouseDown, NSEventTypeLeftMouseUp}) {
            [NSApp
                sendEvent:[NSEvent mouseEventWithType:type
                                             location:point
                                        modifierFlags:0
                                            timestamp:NSProcessInfo.processInfo
                                                          .systemUptime
                                         windowNumber:pdf.window.windowNumber
                                              context:nil
                                          eventNumber:1
                                           clickCount:1
                                             pressure:0]];
        }
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
        QVERIFY(!pdf.pageShadowsEnabled);
    }
    void pageNumberFollowsWheelScroll() {
        QTemporaryDir temp;
        QFile file(temp.filePath("wheel-scroll.pdf"));
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture(false, 40));
        file.close();
        auto *tab = application_->openFile(file.fileName());
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        activateNativeWindow(application_->windowFor(tab));
        QVERIFY(tab->navigate({{2, {0, 0}}, ZoomState{ZoomMode::Manual, 1.0}}));
        auto *pdf = native(tab->view());
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
        NSScrollView *overlay = scrollSurface(pdf);
        QVERIFY(overlay);
        auto wheel = [&](int delta) {
            CGEventRef cg = CGEventCreateScrollWheelEvent(
                nullptr, kCGScrollEventUnitPixel, 1, delta);
            NSPoint point = [pdf convertPoint:NSMakePoint(100, 100) toView:nil];
            CGEventSetLocation(
                cg, NSPointToCGPoint([pdf.window convertPointToScreen:point]));
            NSEvent *event = [NSEvent eventWithCGEvent:cg];
            [overlay scrollWheel:event];
            CFRelease(cg);
        };
        // Reading chrome is driven by the logical offset once the session
        // settles into PreviewIdle, so the toolbar page number has to follow a
        // plain wheel scroll without any click on the page.
        for (int run = 0; run < 4; ++run) {
            QSignalSpy stateChanges(tab->view(), &PdfView::stateChanged);
            const int before = tab->captureState().anchor.page;
            for (int step = 0; step < 20; ++step) {
                wheel(-60);
                QTest::qWait(12);
            }
            QTest::qWait(400);
            QVERIFY2(!stateChanges.isEmpty(),
                     "Settling never reached PreviewIdle, so the page number "
                     "stayed stale");
            QVERIFY(tab->captureState().anchor.page > before);
            for (int step = 0; step < 20; ++step) {
                wheel(60);
                QTest::qWait(12);
            }
            QTest::qWait(400);
        }
    }
    void darkPageEdges_data() {
        QTest::addColumn<double>("zoom");
        for (double zoom : {.72, .913, 1.13, 1.137, 1.25})
            QTest::newRow(qPrintable(QString::number(zoom))) << zoom;
    }
    void darkPageEdges() {
        QFETCH(double, zoom);
        auto *hints = qApp->styleHints();
        const auto originalScheme = hints->colorScheme();
        const auto restore =
            qScopeGuard([&] { hints->setColorScheme(originalScheme); });
        hints->setColorScheme(Qt::ColorScheme::Dark);
        QTRY_COMPARE(hints->colorScheme(), Qt::ColorScheme::Dark);
        QTemporaryDir temp;
        QFile file(temp.filePath("blank.pdf"));
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture(false, 4, "", "Helvetica", {}, QSizeF(595.28, 792)));
        file.close();
        auto *tab = application_->openFile(file.fileName());
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        auto *window = application_->windowFor(tab);
        window->resize(1250, 800);
        activateNativeWindow(window);
        tab->setAppearance(AppearanceMode::Inverted);
        QVERIFY(
            tab->navigate({{1, {0, .25}}, ZoomState{ZoomMode::Manual, zoom}}));
        auto *pdf = native(tab->view());
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
        QTest::qWait(150);
        const auto still = snapshot(pdf.superview);
        QVERIFY(!still.isNull());
        NSScrollView *overlay = scrollSurface(pdf);
        CGEventRef cg = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -30);
        [overlay scrollWheel:[NSEvent eventWithCGEvent:cg]];
        CFRelease(cg);
        QTRY_VERIFY(!previewSurface(pdf).hidden);
        QTest::qWait(300);
        const auto moving = snapshot(pdf.superview);
        QVERIFY(!moving.isNull());
        QCOMPARE(moving.pixelColor(moving.width() - 60, moving.height() / 2),
                 still.pixelColor(still.width() - 60, still.height() / 2));
        for (const auto &image : {still, moving})
            for (int x = 40; x < image.width() - 40; ++x)
                QVERIFY2(qGray(image.pixel(x, image.height() / 2)) <=
                             qGray(image.pixel(image.width() - 60,
                                               image.height() / 2)) +
                                 2,
                         "Inverted page has a bright edge");
    }

    void siblingPreviewHost() {
        QString error;
        auto revision = preparePdfDocumentBytes(fixture(), 1, error);
        QVERIFY2(revision, qPrintable(error));
        PreviewHost *host =
            [[PreviewHost alloc] initWithFrame:NSMakeRect(0, 0, 600, 800)
                                      revision:revision];
        [host setPageLayouts:{{0, {{0, 0}, {600, 800}}, 0, 2},
                              {1, {{0, 820}, {600, 800}}, 0, 2}}];
        auto update = [&](double y, bool inverted, unsigned generation) {
            [host updateOffset:{0, y}
                      viewport:{600, 800}
                         scale:1
                    colorSpace:NSColorSpace.sRGBColorSpace
                      inverted:inverted
                    generation:generation
                   towardFirst:NO];
        };
        update(0, false, 1);
        QCOMPARE(host.displayedPageCount, NSUInteger(1));
        QTRY_VERIFY(host.layer.sublayers.firstObject.contents != nil);
        update(820, true, 2);
        QTRY_VERIFY(host.layer.sublayers.firstObject.contents != nil);
        QVERIFY(CGColorEqualToColor(
            host.layer.sublayers.firstObject.backgroundColor,
            NSColor.blackColor.CGColor));
        update(0, false, 3);
        [host setPageLayouts:{}]; // A queued old-generation result cannot
                                  // resurrect a page.
        QTest::qWait(100);
        QCOMPARE(host.displayedPageCount, NSUInteger(0));
        // Exercise the worker's nonzero crop origin and rotated output
        // dimensions.
        NSData *bytes = [NSData dataWithBytes:revision->bytes().constData()
                                       length:revision->bytes().size()];
        PDFDocument *document = [[PDFDocument alloc] initWithData:bytes];
        PDFPage *page = [document pageAtIndex:0];
        [page setBounds:NSMakeRect(10, 20, 120, 200)
                 forBox:kPDFDisplayBoxCropBox];
        page.rotation = 90;
        NSData *rotated = document.dataRepresentation;
        auto rotatedRevision = preparePdfDocumentBytes(
            QByteArray(static_cast<const char *>(rotated.bytes),
                       rotated.length),
            2, error);
        QVERIFY(rotatedRevision);
        PreviewHost *rotatedHost =
            [[PreviewHost alloc] initWithFrame:NSMakeRect(0, 0, 200, 120)
                                      revision:rotatedRevision];
        [rotatedHost setPageLayouts:{{0, {{0, 0}, {200, 120}}, 90, 2}}];
        [rotatedHost updateOffset:{0, 0}
                         viewport:{200, 120}
                            scale:1
                       colorSpace:NSColorSpace.sRGBColorSpace
                         inverted:NO
                       generation:1
                      towardFirst:NO];
        QTRY_VERIFY(rotatedHost.layer.sublayers.firstObject.contents != nil);
        CFTypeRef pixels = (__bridge CFTypeRef)
                               rotatedHost.layer.sublayers.firstObject.contents;
        if (CFGetTypeID(pixels) == IOSurfaceGetTypeID()) {
            QCOMPARE(IOSurfaceGetWidth((IOSurfaceRef)pixels), size_t(200));
            QCOMPARE(IOSurfaceGetHeight((IOSurfaceRef)pixels), size_t(120));
        } else {
            QCOMPARE(CGImageGetWidth((CGImageRef)pixels), size_t(200));
            QCOMPARE(CGImageGetHeight((CGImageRef)pixels), size_t(120));
        }
        [host purgeRasterCache];
        [host setPageLayouts:{{99999, {{0, 0}, {600, 800}}, 0, 2}}];
        update(0, false, 4);
        [host setHandoffFailed:YES];
        QCOMPARE(host.layer.sublayers.firstObject.sublayers.count,
                 NSUInteger(1));
        QVERIFY(host.layer.sublayers.firstObject.contents == nil);
    }

    void readingSnapshotLatency() {
        QString error;
        const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        auto revision = path.isEmpty()
                            ? preparePdfDocumentBytes(fixture(), 1, error)
                            : preparePdfDocument(path, 1, error);
        QVERIFY2(revision, qPrintable(error));
        if (path.isEmpty()) {
            QVector<OutlineNode> outline;
            for (int i = 0; i < 16000; ++i)
                outline.append({quint64(i + 1),
                                QString("Section %1").arg(i),
                                Destination{{i % 4, {0, 0}}, {}},
                                {}});
            revision = std::make_shared<PdfDocument>(1, revision->bytes(),
                                                     revision->pageLabels(),
                                                     std::move(outline));
        }
        auto document = std::make_shared<DocumentRecord>();
        document->revision = revision;
        document->outline = std::make_shared<OutlineModel>(revision);
        DocumentRegistry registry;
        // Keep this diagnostic hidden; no physical scroll input is needed.
        TabController tab(document, registry);
        auto *tree = tab.findChild<QTreeView *>();
        QVERIFY(tree);
        tree->expand(tree->model()->index(0, 0));
        QElapsedTimer timer;
        timer.start();
        auto reading = tab.captureReading();
        const double elapsed = timer.nsecsElapsed() / 1e6;
        qInfo() << "Reading snapshot milliseconds" << elapsed;
        QVERIFY(!reading.sidebar["expanded"].toArray().isEmpty());
        QVERIFY2(elapsed < 16.7,
                 "Reading-state checkpoint blocked a display frame");
        // A checkpoint captures each tab for both its window and its document
        // resume record. Repeated scroll-only saves must reuse expansion data.
        timer.restart();
        for (int i = 0; i < 10; ++i)
            QCOMPARE(tab.captureReading().sidebar, reading.sidebar);
        const double repeated = timer.nsecsElapsed() / 1e6;
        qInfo() << "Ten unchanged snapshots milliseconds" << repeated;
        QVERIFY2(repeated < 16.7,
                 "Repeated checkpoints walked an unchanged outline");

        auto *search = tab.findChild<QLineEdit *>();
        QVERIFY(search);
        search->setText(tree->model()->index(0, 0).data().toString());
        const auto filtered = tab.captureReading();
        QCOMPARE(filtered.sidebar["baseline"], reading.sidebar["expanded"]);
        search->clear();
        QCOMPARE(tab.captureReading().sidebar["expanded"],
                 reading.sidebar["expanded"]);
        tree->collapse(tree->model()->index(0, 0));
        QVERIFY(tab.captureReading().sidebar["expanded"].toArray().isEmpty());
        tab.restoreReading(reading);
        QCOMPARE(tab.captureReading().sidebar["expanded"],
                 reading.sidebar["expanded"]);
    }

    void initTestCase() {
        application_ = std::make_unique<ApplicationController>();
        // A test executable is not launched by Finder as a foreground .app.
        // Establish that policy before tests that send native keyboard events.
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp activate];
    }
    void cleanup() {
        for (auto *window : application_->windows())
            window->close();
        QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
    }
    void cleanupTestCase() { application_.reset(); }
    void reloadBannerLayout() {
        QTemporaryDir temp;
        const auto path = temp.filePath("reload.pdf");
        const auto replacement = temp.filePath("replacement.pdf");
        for (const auto &location : {path, replacement}) {
            QFile file(location);
            QVERIFY(file.open(QIODevice::WriteOnly));
            file.write(fixture());
        }
        auto *tab = application_->openFile(path);
        auto *window = application_->windowFor(tab);
        QTRY_VERIFY(tab->view()->isReady());
        const auto revision = tab->view()->revision();
        const auto reject = connect(&application_->registry(),
                                    &DocumentRegistry::revisionStaging, this,
                                    [](DocumentRecord *, PdfRevision,
                                       bool &accepted) { accepted = false; });
        QVERIFY(
            !application_->registry().relocate(tab->document(), replacement));
        QLabel *message = nullptr;
        for (auto *label : tab->findChildren<QLabel *>())
            if (label->text().startsWith("Could not update")) message = label;
        QVERIFY(message);
        for (const QSize size : {QSize(700, 450), QSize(1100, 900)}) {
            window->resize(size);
            QTest::qWait(30);
            QVERIFY(message->isVisible());
            QVERIFY(message->parentWidget()->height() < tab->height() / 4);
            QVERIFY(tab->view()->height() > tab->height() * .7);
            for (auto *button :
                 message->parentWidget()->findChildren<QPushButton *>()) {
                QVERIFY(button->isVisible());
                QVERIFY(message->parentWidget()->rect().contains(
                    button->geometry()));
            }
            QCOMPARE(tab->view()->revision(), revision);
        }
        disconnect(reject);
        tab->retry();
        QTRY_VERIFY(tab->document()->error.isEmpty());
        QTRY_VERIFY(!message->isVisible());
    }
    void resizeReadingAnchor() {
        QString error;
        auto revision = preparePdfDocumentBytes(fixture(), 1, error);
        QVERIFY2(revision, qPrintable(error));
        QWidget window;
        window.resize(1100, 700);
        auto view = createPdfView();
        auto *layout = new QVBoxLayout(&window);
        layout->addWidget(view.get());
        QVERIFY(view->attachRevision(revision, error));
        window.show();
        QTRY_VERIFY(view->isReady());
        auto *pdf = native(view.get());
        for (int page : {1, 2}) { // Ordinary and rotated/cropped pages.
            view->restoreState({{page, {0, .35}},
                                {ZoomMode::FitWidth, 1},
                                AppearanceMode::Normal});
            QTest::qWait(50);
            const auto anchor = view->captureState().anchor;
            PDFPage *nativePage = [pdf.document pageAtIndex:page];
            NSView *document = pdf.documentView;
            NSClipView *clip = document.enclosingScrollView.contentView;
            const NSRect box = [nativePage boundsForBox:kPDFDisplayBoxCropBox];
            const auto pageRect = [&] {
                return [document convertRect:[pdf convertRect:box
                                                     fromPage:nativePage]
                                    fromView:pdf];
            };
            const double widthFraction =
                pageRect().size.width / clip.bounds.size.width;
            for (int cycle = 0; cycle < 6; ++cycle) {
                for (int width : {950, 850, 750, 920, 1100}) {
                    window.resize(width, 700);
                    // The opaque preview covers native layout until the
                    // controlled resize handoff confirms drawable pages.
                    QTRY_VERIFY(previewSurface(pdf).hidden);
                    const NSRect rect = pageRect();
                    const NSRect visible = clip.documentVisibleRect;
                    const double top = document.isFlipped
                                           ? NSMinY(visible) - NSMinY(rect)
                                           : NSMaxY(rect) - NSMaxY(visible);
                    QVERIFY2(std::abs(rect.size.width -
                                      widthFraction * clip.bounds.size.width) <
                                 2,
                             qPrintable(QString("Page width %1 at viewport %2")
                                            .arg(rect.size.width)
                                            .arg(clip.bounds.size.width)));
                    QVERIFY2(std::abs(top / rect.size.height -
                                      anchor.position.y()) < .002,
                             qPrintable(QString("Native anchor %1 expected %2 "
                                                "at width %3 logical %4")
                                            .arg(top / rect.size.height)
                                            .arg(anchor.position.y())
                                            .arg(width)
                                            .arg(view->captureState()
                                                     .anchor.position.y())));
                    QTest::qWait(20);
                    const auto actual = view->captureState();
                    QCOMPARE(actual.anchor.page, anchor.page);
                    // At most roughly 1.6 PDF points on the 800-point page.
                    QVERIFY2(std::abs(actual.anchor.position.y() -
                                      anchor.position.y()) < .002,
                             qPrintable(QString("Resize drift: %1 -> %2")
                                            .arg(anchor.position.y())
                                            .arg(actual.anchor.position.y())));
                    QCOMPARE(actual.zoom.mode, ZoomMode::FitWidth);
                    QVERIFY(pdf.documentView.frame.size.width <=
                            [pdf.documentView enclosingScrollView]
                                    .contentView.bounds.size.width +
                                1);
                }
            }
        }
    }
    void scrollClipsToPane() {
        QTemporaryDir temp;
        const auto path = temp.filePath("clip.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        QVERIFY(file.write(fixture(false)) > 0);
        file.close();
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        auto *window = application_->windowFor(tab);
        window->resize(900, 650);
        activateNativeWindow(window);
        QVERIFY(
            tab->navigate({{0, {0, .2}}, ZoomState{ZoomMode::Manual, 2.22}}));
        auto *pdf = native(tab->view());
        NSView *host = pdf.superview;
        NSView *content = pdf.window.contentView;
        // Model a scrolling sublayer whose tiles extend past the pane. Make
        // its overhang deterministic even when PDFKit clips its own tiles.
        const auto bounds = host.bounds;
        const auto tileFrame =
            NSMakeRect(NSMidX(bounds) - 20,
                       host.isFlipped ? -16 : NSMaxY(bounds) - 16, 40, 32);
        auto *tile = [[NSView alloc] initWithFrame:tileFrame];
        tile.wantsLayer = YES;
        tile.layer.backgroundColor = NSColor.magentaColor.CGColor;
        [host addSubview:tile positioned:NSWindowAbove relativeTo:nil];
        auto *scroll = scrollSurface(pdf);
        CGEventRef wheel = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -120);
        [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
        CFRelease(wheel);
        const QImage image = snapshot(content);
        QVERIFY(!image.isNull());
        const auto pane = [host convertRect:host.bounds toView:nil];
        const auto root = [content convertRect:content.bounds toView:nil];
        const auto scale = pdf.window.backingScaleFactor;
        const int x = qRound((NSMidX(pane) - NSMinX(root)) * scale);
        const int top = qRound((NSMaxY(root) - NSMaxY(pane)) * scale);
        QVERIFY(top > 16 * scale);
        const auto magenta = [](QRgb pixel) {
            return qRed(pixel) - qGreen(pixel) > 100 &&
                   qBlue(pixel) - qGreen(pixel) > 100;
        };
        QVERIFY(magenta(image.pixel(x, top + qRound(8 * scale))));
        QVERIFY(!magenta(image.pixel(x, top - qRound(8 * scale))));
    }
    void liveResizeFitWidth() {
        // A colored page gives us its edges and two reference marks in a
        // real window capture, including any stale page drawn over it.
        const auto drawing = "0.8 0.85 1 rg 0 0 600 800 re f\n"
                             "0.1 0.8 0.1 rg 0 455 600 10 re f\n"
                             "0.9 0.1 0.1 rg 70 0 18 800 re f\n";
        QString error;
        auto revision =
            preparePdfDocumentBytes(fixture(false, 2, drawing), 1, error);
        QVERIFY2(revision, qPrintable(error));
        QWidget window;
        window.resize(880, 580);
        auto view = createPdfView();
        auto *layout = new QVBoxLayout(&window);
        layout->addWidget(view.get());
        QVERIFY(view->attachRevision(revision, error));
        window.show();
        QTRY_VERIFY(view->isReady());
        NSView *host = native(view.get()).superview;
        for (bool inverted : {false, true}) {
            window.resize(880, 580);
            view->setInverted(inverted);
            auto *pdf = native(view.get());
            view->restoreState(
                {{0, {0, .35}},
                 {ZoomMode::FitWidth, 1},
                 inverted ? AppearanceMode::Inverted : AppearanceMode::Normal});
            QTest::qWait(150);
            const NSSize startSize = pdf.frame.size;
            const auto anchor = view->captureState().anchor;
            double topFraction = 0;
            auto verifyImage = [&](bool baseline) {
                const QImage image = snapshot(host);
                QVERIFY(!image.isNull());
                const auto pixel = [&](int x, int y) {
                    return image.pixel(x, y) ^ (inverted ? 0xffffff : 0);
                };
                int left = image.width(), right = -1, redRuns = 0;
                bool lastRed = false;
                for (int x = 0; x < image.width(); ++x) {
                    const QRgb color = pixel(x, 20);
                    const bool red = qRed(color) - qBlue(color) > 80;
                    if (red && !lastRed) ++redRuns;
                    lastRed = red;
                    if (red || qBlue(color) - qRed(color) > 25) {
                        left = std::min(left, x);
                        right = x;
                    }
                }
                QCOMPARE(redRuns, 1);
                const int pageWidth = right - left + 1;
                const auto scale = pdf.window.backingScaleFactor;
                QVERIFY2(pageWidth >= image.width() * .97 - 16 * scale,
                         qPrintable(QString("Page width %1 in %2-pixel view")
                                        .arg(pageWidth)
                                        .arg(image.width())));
                int greenTop = -1;
                for (int y = 20; y < image.height(); ++y) {
                    const QRgb color = pixel((left + right) / 2, y);
                    if (qGreen(color) - qRed(color) > 80) {
                        greenTop = y;
                        break;
                    }
                }
                QVERIFY(greenTop > 20);
                if (baseline) topFraction = double(greenTop) / pageWidth;
                QVERIFY2(std::abs(greenTop - topFraction * pageWidth) <= 3,
                         qPrintable(QString("Marker %1 expected %2")
                                        .arg(greenTop)
                                        .arg(topFraction * pageWidth)));
            };
            verifyImage(true);
            [pdf viewWillStartLiveResize];
            for (int width : {883, 1050, 1047, 760, 880, 1020}) {
                window.resize(width, 580);
                QVERIFY(NSEqualSizes(pdf.frame.size, startSize));
                verifyImage(false);
            }
            [pdf viewDidEndLiveResize];
            QVERIFY(NSEqualSizes(pdf.frame.size, host.bounds.size));
            QCOMPARE(view->captureState().zoom.mode, ZoomMode::FitWidth);
            QVERIFY(std::abs(view->captureState().anchor.position.y() -
                             anchor.position.y()) < .002);
            verifyImage(false);
        }
    }
    void liveResizeManualZoom() {
        QString error;
        auto revision = preparePdfDocumentBytes(fixture(false, 4000), 1, error);
        QVERIFY2(revision, qPrintable(error));
        QWidget window;
        window.resize(880, 580);
        auto view = createPdfView();
        auto *layout = new QVBoxLayout(&window);
        layout->addWidget(view.get());
        QVERIFY(view->attachRevision(revision, error));
        window.show();
        QTRY_VERIFY(view->isReady());
        QVERIFY(!view->testAttribute(Qt::WA_NativeWindow));
        PDFView *pdf = native(view.get());
        NSView *host = pdf.superview;
        for (double scale : {.75, 2.22}) {
            window.resize(880, 580);
            QSignalSpy changed(view.get(), &PdfView::stateChanged);
            constexpr int index = 1000;
            view->restoreState({{index, {.3, .35}},
                                {ZoomMode::Manual, scale},
                                AppearanceMode::Normal});
            QTRY_VERIFY(!changed.isEmpty());
            QTRY_COMPARE(pdf.scaleFactor, scale);
            const auto initialSize = pdf.frame.size;
            const auto anchor = view->captureState().anchor;
            QCOMPARE(anchor.page, index);
            PDFPage *page = [pdf.document pageAtIndex:index];
            const auto bounds = [page boundsForBox:kPDFDisplayBoxCropBox];
            const auto initialRect = [pdf convertRect:bounds fromPage:page];

            [pdf viewWillStartLiveResize];
            NSRect previewRect = NSZeroRect;
            for (const auto size : {QSize(880, 510), QSize(420, 510),
                                    QSize(930, 545), QSize(1050, 670)}) {
                window.resize(size);
                QVERIFY(NSEqualSizes(pdf.frame.size, initialSize));
                QCOMPARE(pdf.scaleFactor, scale);
                const auto pane = [host convertRect:host.bounds toView:nil];
                const auto frozen = [pdf convertRect:pdf.bounds toView:nil];
                QCOMPARE(NSMaxY(frozen), NSMaxY(pane));
                NSView *preview = host.subviews.lastObject;
                QVERIFY(preview != pdf);
                QVERIFY(NSEqualSizes(preview.frame.size, host.bounds.size));
                CALayer *first = preview.layer.sublayers.firstObject;
                QVERIFY(first.contents);
                previewRect = first.frame;
                QVERIFY(std::abs(NSWidth(previewRect) -
                                 bounds.size.width * scale) < 1);
                if (scale == 2.22 && size.width() == 420)
                    QVERIFY(std::abs(NSMinX(previewRect) -
                                     NSMinX(initialRect)) < 2);
            }
            [pdf viewDidEndLiveResize];
            QVERIFY(NSEqualSizes(pdf.frame.size, host.bounds.size));
            QCOMPARE(pdf.scaleFactor, scale);
            const auto state = view->captureState();
            QCOMPARE(state.zoom.mode, ZoomMode::Manual);
            QCOMPARE(state.anchor.page, index);
            QVERIFY(std::abs(state.anchor.position.y() - anchor.position.y()) <
                    .002);
            const NSRect rect = [pdf convertRect:bounds fromPage:page];
            const auto bottom = pdf.isFlipped
                                    ? NSHeight(pdf.bounds) - NSMaxY(rect)
                                    : NSMinY(rect);
            QVERIFY(std::abs(NSMinX(previewRect) - NSMinX(rect)) < 2);
            QVERIFY(std::abs(NSMinY(previewRect) - bottom) < 2);
        }
    }
    void liveResizeContentsDivider() {
        QTemporaryDir temp;
        const auto path = temp.filePath("divider.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        QVERIFY(file.write(fixture(true, 200)) > 0);
        file.close();
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        auto *window = application_->windowFor(tab);
        window->resize(1100, 700);
        QTRY_VERIFY(tab->view()->isReady());
        if (!tab->sidebarVisible()) tab->toggleSidebar();
        auto *splitter = tab->findChild<QSplitter *>();
        QVERIFY(splitter);
        auto *handle = splitter->handle(1);
        QVERIFY(handle->isVisible());
        QVERIFY(splitter->opaqueResize());
        auto *pdf = native(tab->view());
        auto *host = pdf.superview;
        for (const auto mode : {ZoomMode::Manual, ZoomMode::FitWidth}) {
            splitter->setSizes({260, 840});
            QSignalSpy changed(tab->view(), &PdfView::stateChanged);
            QVERIFY(tab->navigate({{100, {0, .35}}, ZoomState{mode, 2.22}}));
            QTRY_VERIFY(!changed.isEmpty());
            const auto anchor = tab->view()->captureState().anchor;
            const double scale = pdf.scaleFactor;
            const auto original = pdf.frame.size;
            const int sidebar = splitter->sizes().first();
            const QPoint start = handle->mapToGlobal(handle->rect().center());
            QTest::mousePress(handle, Qt::LeftButton, {},
                              handle->rect().center());
            for (int delta : {40, 90, 60}) {
                const QPoint position = start + QPoint(delta, 0);
                QMouseEvent move(QEvent::MouseMove,
                                 handle->mapFromGlobal(position), position,
                                 Qt::NoButton, Qt::LeftButton, Qt::NoModifier);
                QApplication::sendEvent(handle, &move);
                QCoreApplication::processEvents();
                QCOMPARE(splitter->sizes().first(), sidebar + delta);
                QVERIFY(NSWidth(host.bounds) < original.width);
                QVERIFY(NSEqualSizes(pdf.frame.size, original));
                QCOMPARE(pdf.scaleFactor, scale);
                auto *preview = host.subviews.lastObject;
                QVERIFY(preview != pdf);
                QVERIFY(NSEqualSizes(preview.frame.size, host.bounds.size));
                QVERIFY(preview.layer.sublayers.firstObject.contents);
            }
            if (mode == ZoomMode::FitWidth) {
                QEvent lostGrab(QEvent::UngrabMouse);
                QApplication::sendEvent(handle, &lostGrab);
                QVERIFY(NSEqualSizes(pdf.frame.size, host.bounds.size));
            }
            QTest::mouseRelease(handle, Qt::LeftButton, {},
                                handle->rect().center());
            QVERIFY(NSEqualSizes(pdf.frame.size, host.bounds.size));
            QTRY_VERIFY([NSStringFromClass(host.subviews.lastObject.class)
                isEqualToString:@"OverlayScrollView"]);
            QCOMPARE(tab->view()->captureState().zoom.mode, mode);
            if (mode == ZoomMode::Manual)
                QCOMPARE(pdf.scaleFactor, scale);
            else
                QVERIFY(pdf.scaleFactor < scale);
            const auto after = tab->view()->captureState().anchor;
            QCOMPARE(after.page, anchor.page);
            QVERIFY(std::abs(after.position.y() - anchor.position.y()) < .002);
        }
    }
    void tocResizeDoesNotScanTheWholeOutline() {
        const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty())
            QSKIP("Set MYPDFVIEWER_TEST_PDF to the supplied ARM manual.");
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        auto *window = application_->windowFor(tab);
        window->resize(1100, 700);
        QTRY_VERIFY(tab->view()->isReady());
        if (!tab->sidebarVisible()) tab->toggleSidebar();
        auto *tree = tab->findChild<QTreeView *>();
        auto *splitter = tab->findChild<QSplitter *>();
        auto *filter =
            tree ? static_cast<OutlineFilter *>(tree->model()) : nullptr;
        auto *model = tab->document()->outline.get();
        QVERIFY(tree && splitter && filter && model);

        // Expanding the largest section lays out hundreds of rows below the
        // viewport. Measuring them is proportional to the whole outline, so
        // the header must not do it once per drag step.
        QModelIndex largest;
        int mostChildren = 0;
        std::function<void(QModelIndex)> walk = [&](QModelIndex parent) {
            for (int row = 0; row < model->rowCount(parent); ++row) {
                const auto index = model->index(row, 0, parent);
                if (model->rowCount(index) > mostChildren) {
                    mostChildren = model->rowCount(index);
                    largest = index;
                }
                walk(index);
            }
        };
        walk({});
        QVERIFY(mostChildren > 50);
        for (auto parent = largest.parent(); parent.isValid();
             parent = parent.parent())
            tree->expand(filter->mapFromSource(parent));
        tree->expand(filter->mapFromSource(largest));
        QCoreApplication::processEvents();
        QVERIFY(tree->horizontalScrollBar()->maximum() > 0);

        QElapsedTimer elapsed;
        elapsed.start();
        for (int i = 0; i < 24; ++i) {
            tree->resize(240 + i * 5, tree->height());
            QCoreApplication::processEvents();
        }
        const qint64 perStep = elapsed.elapsed() / 24;
        qInfo() << "TOC resize per step ms:" << perStep
                << "expanded rows:" << mostChildren;
        // Resizing the sidebar used to rescan every laid-out row from the
        // header's size hint: ~40 ms per step with this outline.
        QVERIFY2(
            perStep < 10,
            qPrintable(QString("TOC resize step took %1 ms").arg(perStep)));
        QVERIFY(tree->horizontalScrollBar()->maximum() > 0);
    }
    void liveResizeFitPage() {
        QString error;
        auto revision = preparePdfDocumentBytes(fixture(false, 2), 1, error);
        QVERIFY2(revision, qPrintable(error));
        QWidget window;
        window.resize(880, 580);
        auto view = createPdfView();
        auto *layout = new QVBoxLayout(&window);
        layout->addWidget(view.get());
        QVERIFY(view->attachRevision(revision, error));
        window.show();
        QTRY_VERIFY(view->isReady());
        QSignalSpy changed(view.get(), &PdfView::stateChanged);
        view->restoreState(
            {{0, {}}, {ZoomMode::FitPage, 1}, AppearanceMode::Normal});
        QTRY_VERIFY(!changed.isEmpty());
        PDFView *pdf = native(view.get());
        NSView *host = pdf.superview;
        const auto initialSize = pdf.frame.size;
        const double initialScale = pdf.scaleFactor;
        [pdf viewWillStartLiveResize];
        NSRect previewPage = NSZeroRect;
        for (const auto size :
             {QSize(405, 780), QSize(960, 530), QSize(830, 620)}) {
            window.resize(size);
            QVERIFY(NSEqualSizes(pdf.frame.size, initialSize));
            QCOMPARE(pdf.scaleFactor, initialScale);
            NSView *preview = host.subviews.lastObject;
            CALayer *layer = preview.layer.sublayers.firstObject;
            QVERIFY(layer.contents);
            previewPage = layer.frame;
            QVERIFY(NSWidth(previewPage) <= NSWidth(preview.bounds));
            QVERIFY(NSHeight(previewPage) <= NSHeight(preview.bounds));
        }
        [pdf viewDidEndLiveResize];
        QVERIFY(NSEqualSizes(pdf.frame.size, host.bounds.size));
        QCOMPARE(view->captureState().zoom.mode, ZoomMode::FitPage);
        QCOMPARE(view->captureState().anchor.page, 0);
        PDFPage *page = [pdf.document pageAtIndex:0];
        const auto rect =
            [pdf convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                    fromPage:page];
        QVERIFY(std::abs(NSWidth(previewPage) - NSWidth(rect)) < 2);
        QVERIFY(std::abs(NSHeight(previewPage) - NSHeight(rect)) < 2);
    }
    void liveResizeAfterScroll_data() {
        QTest::addColumn<int>("finalHeight");
        QTest::newRow("original-size") << 700;
        QTest::newRow("changed-size") << 720;
    }
    void liveResizeAfterScroll() {
        QFETCH(int, finalHeight);
        // A colored band gives the page's on-screen position from a real
        // window capture. Resizing after scrolling must compose from the
        // reading position, not from PDFKit's last synchronized position.
        const auto drawing = "0.1 0.8 0.1 rg 0 500 600 12 re f\n";
        QString error;
        auto revision =
            preparePdfDocumentBytes(fixture(false, 6, drawing), 1, error);
        QVERIFY2(revision, qPrintable(error));
        QWidget window;
        window.resize(880, 700);
        auto view = createPdfView();
        auto *layout = new QVBoxLayout(&window);
        layout->addWidget(view.get());
        QVERIFY(view->attachRevision(revision, error));
        window.show();
        QTRY_VERIFY(view->isReady());
        QSignalSpy changed(view.get(), &PdfView::stateChanged);
        view->restoreState(
            {{0, {0, .2}}, {ZoomMode::Manual, 1.0}, AppearanceMode::Normal});
        QTRY_VERIFY(!changed.isEmpty());
        auto *pdf = native(view.get());
        QVERIFY(pdf);
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
        NSView *host = pdf.superview;
        NSScrollView *overlay = scrollSurface(pdf);
        NSClipView *clip = [pdf.documentView enclosingScrollView].contentView;
        QVERIFY(overlay);
        QVERIFY(clip);
        auto markerRow = [](const QImage &image) {
            const int x = image.width() / 2;
            for (int y = 0; y < image.height(); ++y) {
                const QRgb color = image.pixel(x, y);
                if (qGreen(color) - qRed(color) > 80 &&
                    qGreen(color) - qBlue(color) > 80)
                    return y;
            }
            return -1;
        };
        const int resting = markerRow(snapshot(host));
        QVERIFY(resting >= 0);

        // Scroll within the page. Previews cover the view and PDFView stays
        // frozen until a demand sync.
        const NSPoint frozen = clip.bounds.origin;
        const NSPoint start = overlay.contentView.bounds.origin;
        const NSPoint at = [overlay convertPoint:NSMakePoint(100, 100)
                                          toView:nil];
        for (int step = 0; step < 4; ++step) {
            CGEventRef wheel = CGEventCreateScrollWheelEvent(
                nullptr, kCGScrollEventUnitPixel, 1, -30);
            CGEventSetLocation(
                wheel, NSPointToCGPoint([pdf.window convertPointToScreen:at]));
            [overlay scrollWheel:[NSEvent eventWithCGEvent:wheel]];
            CFRelease(wheel);
            QCoreApplication::processEvents();
        }
        QTRY_VERIFY(!NSEqualPoints(start, overlay.contentView.bounds.origin));
        QTRY_VERIFY_WITH_TIMEOUT(!previewSurface(pdf).hidden, 2000);
        QTRY_VERIFY_WITH_TIMEOUT(
            ([&] {
                for (CALayer *layer in previewSurface(pdf).layer.sublayers)
                    if (layer.contents) return true;
                return false;
            })(),
            3000);
        QTest::qWait(200); // PreviewIdle; stopping never starts a handoff.
        QVERIFY(NSEqualPoints(frozen, clip.bounds.origin));
        // The clip can keep nudging while AppKit finishes the scroll; wait for
        // the preview and the logical offset to settle before measuring.
        NSPoint settled = overlay.contentView.bounds.origin;
        for (int stable = 0; stable < 3;) {
            QTest::qWait(40);
            const NSPoint now = overlay.contentView.bounds.origin;
            stable = NSEqualPoints(now, settled) ? stable + 1 : 0;
            settled = now;
        }
        const int scrolled = markerRow(snapshot(host));
        QVERIFY(scrolled >= 0);
        QVERIFY(std::abs(scrolled - resting) > 100);

        // The resize preview composes the page position implied by the
        // reader's anchor. AppKit also nudges the hidden overlay while it
        // flashes scroller knobs, so compare against the captured state
        // rather than against a second window capture.
        const NSSize initialFrame = pdf.frame.size;
        const double scale = pdf.window.backingScaleFactor;
        [pdf viewWillStartLiveResize];
        window.resize(880, 640);
        QVERIFY(NSEqualSizes(pdf.frame.size, initialFrame));
        const auto anchor = view->captureState().anchor;
        QCOMPARE(anchor.page, 0);
        // The green band starts 288 points below the crop-box top.
        const double expected = (288.0 - anchor.position.y() * 800.0) * scale;
        for (const int height : {760, finalHeight}) {
            window.resize(880, height);
            QVERIFY(NSEqualSizes(pdf.frame.size, initialFrame));
            // AppKit can nudge the hidden overlay while it flashes scroller
            // knobs, so allow one knob-flash step of slack.
            const auto live = view->captureState().anchor;
            QCOMPARE(live.page, 0);
            const double want = (288.0 - live.position.y() * 800.0) * scale;
            const int row = markerRow(snapshot(host));
            QVERIFY2(std::abs(row - want) <= 20,
                     qPrintable(QString("Marker %1 expected %2 at height %3")
                                    .arg(row)
                                    .arg(want)
                                    .arg(height)));
            QVERIFY2(std::abs(row - expected) <= 20,
                     qPrintable(QString("Marker %1 drifted from %2")
                                    .arg(row)
                                    .arg(expected)));
            QVERIFY(std::abs(row - scrolled) <= 24);
        }
        const auto handoff = view->captureState().anchor;
        NSView *cover = host.subviews.lastObject;
        [pdf viewDidEndLiveResize];
        // The cover can be released immediately when cached rasters satisfy
        // the new layout; otherwise it must cover the asynchronous render.
        QVERIFY(NSEqualSizes(pdf.frame.size, host.bounds.size));
        QCOMPARE(view->captureState().anchor.page, anchor.page);
        QVERIFY(std::abs(view->captureState().anchor.position.y() -
                         handoff.position.y()) < .002);
        QVERIFY(std::abs(markerRow(snapshot(host)) -
                         (288.0 - handoff.position.y() * 800.0) * scale) <= 3);
        QTRY_VERIFY_WITH_TIMEOUT(cover.superview == nil, 5000);
    }
    void zoomedCropsStaySharp() {
        // A whole page at high zoom cannot fit the raster budget, so previews
        // refine the reading area with a device-resolution crop. It has to sit
        // at the reading position and be drawn 1:1, not stretched.
        const auto drawing = "0.1 0.8 0.1 rg 0 500 600 12 re f\n";
        QString error;
        auto revision =
            preparePdfDocumentBytes(fixture(false, 6, drawing), 1, error);
        QVERIFY2(revision, qPrintable(error));
        QWidget window;
        window.resize(880, 700);
        auto view = createPdfView();
        auto *layout = new QVBoxLayout(&window);
        layout->addWidget(view.get());
        QVERIFY(view->attachRevision(revision, error));
        window.show();
        QTRY_VERIFY(view->isReady());
        QSignalSpy changed(view.get(), &PdfView::stateChanged);
        view->restoreState(
            {{0, {0, .3}}, {ZoomMode::Manual, 6.0}, AppearanceMode::Normal});
        QTRY_VERIFY(!changed.isEmpty());
        auto *pdf = native(view.get());
        QVERIFY(pdf);
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
        NSView *host = pdf.superview;
        NSScrollView *overlay = scrollSurface(pdf);
        QVERIFY(overlay);
        PreviewHost *surface = previewSurface(pdf);
        const double backing = pdf.window.backingScaleFactor;

        // Scroll a little so previews take over from PDFKit's own sharp tiles.
        const NSPoint at = [overlay convertPoint:NSMakePoint(100, 100)
                                          toView:nil];
        CGEventRef wheel = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -40);
        CGEventSetLocation(
            wheel, NSPointToCGPoint([pdf.window convertPointToScreen:at]));
        [overlay scrollWheel:[NSEvent eventWithCGEvent:wheel]];
        CFRelease(wheel);
        QCoreApplication::processEvents();
        QTRY_VERIFY_WITH_TIMEOUT(!surface.hidden, 2000);
        QTRY_VERIFY_WITH_TIMEOUT(sliceLayers(surface).count > 0, 3000);
        QTest::qWait(200);
        QVERIFY(!surface.hidden);

        const NSArray<CALayer *> *slices = sliceLayers(surface);
        QVERIFY(slices.count > 0);
        const CGRect viewport =
            CGRectMake(0, 0, NSWidth(host.bounds), NSHeight(host.bounds));
        bool coversViewport = false;
        for (CALayer *slice in slices) {
            // 1:1 with the frame, so bilinear placement cannot soften it.
            QVERIFY2(std::abs(double(bitmapExtent(slice.contents, true)) -
                              NSWidth(slice.frame) * backing) <= 2,
                     qPrintable(QString("crop width %1 vs frame %2")
                                    .arg(bitmapExtent(slice.contents, true))
                                    .arg(NSWidth(slice.frame) * backing)));
            QVERIFY2(std::abs(double(bitmapExtent(slice.contents, false)) -
                              NSHeight(slice.frame) * backing) <= 2,
                     qPrintable(QString("crop height %1 vs frame %2")
                                    .arg(bitmapExtent(slice.contents, false))
                                    .arg(NSHeight(slice.frame) * backing)));
            const CGPoint middle = CGPointMake(CGRectGetMidX(slice.frame),
                                               CGRectGetMidY(slice.frame));
            if (CGRectContainsPoint(viewport, middle)) coversViewport = true;
        }
        QVERIFY(coversViewport);
        // Tiles are page anchored: none may spill into the gap between pages,
        // which is what a tile placed with a stale scroll offset looks like.
        bool foundPage = false;
        CGFloat pageTop = 0, pageBottom = 0;
        for (CALayer *layer in surface.layer.sublayers)
            if (![layer.name hasPrefix:@"T:"]) {
                pageTop = NSMinY(layer.frame);
                pageBottom = NSMaxY(layer.frame);
                foundPage = true;
            }
        QVERIFY2(foundPage, "no page layer found");
        for (CALayer *tile in slices)
            QVERIFY2(NSMinY(tile.frame) >= pageTop - 1 &&
                         NSMaxY(tile.frame) <= pageBottom + 1,
                     qPrintable(QString("tile at %1..%2 outside page %3..%4")
                                    .arg(NSMinY(tile.frame))
                                    .arg(NSMaxY(tile.frame))
                                    .arg(pageTop)
                                    .arg(pageBottom)));

        // The page raster underneath is still the bounded one.
        bool stretched = false;
        for (CALayer *layer in surface.layer.sublayers)
            if (layer.contents &&
                [layer.contentsGravity isEqual:kCAGravityResize])
                stretched = true;
        QVERIFY(stretched);

        // Position and edge sharpness of a known band.
        auto markerRow = [](const QImage &image) {
            const int x = image.width() / 2;
            for (int y = 0; y < image.height(); ++y) {
                const QRgb color = image.pixel(x, y);
                if (qGreen(color) - qRed(color) > 80 &&
                    qGreen(color) - qBlue(color) > 80)
                    return y;
            }
            return -1;
        };
        const QImage image = snapshot(host);
        QVERIFY(!image.isNull());
        const auto anchor = view->captureState().anchor;
        QCOMPARE(anchor.page, 0);
        const double expected =
            (288.0 - anchor.position.y() * 800.0) * 6.0 * backing;
        const int row = markerRow(image);
        QVERIFY2(row >= 0, "band is not on screen");
        QVERIFY2(std::abs(row - expected) <= 3,
                 qPrintable(
                     QString("Band at %1 expected %2").arg(row).arg(expected)));
        // A stretched crop smears the band edge over several rows.
        const int x = image.width() / 2;
        int soft = 0;
        for (int y = std::max(0, row - 8); y < std::min(image.height(), row);
             ++y) {
            const QRgb color = image.pixel(x, y);
            if (qRed(color) < 200 && qGreen(color) > 120) ++soft;
        }
        QVERIFY2(soft <= 2,
                 qPrintable(QString("Edge smeared over %1 rows").arg(soft)));
    }
    void browseCursorAfterFill() {
        QTemporaryDir temp;
        const auto path = temp.filePath("cursor-fill.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture(false, 6));
        file.close();
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        auto *window = application_->windowFor(tab);
        window->resize(880, 700);
        activateNativeWindow(window);
        QTRY_VERIFY(tab->view()->isReady());
        auto *pdf = native(tab->view());
        tab->view()->setPointerTool(PointerTool::Browse);
        tab->view()->restoreState(
            {{0, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
        QTRY_VERIFY(previewSurface(pdf).hidden);

        const QPoint savedCursor = QCursor::pos();
        auto restoreCursor = qScopeGuard([&] { QCursor::setPos(savedCursor); });
        auto sendMouse = [&](NSEventType type, NSPoint pagePoint) {
            PDFPage *page = [pdf.document pageAtIndex:0];
            const NSPoint point = [pdf convertPoint:[pdf convertPoint:pagePoint
                                                             fromPage:page]
                                             toView:nil];
            const NSPoint screen = [pdf.window convertPointToScreen:point];
            QCursor::setPos(
                qRound(screen.x),
                qRound(NSMaxY(NSScreen.screens.firstObject.frame) - screen.y));
            [NSApp
                sendEvent:[NSEvent mouseEventWithType:type
                                             location:point
                                        modifierFlags:0
                                            timestamp:NSProcessInfo.processInfo
                                                          .systemUptime
                                         windowNumber:pdf.window.windowNumber
                                              context:nil
                                          eventNumber:1
                                           clickCount:1
                                             pressure:1]];
            // Check the settled cursor: a direct set can flash the right hand
            // before AppKit replaces it when cursor rectangles are disabled.
            QTest::qWait(100);
        };
        // Exercise the native menu resize action in both directions. The
        // application shell matters: a bare adapter window does not reproduce
        // the disabled cursor rectangles left after the live resize handoff.
        for (int cycle = 0; cycle < 2; ++cycle) {
            const NSRect before = pdf.window.frame;
            [pdf.window performZoom:nil];
            QTRY_VERIFY(!NSEqualRects(before, pdf.window.frame));
            QTRY_VERIFY(!pdf.window.inLiveResize);
            QTRY_VERIFY(pdf.window.areCursorRectsEnabled);
            sendMouse(NSEventTypeMouseMoved, NSMakePoint(450, 700));
            QVERIFY(NSCursor.currentCursor == NSCursor.openHandCursor);
            sendMouse(NSEventTypeLeftMouseDown, NSMakePoint(450, 700));
            QVERIFY(NSCursor.currentCursor == NSCursor.closedHandCursor);
            sendMouse(NSEventTypeLeftMouseUp, NSMakePoint(450, 700));
            QVERIFY(NSCursor.currentCursor == NSCursor.openHandCursor);
            sendMouse(NSEventTypeMouseMoved, NSMakePoint(100, 625));
            QVERIFY(NSCursor.currentCursor == NSCursor.pointingHandCursor);
        }
        tab->view()->setPointerTool(PointerTool::SelectText);
        PDFPage *page = [pdf.document pageAtIndex:0];
        const NSRect letter = [page characterBoundsAtIndex:0];
        sendMouse(NSEventTypeMouseMoved,
                  NSMakePoint(NSMidX(letter), NSMidY(letter)));
        QVERIFY(NSCursor.currentCursor == NSCursor.IBeamCursor);
    }
    void browseLinkCursor() {
        // Browse hovers with an open hand, a pointing hand over a link, and
        // grabs the page only while panning. Form fields are not links.
        QString error;
        auto revision = preparePdfDocumentBytes(fixture(false, 6), 1, error);
        QVERIFY2(revision, qPrintable(error));
        QWidget window;
        window.resize(880, 700);
        auto view = createPdfView();
        auto *layout = new QVBoxLayout(&window);
        layout->addWidget(view.get());
        QVERIFY(view->attachRevision(revision, error));
        window.show();
        QTRY_VERIFY(view->isReady());
        view->restoreState(
            {{0, {0.1, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
        auto *pdf = native(view.get());
        QVERIFY(pdf);
        QVERIFY(pdf.window.acceptsMouseMovedEvents);
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 3000);
        activateNativeWindow(&window);
        view->setPointerTool(PointerTool::Browse);

        PDFPage *page = [pdf.document pageAtIndex:0];
        auto hoverPoint = [&](NSPoint pagePoint) {
            return [pdf convertPoint:[pdf convertPoint:pagePoint fromPage:page]
                              toView:nil];
        };
        auto mouseEvent = [&](NSEventType type, NSPoint point) {
            return [NSEvent
                mouseEventWithType:type
                          location:point
                     modifierFlags:0
                         timestamp:NSProcessInfo.processInfo.systemUptime
                      windowNumber:pdf.window.windowNumber
                           context:nil
                       eventNumber:1
                        clickCount:1
                          pressure:1];
        };
        // Keep the physical pointer on the event location: the cursor is
        // re-tested from it, because PDFKit's own hit test describes the frozen
        // viewport rather than the preview drawn over it.
        auto sendMouse = [&](NSEventType type, NSPoint point) {
            const NSPoint screen = [pdf.window convertPointToScreen:point];
            QCursor::setPos(
                qRound(screen.x),
                qRound(NSMaxY(NSScreen.screens.firstObject.frame) - screen.y));
            QTest::qWait(20);
            [pdf.window sendEvent:mouseEvent(type, point)];
        };
        // Synthetic mouse events are routed through the tracking view, so put
        // the physical pointer inside the pane first, and restore it on exit.
        const NSPoint paneCenter =
            [pdf convertPoint:NSMakePoint(NSMidX(pdf.visibleRect),
                                          NSMidY(pdf.visibleRect))
                       toView:nil];
        const QPoint savedCursor = QCursor::pos();
        auto restoreCursor = qScopeGuard([&] { QCursor::setPos(savedCursor); });
        const NSPoint centerScreen =
            [pdf.window convertPointToScreen:paneCenter];
        QCursor::setPos(qRound(centerScreen.x),
                        qRound(NSMaxY(NSScreen.screens.firstObject.frame) -
                               centerScreen.y));
        QTest::qWait(50);

        // /Dest link, then the read-only form widget, then bare paper.
        const NSPoint link = hoverPoint(NSMakePoint(100, 625));
        sendMouse(NSEventTypeMouseMoved, link);
        QVERIFY2(NSCursor.currentCursor == NSCursor.pointingHandCursor,
                 "a link must show the pointing hand");
        sendMouse(NSEventTypeMouseMoved, hoverPoint(NSMakePoint(100, 525)));
        QVERIFY2(NSCursor.currentCursor == NSCursor.openHandCursor,
                 "a form field must not show the pointing hand");
        sendMouse(NSEventTypeMouseMoved, hoverPoint(NSMakePoint(450, 300)));
        QVERIFY2(NSCursor.currentCursor == NSCursor.openHandCursor,
                 "bare paper must not show the pointing hand");

        // A delayed preview handoff must not reclaim the cursor after leaving
        // the PDF pane, even if the last delivered move was over a link.
        const NSRect frame = pdf.window.frame;
        QCursor::setPos(qRound(NSMidX(frame)),
                        qRound(NSMaxY(NSScreen.screens.firstObject.frame) -
                               NSMaxY(frame) + 10));
        QTest::qWait(30);
        [NSCursor.arrowCursor set];
        [pdf refreshHoverArea];
        QVERIFY2(NSCursor.currentCursor == NSCursor.arrowCursor,
                 "a viewport refresh outside the pane must preserve the arrow");
        sendMouse(NSEventTypeMouseMoved, link);
        QVERIFY(NSCursor.currentCursor == NSCursor.pointingHandCursor);

        // No intermediate mouse-move is required to retest the release point.
        const NSPoint paper = hoverPoint(NSMakePoint(450, 300));
        sendMouse(NSEventTypeLeftMouseDown, paper);
        sendMouse(NSEventTypeLeftMouseUp, paper);
        QVERIFY2(NSCursor.currentCursor == NSCursor.openHandCursor,
                 "releasing on paper must clear a stale link cursor");

        // Pressing anywhere in Browse mode grabs the page.
        sendMouse(NSEventTypeMouseMoved, link);
        sendMouse(NSEventTypeLeftMouseDown, link);
        QVERIFY2(NSCursor.currentCursor == NSCursor.closedHandCursor,
                 "a pan press on a link must grab the page");
        sendMouse(NSEventTypeLeftMouseUp, link);
        QVERIFY2(NSCursor.currentCursor == NSCursor.pointingHandCursor,
                 "the link must reopen the finger after the press");

        // Hovering straight after a scroll, with previews still on screen, is
        // the everyday case: the native viewport is frozen elsewhere and the
        // link is where the preview draws it.
        for (int i = 0; i < 3; ++i) {
            CGEventRef step = CGEventCreateScrollWheelEvent(
                nullptr, kCGScrollEventUnitPixel, 1, -40);
            CGEventSetLocation(step, NSPointToCGPoint([pdf.window
                                         convertPointToScreen:paneCenter]));
            [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:step]];
            CFRelease(step);
            QTest::qWait(15);
        }
        QTest::qWait(300);
        QVERIFY(!previewSurface(pdf).hidden);
        // The link has travelled up with the page, so the old position must
        // lose the finger and wherever the page draws it must gain one.
        sendMouse(NSEventTypeMouseMoved, link);
        QVERIFY2(NSCursor.currentCursor == NSCursor.openHandCursor,
                 "the finger must follow the page, not stay behind");
        auto sweepLink = [&]() -> int {
            for (int y = 20; y <= 650; y += 10) {
                sendMouse(NSEventTypeMouseMoved, NSMakePoint(link.x, y));
                if (NSCursor.currentCursor == NSCursor.pointingHandCursor)
                    return y;
            }
            return -1;
        };
        const int beforePan = sweepLink();
        QVERIFY2(beforePan >= 0,
                 "a link must show the pointing hand while previews are up, "
                 "without touching the page first");

        // A Browse pan moves the page under the pointer by the drag distance,
        // so the link region has to travel with it.
        NSClipView *clip = scrollSurface(pdf).contentView;
        const NSRect bounds = clip.bounds;
        const NSPoint from =
            [clip convertPoint:NSMakePoint(NSMidX(bounds), NSMidY(bounds))
                        toView:nil];
        const NSPoint to = NSMakePoint(from.x, from.y - 60);
        sendMouse(NSEventTypeLeftMouseDown, from);
        sendMouse(NSEventTypeLeftMouseDragged, to);
        sendMouse(NSEventTypeLeftMouseUp, to);
        QVERIFY(!previewSurface(pdf).hidden);
        const int afterPan = sweepLink();
        QVERIFY2(afterPan >= 0, "the link must keep its finger after a pan");
        // The page follows the hand: dragging down in window coordinates
        // moves the visible link down by the same distance.
        QVERIFY2(std::abs((afterPan - beforePan) + 60) <= 2,
                 qPrintable(QString("Link region moved %1 points for a 60 "
                                    "point pan")
                                .arg(afterPan - beforePan)));

        view->focusDocument();
        sendKey(pdf, @"\uF701", @"\uF701", 125, 0);
        const int afterKey = sweepLink();
        QVERIFY2(afterKey >= 0 && std::abs(afterKey - afterPan - 40) <= 2,
                 "Down must move the visible link and its hover region up 40 "
                 "points");

        // A wheel scroll moves the page under a stationary pointer too.
        const auto anchorBefore = view->captureState().anchor;
        CGEventRef wheel = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -600);
        CGEventSetLocation(
            wheel, NSPointToCGPoint([pdf.window convertPointToScreen:link]));
        [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:wheel]];
        CFRelease(wheel);
        QTRY_VERIFY_WITH_TIMEOUT(
            std::abs(view->captureState().anchor.position.y() -
                     anchorBefore.position.y()) > .1,
            3000);
        QTRY_VERIFY_WITH_TIMEOUT(
            NSCursor.currentCursor == NSCursor.openHandCursor, 3000);
    }
    void browseLinkCursorZoomed() {
        // Zoomed in, the page is wider than the pane, so the link lives at the
        // far edge and only a horizontal pan brings it into view. Its hit area
        // has to travel with the page.
        QString error;
        auto revision = preparePdfDocumentBytes(fixture(false, 6), 1, error);
        QVERIFY2(revision, qPrintable(error));
        QWidget window;
        window.resize(880, 700);
        auto view = createPdfView();
        auto *layout = new QVBoxLayout(&window);
        layout->addWidget(view.get());
        QVERIFY(view->attachRevision(revision, error));
        window.show();
        QTRY_VERIFY(view->isReady());
        view->restoreState(
            {{0, {0, .1}}, {ZoomMode::Manual, 3}, AppearanceMode::Normal});
        auto *pdf = native(view.get());
        QVERIFY(pdf);
        QTRY_VERIFY(std::abs(pdf.scaleFactor - 3) < .01);
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 3000);
        activateNativeWindow(&window);
        view->setPointerTool(PointerTool::Browse);

        auto mouseEvent = [&](NSEventType type, NSPoint point) {
            return [NSEvent
                mouseEventWithType:type
                          location:point
                     modifierFlags:0
                         timestamp:NSProcessInfo.processInfo.systemUptime
                      windowNumber:pdf.window.windowNumber
                           context:nil
                       eventNumber:1
                        clickCount:1
                          pressure:1];
        };
        const QPoint savedCursor = QCursor::pos();
        auto restoreCursor = qScopeGuard([&] { QCursor::setPos(savedCursor); });
        auto sendMouse = [&](NSEventType type, NSPoint point) {
            const NSPoint screen = [pdf.window convertPointToScreen:point];
            QCursor::setPos(
                qRound(screen.x),
                qRound(NSMaxY(NSScreen.screens.firstObject.frame) - screen.y));
            QTest::qWait(20);
            [pdf.window sendEvent:mouseEvent(type, point)];
        };
        auto isFinger = [&] {
            return NSCursor.currentCursor == NSCursor.pointingHandCursor;
        };
        // The link sits near the left edge of the zoomed page, a quarter of the
        // way down it.
        int linkY = -1, linkX = -1;
        for (int y = 40; y < 620 && linkY < 0; y += 10) {
            sendMouse(NSEventTypeMouseMoved, NSMakePoint(200, y));
            if (isFinger()) linkY = y;
        }
        QVERIFY2(linkY >= 0, "the link must be hoverable at this zoom");
        for (int x = 20; x < 820; x += 10) {
            sendMouse(NSEventTypeMouseMoved, NSMakePoint(x, linkY));
            if (isFinger()) {
                linkX = x;
                break;
            }
        }
        QVERIFY2(linkX >= 0, "the link must span horizontally");

        // Drag left by 120 points: the page follows the pointer, so the link
        // moves left by the same amount.
        const NSPoint from = NSMakePoint(500, linkY);
        const NSPoint to = NSMakePoint(380, linkY);
        sendMouse(NSEventTypeLeftMouseDown, from);
        sendMouse(NSEventTypeLeftMouseDragged, to);
        sendMouse(NSEventTypeLeftMouseUp, to);
        QVERIFY(!previewSurface(pdf).hidden);
        int pannedX = -1;
        for (int x = 20; x < 820; x += 10) {
            sendMouse(NSEventTypeMouseMoved, NSMakePoint(x, linkY));
            if (isFinger()) {
                pannedX = x;
                break;
            }
        }
        QVERIFY2(pannedX >= 0, "the link must keep its finger after a pan");
        QVERIFY2(std::abs((linkX - pannedX) - 120) <= 2,
                 qPrintable(QString("Link region moved %1 points for a 120 "
                                    "point horizontal pan")
                                .arg(linkX - pannedX)));
    }
    void browsePanAfterZoom() {
        // Panning must follow the pointer from the first event, even at a zoom
        // where every page needs a sharp crop. Crops are snapped in page space,
        // so a short pan reuses one instead of rendering per event.
        QString error;
        auto revision = preparePdfDocumentBytes(fixture(false, 6), 1, error);
        QVERIFY2(revision, qPrintable(error));
        QWidget window;
        window.resize(880, 700);
        auto view = createPdfView();
        auto *layout = new QVBoxLayout(&window);
        layout->addWidget(view.get());
        QVERIFY(view->attachRevision(revision, error));
        window.show();
        QTRY_VERIFY(view->isReady());
        view->restoreState(
            {{0, {0, .3}}, {ZoomMode::Manual, 6.0}, AppearanceMode::Normal});
        auto *pdf = native(view.get());
        QVERIFY(pdf);
        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 3000);
        NSScrollView *overlay = scrollSurface(pdf);
        QVERIFY(overlay);
        PreviewHost *surface = previewSurface(pdf);
        activateNativeWindow(&window);
        const NSPoint at = [overlay convertPoint:NSMakePoint(100, 100)
                                          toView:nil];
        CGEventRef wheel = CGEventCreateScrollWheelEvent(
            nullptr, kCGScrollEventUnitPixel, 1, -40);
        CGEventSetLocation(
            wheel, NSPointToCGPoint([pdf.window convertPointToScreen:at]));
        [overlay scrollWheel:[NSEvent eventWithCGEvent:wheel]];
        CFRelease(wheel);
        QTRY_VERIFY_WITH_TIMEOUT(!surface.hidden, 3000);
        QTest::qWait(200);

        view->setPointerTool(PointerTool::Browse);
        // An open hand while hovering; the grabbing hand only for the pan.
        QVERIFY2([pdf browseCursor] == NSCursor.openHandCursor,
                 "Browse must hover with an open hand");
        NSClipView *clip = overlay.contentView;
        const NSRect before = clip.bounds;
        const NSPoint start =
            [clip convertPoint:NSMakePoint(NSMidX(before), NSMidY(before))
                        toView:nil];
        auto mouseEvent = [&](NSEventType type, NSPoint point) {
            return [NSEvent
                mouseEventWithType:type
                          location:point
                     modifierFlags:0
                         timestamp:NSProcessInfo.processInfo.systemUptime
                      windowNumber:pdf.window.windowNumber
                           context:nil
                       eventNumber:1
                        clickCount:1
                          pressure:1];
        };
        const QPoint savedCursor = QCursor::pos();
        auto restoreCursor = qScopeGuard([&] { QCursor::setPos(savedCursor); });
        const NSPoint screenPoint = [pdf.window convertPointToScreen:start];
        QCursor::setPos(
            qRound(screenPoint.x),
            qRound(NSMaxY(NSScreen.screens.firstObject.frame) - screenPoint.y));
        QTest::qWait(50);
        [pdf.window sendEvent:mouseEvent(NSEventTypeMouseMoved, start)];
        const auto anchorBefore = view->captureState().anchor;
        const NSUInteger cropsBefore = surface.renderedCrops;
        [pdf.window sendEvent:mouseEvent(NSEventTypeLeftMouseDown, start)];
        QVERIFY2([pdf browseCursor] == NSCursor.closedHandCursor,
                 "a pan press must grab the page");

        // Eight steps of 20 points: less than two crop cells of travel.
        for (int i = 1; i <= 8; ++i) {
            const NSPoint to = NSMakePoint(start.x, start.y - 20 * i);
            [pdf.window sendEvent:mouseEvent(NSEventTypeLeftMouseDragged, to)];
            const double moved =
                byRound(clip.bounds.origin.y - (before.origin.y - 20 * i));
            QVERIFY2(
                moved <= 1,
                qPrintable(
                    QString("Drag %1 lagged by %2 points").arg(i).arg(moved)));
            QVERIFY2(!surface.hidden,
                     qPrintable(
                         QString("Drag %1 fell back to a demand sync").arg(i)));
            QTest::qWait(16);
        }
        [pdf.window
            sendEvent:mouseEvent(NSEventTypeLeftMouseUp,
                                 NSMakePoint(start.x, start.y - 8 * 20))];
        QVERIFY2([pdf browseCursor] == NSCursor.openHandCursor,
                 "releasing the pan must reopen the hand");
        const double panned = byRound(before.origin.y - clip.bounds.origin.y);
        QCOMPARE(panned, 160.0);
        const NSUInteger crops = surface.renderedCrops - cropsBefore;
        QVERIFY2(crops <= 2,
                 qPrintable(
                     QString("%1 crops rendered for a 160pt pan").arg(crops)));
        // The logical offset followed the pan, so the handoff agrees: 160
        // points of travel is 160 / 4800 of the page at this zoom.
        const auto anchorAfter = view->captureState().anchor;
        QCOMPARE(anchorAfter.page, anchorBefore.page);
        QVERIFY2(
            std::abs((anchorBefore.position.y() - anchorAfter.position.y()) -
                     160.0 / 4800.0) < .002,
            qPrintable(QString("anchor moved %1")
                           .arg(anchorBefore.position.y() -
                                anchorAfter.position.y())));
    }
    void aboutDialog() {
        const auto originalVersion = QApplication::applicationVersion();
        const auto restoreVersion = qScopeGuard(
            [&] { QApplication::setApplicationVersion(originalVersion); });
        QApplication::setApplicationVersion("v-test");

        auto verifyAbout = [] {
            auto *appMenu = NSApp.mainMenu.itemArray.firstObject.submenu;
            NSMenuItem *about = nil;
            for (NSMenuItem *item in appMenu.itemArray) {
                if ([item.title hasPrefix:@"About "] && !item.hidden) {
                    about = item;
                    break;
                }
            }
            QVERIFY(about);
            [appMenu update];
            QVERIFY2(about.enabled, about.title.UTF8String);
            QVERIFY([NSApp sendAction:about.action to:about.target from:about]);
            QTRY_VERIFY(
                qobject_cast<QMessageBox *>(QApplication::activeModalWidget()));
            QPointer dialog(
                qobject_cast<QMessageBox *>(QApplication::activeModalWidget()));
            QVERIFY(dialog->text().startsWith("Version v-test"));
            dialog->close();
            QTRY_VERIFY(dialog.isNull());
        };
        QPointer window(application_->createWindow());
        activateNativeWindow(window);
        verifyAbout();
        window->close();
        QTRY_VERIFY(window.isNull());
        QCoreApplication::processEvents();
        verifyAbout();
    }
    void nativeMenuActivation() {
        QTemporaryDir temp;
        const auto path = temp.filePath("menus.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture());
        file.close();
        auto *first = application_->openFile(path);
        auto *firstWindow = application_->windowFor(first);
        auto *secondWindow = application_->createWindow();
        QVERIFY(application_->transferTab(application_->duplicateTab(first),
                                          secondWindow));
        auto *second = secondWindow->activeTab();
        QTRY_VERIFY(first->view()->isReady());
        QTRY_VERIFY(second->view()->isReady());
        for (int cycle = 0; cycle < 8; ++cycle) {
            for (auto *tab : {first, second}) {
                auto *window = application_->windowFor(tab);
                activateNativeWindow(window);
                tab->view()->focusDocument();
                QTRY_COMPARE(QGuiApplication::focusWindow(),
                             window->windowHandle());
                for (NSString *title in
                     @[ @"File", @"Edit", @"View", @"Go", @"Window" ]) {
                    QTRY_VERIFY([NSApp.mainMenu itemWithTitle:title] != nil);
                    QVERIFY(![NSApp.mainMenu itemWithTitle:title].hidden);
                }
                QTRY_VERIFY(NSApp.windowsMenu ==
                            [NSApp.mainMenu itemWithTitle:@"Window"].submenu);
                for (auto *listedTab : {first, second}) {
                    NSWindow *listedWindow = native(listedTab->view()).window;
                    const auto index = [NSApp.windowsMenu
                        indexOfItemWithTarget:listedWindow
                                    andAction:@selector(makeKeyAndOrderFront:)];
                    QVERIFY(index >= 0);
                }
                tab->focusOutlineSearch();
                QTest::qWait(10);
                QVERIFY(![NSApp.mainMenu itemWithTitle:@"View"].hidden);
            }
        }
        // Native menu shortcuts must act on the active reader, not another
        // window.
        activateNativeWindow(firstWindow);
        first->view()->focusDocument();
        sendKey(native(first->view()), @"D", @"d", 2,
                NSEventModifierFlagCommand | NSEventModifierFlagShift);
        QTRY_COMPARE(firstWindow->tabs().size(), 2);
        QCOMPARE(secondWindow->tabs().size(), 1);
        for (auto *widget : firstWindow->findChildren<QWidget *>())
            if (qobject_cast<QTabBar *>(widget) ||
                qobject_cast<QToolButton *>(widget) ||
                qobject_cast<QTreeView *>(widget) ||
                qobject_cast<QLineEdit *>(widget))
                QVERIFY(widget->font().pointSizeF() >= NSFont.systemFontSize);
        firstWindow->close();
        QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
        activateNativeWindow(secondWindow);
        second->view()->focusDocument();
        QTRY_VERIFY([NSApp.mainMenu itemWithTitle:@"View"] != nil);
        QVERIFY(![NSApp.mainMenu itemWithTitle:@"View"].hidden);

        NSView *view = native(second->view());
        NSWindow *reader = view.window;
        NSMenu *menu = [NSApp.mainMenu itemWithTitle:@"Window"].submenu;
        QVERIFY(menu && NSApp.windowsMenu == menu);
        __block bool hasTilingCommands = false;
        __block bool hasTabCommands = false;
        auto *inspectMenu = [NSTimer
            timerWithTimeInterval:0.15
                          repeats:NO
                            block:^(NSTimer *) {
                              auto *tiling =
                                  [menu itemWithTitle:@"Move & Resize"];
                              hasTilingCommands =
                                  tiling && !tiling.hidden &&
                                  tiling.submenu.numberOfItems > 0;
                              hasTabCommands =
                                  [menu itemWithTitle:@"Select Next Tab"] !=
                                  nil;
                              [menu cancelTracking];
                            }];
        [NSRunLoop.currentRunLoop addTimer:inspectMenu
                                   forMode:NSRunLoopCommonModes];
        [menu popUpMenuPositioningItem:nil
                            atLocation:NSMakePoint(20, 20)
                                inView:view];
        QVERIFY(hasTilingCommands);
        QVERIFY(hasTabCommands);

        sendKey(native(second->view()), @"m", @"m", 46,
                NSEventModifierFlagCommand);
        QTRY_VERIFY(reader.miniaturized);
        NSMenu *restoreMenu = [NSApp.mainMenu itemWithTitle:@"Window"].submenu;
        QVERIFY(restoreMenu && NSApp.windowsMenu == restoreMenu);
        const auto restoreIndex = [restoreMenu
            indexOfItemWithTarget:reader
                        andAction:@selector(makeKeyAndOrderFront:)];
        QVERIFY(restoreIndex >= 0);
        [restoreMenu performActionForItemAtIndex:restoreIndex];
        QTRY_VERIFY(!reader.miniaturized);
    }
    void scrollingPixels() {
        auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty())
            QSKIP("Set MYPDFVIEWER_TEST_PDF for temporal rendering checks");
        auto *tab = application_->openFile(path);
        auto *window = application_->windowFor(tab);
        QTRY_VERIFY(tab->view()->isReady());
        activateNativeWindow(window);
        const int startPage = std::min(7296, tab->view()->pageCount() - 12);
        QVERIFY(startPage >= 0);
        bool degraded = false;
        for (int run = 0; run < 12; ++run) {
            const auto mode =
                run < 6 ? AppearanceMode::Normal : AppearanceMode::Inverted;
            tab->setAppearance(mode);
            auto *pdf = native(tab->view());
            const int page = startPage + run;
            QVERIFY(tab->navigate(
                {{page, {0, .4}}, ZoomState{ZoomMode::Manual, 1.35}}));
            NSClipView *clip = pdf.documentView.enclosingScrollView.contentView;
            QSignalSpy stateChanges(tab->view(), &PdfView::stateChanged);
            auto *scrollChanges = &stateChanges;
            double __block scrolledAt = 0;
            QString error;
            auto captured = captureScroll(
                pdf, 1, pdf.window.backingScaleFactor,
                ^(int) {
                  scrollChanges->clear();
                  scrolledAt = CMTimeGetSeconds(
                      CMClockGetTime(CMClockGetHostTimeClock()));
                  NSPoint origin = clip.bounds.origin;
                  origin.y -= 850;
                  [clip scrollToPoint:origin];
                },
                error);
            QVERIFY2(captured, qPrintable(error));
            QVERIFY2(!stateChanges.isEmpty(),
                     "Scrolling must still update the reader UI");
            std::lock_guard lock(captured->mutex);
            const auto &frames = captured->frames;
            QVERIFY(frames.size() >= 2);
            const QImage before =
                frames.front().convertToFormat(QImage::Format_RGB32);
            const QImage after =
                frames.back().convertToFormat(QImage::Format_RGB32);
            auto distance = [](const QImage &a, const QImage &b) {
                double sum = 0;
                for (int y = 0; y < a.height(); ++y)
                    for (int x = 0; x < a.width(); ++x)
                        sum += std::abs(qGray(a.pixel(x, y)) -
                                        qGray(b.pixel(x, y)));
                return sum / (a.width() * a.height());
            };
            QVERIFY2(distance(before, after) > 1,
                     "Capture must include the scroll transition");
            double intermediateError = 0;
            for (size_t index = 0; index < frames.size(); ++index) {
                const auto &frame = frames[index];
                const auto image = frame.convertToFormat(QImage::Format_RGB32);
                QCOMPARE(image.size(), after.size());
                const double fromBefore = distance(image, before);
                const double fromAfter = distance(image, after);
                const double error = std::min(fromBefore, fromAfter);
                intermediateError = std::max(intermediateError, error);
                if (error >= 1)
                    qInfo() << "Degraded frame/time/before/after" << index
                            << captured->times[index] - scrolledAt << fromBefore
                            << fromAfter;
            }
            qInfo() << "Scroll run/mode/frames/intermediate error" << run
                    << (mode == AppearanceMode::Normal ? "Normal" : "Inverted")
                    << frames.size() << intermediateError;
            const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
            if (!output.isEmpty()) {
                QDir().mkpath(output);
                for (size_t i = 0; i < frames.size(); ++i)
                    frames[i].save(QString("%1/scroll-%2-%3.png")
                                       .arg(output)
                                       .arg(run)
                                       .arg(i, 3, 10, QChar('0')));
            }
            // A newly revealed page must match the settled native rendering.
            // The old queued-scroll path showed an intermediate error of ~3.4.
            degraded |= intermediateError >= 1;
        }
        QVERIFY2(!degraded, "Scrolling exposes a transient degraded frame");
    }
    void fastInvertedScrolling() {
        const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        if (tab->view()->pageCount() < 750)
            QSKIP("Fast scrolling needs an extended range of uncached pages");
        activateNativeWindow(application_->windowFor(tab));
        tab->setAppearance(AppearanceMode::Inverted);
        auto *pdf = native(tab->view());
        const int startPage = std::min(7296, tab->view()->pageCount() - 750);
        bool flashed = false;
        const int deltas[] = {380, 850, -2300, 380, 850, 2300};
        for (int run = 0; run < 6; ++run) {
            const int page = startPage + 125 * run;
            const ZoomState zoom{ZoomMode::Manual, run < 3 ? 1.35 : .8};
            QVERIFY(tab->navigate({{page, {0, .4}}, zoom}));
            NSScrollView *scroll = scrollSurface(pdf);
            const int delta = deltas[run];
            constexpr int steps = 45;
            QString error;
            auto captured = captureScroll(
                pdf, steps, 1,
                ^(int) {
                  CGEventRef wheel = CGEventCreateScrollWheelEvent(
                      nullptr, kCGScrollEventUnitPixel, 1, delta);
                  [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
                  CFRelease(wheel);
                },
                error);
            QVERIFY2(captured, qPrintable(error));
            QVERIFY(std::abs(tab->view()->captureState().anchor.page - page) >
                    15);

            std::lock_guard lock(captured->mutex);
            const auto &frames = captured->frames;
            QVERIFY2(frames.size() >= 20,
                     "Expected a sequence of scrolling frames");
            int longestBand = 0;
            for (const auto &frame : frames)
                longestBand = std::max(longestBand, whitePaperBand(frame));
            qInfo() << "Fast inverted scroll run/frames/white band (points)"
                    << run << frames.size() << longestBand;
            flashed |= longestBand >= visibleWhitePaper;
        }
        QVERIFY2(!flashed, "Inverted scrolling exposes white paper");
    }
    void sustainedScrolling() {
        const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        if (tab->view()->pageCount() < 4500)
            QSKIP("Sustained scrolling needs a large manual");
        auto *window = application_->windowFor(tab);
        window->resize(1450, 980);
        activateNativeWindow(window);
        qInfo() << "Sustained scroll display maximum Hz"
                << native(tab->view()).window.screen.maximumFramesPerSecond;
        QVERIFY2(native(tab->view()).window.screen.maximumFramesPerSecond >=
                     120,
                 "Acceptance measurements require the 120 Hz display");
        bool budgetsPassed = true;
        double firstMedian[2]{};
        for (int run = 0; run < 18; ++run) {
            const bool narrow = run >= 10;
            const bool ramped = run >= 14;
            const bool towardEnd = (run - 10) % 4 < 2;
            const bool contents = run == 8 || run == 9;
            const bool reportedSection = run >= 6;
            if (run == 6) window->resize(1380, 980);
            if (run == 10) window->resize(655, 832);
            const bool inverted = run % 2 != 0;
            const bool fast = run < 4;
            const bool slow = !fast && !reportedSection && !narrow;
            tab->setAppearance(inverted ? AppearanceMode::Inverted
                                        : AppearanceMode::Normal);
            PDFView *pdf = native(tab->view());
            const int originalStart = narrow     ? (towardEnd ? 8277 : 8316)
                                      : contents ? 13
                                      : reportedSection ? 8342
                                                        : 14557 + 9 * (run % 4);
            // A64's shared-pseudocode pages 4250–4359 are populated throughout.
            // Proportional mapping lands on nearly empty instruction tails,
            // where unchanged white pixels cannot measure frame cadence.
            const int start = tab->view()->pageCount() >= 14600 ? originalStart
                              : narrow          ? (towardEnd ? 4275 : 4335)
                              : contents        ? 4260
                              : reportedSection ? 4300
                                                : 4290 + 9 * (run % 4);
            const double zoom = narrow ? .72 : reportedSection ? 1.82 : 1.76;
            QVERIFY(tab->navigate(
                {{start, {0, .25}}, ZoomState{ZoomMode::Manual, zoom}}));
            NSScrollView *scroll = scrollSurface(pdf);
            constexpr int inputRate = 120;
            // Slow runs use a small delta, so they need more events to cross
            // several pages. 330 events at 24 px cover about 5.5 pages at
            // 176%, which stays within the capture's bounded frame budget.
            const int steps = reportedSection && !narrow ? 180
                              : reportedSection          ? 150
                              : slow                     ? 330
                                                         : 120;
            const int delta = ramped            ? (towardEnd ? -240 : 240)
                              : narrow          ? (towardEnd ? -50 : 80)
                              : contents        ? -75
                              : reportedSection ? -48
                              : fast            ? (run < 2 ? 115 : -115)
                                                : (inverted ? -24 : 24);
            int __block visibilityUpdates = 0;
            NSPoint __block nativeOrigin = NSZeroPoint;
            NSUInteger __block peakCacheBytes = 0;
            id boundsObserver = [NSNotificationCenter.defaultCenter
                addObserverForName:NSViewBoundsDidChangeNotification
                            object:pdf.documentView.enclosingScrollView
                                       .contentView
                             queue:nil
                        usingBlock:^(NSNotification *) {
                          ++visibilityUpdates;
                        }];
            std::vector<double> eventTimes;
            std::vector<double> handlerTimes;
            auto *times = &eventTimes;
            auto *durations = &handlerTimes;
            QString error;
            auto captured = captureScroll(
                pdf, steps, .5,
                ^(int step) {
                  // Ramp past a quarter of the viewport per event so a
                  // fast swipe exercises the prepared path at peak speed.
                  const int ramp = 32 + 6 * std::min(step, steps - step);
                  const int wheelDelta =
                      ramped ? std::clamp(delta, -ramp, ramp) : delta;
                  CGEventRef wheel = CGEventCreateScrollWheelEvent(
                      nullptr, kCGScrollEventUnitPixel, 1, wheelDelta);
                  times->push_back(CMTimeGetSeconds(
                      CMClockGetTime(CMClockGetHostTimeClock())));
                  if (step == 0) {
                      visibilityUpdates = 0;
                      nativeOrigin = pdf.documentView.enclosingScrollView
                                         .contentView.bounds.origin;
                  }
                  [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
                  durations->push_back(CMTimeGetSeconds(CMClockGetTime(
                                           CMClockGetHostTimeClock())) -
                                       times->back());
                  CFRelease(wheel);
                  peakCacheBytes = std::max(
                      peakCacheBytes, previewSurface(pdf).cachedRasterBytes);
                },
                error, 1.0 / inputRate, inputRate);
            [NSNotificationCenter.defaultCenter removeObserver:boundsObserver];
            QVERIFY2(captured, qPrintable(error));
            QVERIFY(!previewSurface(pdf).hidden);
            QVERIFY(
                NSEqualPoints(nativeOrigin, pdf.documentView.enclosingScrollView
                                                .contentView.bounds.origin));
            QCOMPARE(visibilityUpdates, 0);
            QVERIFY(peakCacheBytes <= 128 * 1024 * 1024);
            qInfo() << "ACCEPTANCE cache bytes" << tab->view()->pageCount()
                    << run << peakCacheBytes;
            QVERIFY(scroll.contentView.postsBoundsChangedNotifications);
            const int finalPage = tab->view()->captureState().anchor.page;
            QVERIFY2(
                std::abs(finalPage - start) >= 5,
                qPrintable(QString("Gesture must cross five pages: %1 -> %2")
                               .arg(start)
                               .arg(finalPage)));
            QCOMPARE(eventTimes.size(), size_t(steps));
            std::lock_guard lock(captured->mutex);
            double blankSince = 0, longestBlank = 0, longestEventGap = 0;
            for (size_t i = 1; i < eventTimes.size(); ++i)
                longestEventGap = std::max(longestEventGap,
                                           eventTimes[i] - eventTimes[i - 1]);
            int movingFrames = 0;
            int longestWhiteBand = 0;
            const QImage *previousFrame = nullptr;
            double previousFrameTime = 0;
            std::vector<double> frameGaps;
            for (size_t i = 0; i < captured->frames.size(); ++i) {
                const auto &frame = captured->frames[i];
                const double time = captured->times[i];
                if (time < eventTimes.front() || time > eventTimes.back() + .3)
                    continue;
                ++movingFrames;
                if (inverted)
                    longestWhiteBand =
                        std::max(longestWhiteBand, whitePaperBand(frame));
                if (time <= eventTimes.back() &&
                    (!previousFrame || frame != *previousFrame)) {
                    if (previousFrame)
                        frameGaps.push_back(time - previousFrameTime);
                    previousFrame = &frame;
                    previousFrameTime = time;
                }
                // Measure missing content during movement. After the last
                // event a short page can come to rest on its empty margin.
                if (time > eventTimes.back()) continue;
                int ink = 0;
                for (int y = frame.height() / 10; y < frame.height() * 9 / 10;
                     y += 2)
                    for (int x = frame.width() / 8; x < frame.width() * 7 / 8;
                         x += 2) {
                        const auto value = qGray(frame.pixel(x, y));
                        ink += inverted ? value > 64 : value < 191;
                    }
                if (ink < 30) {
                    if (blankSince == 0) blankSince = time;
                    longestBlank = std::max(longestBlank, time - blankSince);
                } else
                    blankSince = 0;
            }
            QCOMPARE(handlerTimes.size(), size_t(steps));
            const double totalHandlerTime =
                std::accumulate(handlerTimes.begin(), handlerTimes.end(), 0.0);
            const double firstEventTime = handlerTimes.front();
            std::sort(handlerTimes.begin(), handlerTimes.end());
            const double median = handlerTimes[steps / 2];
            const double p95 = handlerTimes[(steps - 1) * 95 / 100];
            QVERIFY2(!frameGaps.empty(), "Capture must show changing content");
            std::sort(frameGaps.begin(), frameGaps.end());
            qInfo()
                << "Sustained scroll run/delta/pages/frames/white band/blank "
                   "seconds/event gap/handler p50 max ms/frame gaps p50 p90 "
                   "max ms/bounds notifications"
                << run << delta << start + 1 << finalPage + 1 << movingFrames
                << longestWhiteBand << longestBlank << longestEventGap
                << median * 1000 << handlerTimes.back() * 1000
                << frameGaps[frameGaps.size() / 2] * 1000
                << frameGaps[frameGaps.size() * 9 / 10] * 1000
                << frameGaps.back() * 1000 << visibilityUpdates;
            qInfo() << "Sustained scroll run/total handler ms/first event ms"
                    << run << totalHandlerTime * 1000 << firstEventTime * 1000;
            qInfo() << "Sustained scroll run/frame gaps of at least 29 ms"
                    << run
                    << std::count_if(frameGaps.begin(), frameGaps.end(),
                                     [](double gap) { return gap >= .029; });
            QVERIFY2(movingFrames >= 40 &&
                         captured->times.back() >= eventTimes.back() - .15,
                     "Capture must cover the sustained scrolling sequence");
            QVERIFY2(longestBlank < .2,
                     "Page content disappears during sustained scrolling");
            QVERIFY2(longestWhiteBand < visibleWhitePaper,
                     "Inverted sustained scrolling exposes white paper");
            QVERIFY2(longestEventGap < .15,
                     "Page preparation stalls the scrolling event loop");
            qInfo() << "ACCEPTANCE pages/run/input p95 ms/frame p99 max ms"
                    << tab->view()->pageCount() << run << p95 * 1000
                    << frameGaps[(frameGaps.size() - 1) * 99 / 100] * 1000
                    << frameGaps.back() * 1000;
            budgetsPassed &=
                p95 <= .002 &&
                frameGaps[(frameGaps.size() - 1) * 99 / 100] <= .0167 &&
                frameGaps.back() <= .0333;
            QVERIFY2(median < 1.0 / inputRate,
                     "Median scroll handling exceeds the 120 Hz frame budget");
            if (narrow)
                QVERIFY2(visibilityUpdates <= 8,
                         "PDFKit repeatedly takes over while crossing pages");
            // Compare each mode with itself to allow for hardware and
            // rendering costs that differ between appearances.
            if (run < 2)
                firstMedian[inverted] = median;
            else if (!reportedSection)
                QVERIFY2(median <= firstMedian[inverted] * 1.5 + .004,
                         "Switching appearance progressively slows scrolling");
        }
        QVERIFY2(budgetsPassed,
                 "Section 13 input/frame budgets failed; see ACCEPTANCE rows");
    }

    void scrollingBetweenSwipes() {
        const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        if (tab->view()->pageCount() < 8350)
            QSKIP("The swipe sequence needs page 8345 of the ARM manual");
        auto *window = application_->windowFor(tab);
        window->resize(1380, 980);
        activateNativeWindow(window);
        tab->setAppearance(AppearanceMode::Inverted);
        constexpr int page = 8344;
        QVERIFY(tab->navigate(
            {{page, {0, .25}}, ZoomState{ZoomMode::Manual, 1.82}}));
        PDFView *pdf = native(tab->view());
        QTRY_COMPARE(tab->view()->captureState().anchor.page, page);
        QTRY_VERIFY(std::abs(pdf.scaleFactor - 1.82) < .001);
        NSScrollView *scroll = scrollSurface(pdf);
        NSClipView *clip = scroll.contentView;
        const auto move = [scroll] {
            CGEventRef wheel = CGEventCreateScrollWheelEvent(
                nullptr, kCGScrollEventUnitPixel, 1, -12);
            [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
            CFRelease(wheel);
        };
        QVERIFY(clip.postsBoundsChangedNotifications);
        // Direct delivery omits the native gesture-start notification. The
        // first movement should prepare the viewer for the next event.
        const auto initial = clip.bounds.origin.y;
        move();
        QTRY_VERIFY_WITH_TIMEOUT(clip.bounds.origin.y != initial, 200);
        QVERIFY(!previewSurface(pdf).hidden);
        [NSNotificationCenter.defaultCenter
            postNotificationName:NSScrollViewDidEndLiveScrollNotification
                          object:scroll];
        QTest::qWait(110);
        QVERIFY(!previewSurface(pdf).hidden);
        const auto before = clip.bounds.origin.y;
        move();
        QTRY_VERIFY_WITH_TIMEOUT(clip.bounds.origin.y != before, 80);
        QVERIFY(!previewSurface(pdf).hidden);
        QTest::qWait(150);
        QVERIFY(!previewSurface(pdf).hidden);
        QCOMPARE(tab->view()->captureState().anchor.page, page);
    }

    void preparedScrollPagePixels_data() {
        QTest::addColumn<bool>("narrowWindow");
        QTest::addColumn<int>("preparedPages");
        QTest::addColumn<double>("zoom");
        QTest::addColumn<int>("jumpDelta");
        QTest::addColumn<int>("lateralDelta");
        QTest::newRow("register-tables") << false << 1 << 1.76 << 0 << 0;
        QTest::newRow("72-percent") << true << 1 << .72 << 0 << 0;
        QTest::newRow("rolling-prepared-pages") << false << 3 << 1.76 << 0 << 0;
        QTest::newRow("rolling-at-72-percent") << true << 3 << .72 << 0 << 0;
        QTest::newRow("jump-at-72-percent") << true << 1 << .72 << -1400 << 0;
        QTest::newRow("jump-at-135-percent") << true << 1 << 1.35 << -4000 << 0;
        QTest::newRow("pan-at-135-percent") << true << 1 << 1.35 << 0 << -260;
    }
    void preparedScrollPagePixels() {
        QFETCH(bool, narrowWindow);
        QFETCH(int, preparedPages);
        QFETCH(double, zoom);
        QFETCH(int, jumpDelta);
        QFETCH(int, lateralDelta);
        const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        if (tab->view()->pageCount() < 14600)
            QSKIP("Prepared page checks use the ARM manual's register tables");
        auto *window = application_->windowFor(tab);
        window->resize(narrowWindow ? QSize(655, 832) : QSize(1380, 980));
        activateNativeWindow(window);
        auto *entry = window->findChild<QLineEdit *>("pageEntry");
        QVERIFY(entry);
        for (const bool inverted : {false, true}) {
            tab->setAppearance(inverted ? AppearanceMode::Inverted
                                        : AppearanceMode::Normal);
            PDFView *pdf = native(tab->view());
            const int page = narrowWindow ? (inverted ? 8316 : 8282)
                                          : (inverted ? 14566 : 14557);
            const bool singleEvent = jumpDelta || lateralDelta;
            const int delta = singleEvent    ? jumpDelta
                              : narrowWindow ? -55
                                             : 115;
            QVERIFY(tab->navigate(
                {{page, {0, .25}}, ZoomState{ZoomMode::Manual, zoom}}));
            NSScrollView *scroll = scrollSurface(pdf);
            QString error;
            double __block installedAt = 0;
            int __block preparedAnchor = -1;
            NSMutableSet<NSString *> *__block preparedPagesSeen =
                [NSMutableSet new];
            bool __block demanded = false;
            int __block remaining = narrowWindow ? 0 : 3;
            const bool rolling = preparedPages > 1;
            const double density = pdf.window.backingScaleFactor;
            auto captured = captureScroll(
                pdf, 180, density,
                ^(int step) {
                  if (installedAt) {
                      const double time = CMTimeGetSeconds(
                          CMClockGetTime(CMClockGetHostTimeClock()));
                      if (!demanded && time - installedAt > .4) {
                          demanded = true;
                          [pdf accessibilityHitTest:NSZeroPoint];
                      }
                      return;
                  }
                  if (singleEvent && step > 0) {
                      // Raster delivery can finish after the single wheel
                      // event.
                  } else {
                      if (step == 0) {
                          if (singleEvent)
                              [NSNotificationCenter.defaultCenter
                                  postNotificationName:
                                      NSScrollViewWillStartLiveScrollNotification
                                                object:scroll];
                      }
                      CGEventRef wheel = CGEventCreateScrollWheelEvent(
                          nullptr, kCGScrollEventUnitPixel,
                          lateralDelta ? 2 : 1, delta, lateralDelta);
                      [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
                      CFRelease(wheel);
                  }
                  bool complete = previewSurface(pdf).displayedPageCount > 0;
                  for (CALayer *layer in previewSurface(pdf).layer.sublayers) {
                      complete &= layer.contents != nil;
                      if (layer.contents && layer.name)
                          [preparedPagesSeen addObject:layer.name];
                  }
                  if (complete &&
                      (!rolling ||
                       tab->view()->captureState().anchor.page != page) &&
                      preparedPagesSeen.count >= NSUInteger(preparedPages) &&
                      remaining-- == 0) {
                      installedAt = CMTimeGetSeconds(
                          CMClockGetTime(CMClockGetHostTimeClock()));
                      if (!previewSurface(pdf).hidden) {
                          preparedAnchor =
                              tab->view()->captureState().anchor.page;
                      }
                  }
                },
                error, 1.0 / 120.0, rolling ? 30 : 60);
            QVERIFY2(captured, qPrintable(error));
            QVERIFY(installedAt > 0);
            QVERIFY(demanded);
            QTRY_VERIFY(previewSurface(pdf).hidden);
            if (rolling) {
                QVERIFY(preparedAnchor >= 0 && preparedAnchor != page);
                QVERIFY(scroll.contentView.postsBoundsChangedNotifications);
                QCOMPARE(tab->view()->captureState().anchor.page,
                         preparedAnchor);
                QCOMPARE(entry->text(),
                         tab->view()->revision()->pageLabels()[preparedAnchor]);
            }
            std::lock_guard lock(captured->mutex);
            QVERIFY(!captured->frames.empty());
            const QImage &settled = captured->frames.back();
            // The first presentation can still show the preceding wheel
            // event. Use the last frame before the preview hands back to
            // PDFKit.
            const QImage *preview = nullptr;
            for (size_t i = 0; i < captured->times.size(); ++i) {
                const double delay = captured->times[i] - installedAt;
                if (delay >= 0 && delay <= .39) preview = &captured->frames[i];
            }
            QVERIFY(preview);
            // The scrollbars fade independently of the page after the gesture.
            const int edge = std::ceil(
                density *
                [NSScroller scrollerWidthForControlSize:NSControlSizeRegular
                                          scrollerStyle:scroll.scrollerStyle]);
            const int width = settled.width() - edge;
            const int height = settled.height() - edge;
            // Compare paper interiors, excluding native shadows and gutters.
            std::vector<QRect> paper;
            PreviewHost *host = previewSurface(pdf);
            for (CALayer *layer in host.layer.sublayers) {
                NSRect rect = [pdf convertRect:NSRectFromCGRect(layer.frame)
                                      fromView:host];
                if (!pdf.isFlipped)
                    rect.origin.y = NSHeight(pdf.bounds) - NSMaxY(rect);
                const QRect interior =
                    QRect(qCeil(rect.origin.x * density) + 3,
                          qCeil(rect.origin.y * density) + 3,
                          qFloor(rect.size.width * density) - 6,
                          qFloor(rect.size.height * density) - 6) &
                    QRect(1, 1, width - 2, height - 2);
                if (!interior.isEmpty()) paper.push_back(interior);
            }
            QVERIFY(!paper.empty());
            double pixelError = 0;
            size_t pixelCount = 0;
            // Each native page rounds its backing origin independently.
            // Permit one integer pixel per page, without resampling text.
            for (const QRect &region : paper) {
                double best = std::numeric_limits<double>::infinity();
                for (int dy = -1; dy <= 1; ++dy) {
                    for (int dx = -1; dx <= 1; ++dx) {
                        double error = 0;
                        for (int y = region.top(); y <= region.bottom(); ++y) {
                            for (int x = region.left(); x <= region.right();
                                 ++x) {
                                const auto moving = preview->pixel(x, y);
                                const auto stationary =
                                    settled.pixel(x + dx, y + dy);
                                error +=
                                    std::abs(qRed(moving) - qRed(stationary)) +
                                    std::abs(qGreen(moving) -
                                             qGreen(stationary)) +
                                    std::abs(qBlue(moving) - qBlue(stationary));
                            }
                        }
                        best = std::min(best, error);
                    }
                }
                pixelError += best;
                pixelCount += size_t(region.width()) * region.height();
            }
            pixelError /= 3.0 * pixelCount;
            if (pixelError >= 1) {
                const auto output =
                    qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
                if (!output.isEmpty()) {
                    QDir().mkpath(output);
                    preview->save(output + "/prepared-preview.png");
                    settled.save(output + "/prepared-native.png");
                }
            }
            qInfo() << "Prepared page mode/error" << inverted << pixelError;
            QVERIFY(pixelError < 1);
        }
    }

    void pdfkitReadiness() {
        // SPEC-v2 section 15.1: validate a PDFKit readiness signal against
        // captured native handoff frames. Each scenario writes a clip origin
        // and checks which candidate signal was true before the presented
        // frames were complete. Keep overlays settled before this probe.
        QString error;
        auto revision =
            preparePdfDocumentBytes(readinessFixture(200), 1, error);
        QVERIFY2(revision, qPrintable(error));
        QWidget window;
        window.resize(900, 760);
        auto view = createPdfView();
        auto *layout = new QVBoxLayout(&window);
        layout->addWidget(view.get());
        QVERIFY(view->attachRevision(revision, error));
        window.show();
        QTRY_VERIFY(view->isReady());
        activateNativeWindow(&window);
        PDFView *pdf = native(view.get());
        QVERIFY(pdf);
        auto *probe = [PdfReadinessProbe probeWithView:pdf];
        QVERIFY(probe);
        QVERIFY(probe.reportsTileDraws);
        QCOMPARE([probe visiblePageIndexes].count, 1ul);
        auto flicker = startFlicker(pdf.superview, pdf);

        view->restoreState(
            {{0, {0, 0}}, {ZoomMode::Manual, 1.0}, AppearanceMode::Normal});
        QTest::qWait(300);

        // A page that was never laid out at this zoom and document viewport.
        const auto cold = runHandoff(pdf, probe, 150, 0, "cold jump", error);
        QVERIFY2(error.isEmpty(), qPrintable(error));
        QVERIFY2(cold.framesAfterAction >= 5,
                 qPrintable(describeHandoff(cold)));
        qInfo().noquote() << describeHandoff(cold);

        // Return to pages PDFKit already drew earlier in the session.
        QVERIFY(view->navigate({{150, {0, 0}}, std::nullopt}));
        QTest::qWait(400);
        QVERIFY(view->navigate({{40, {0, 0}}, std::nullopt}));
        QTest::qWait(400);
        const auto cached =
            runHandoff(pdf, probe, 150, 0, "cached return", error);
        QVERIFY2(error.isEmpty(), qPrintable(error));
        QVERIFY2(cached.framesAfterAction >= 5,
                 qPrintable(describeHandoff(cached)));
        qInfo().noquote() << describeHandoff(cached);

        // A viewport that spans a page boundary.
        view->setScaleFactor(.55);
        QTest::qWait(300);
        QTRY_VERIFY(previewSurface(pdf).hidden);
        const auto spanning =
            runHandoff(pdf, probe, 100, .25, "two-page viewport", error);
        QVERIFY2(error.isEmpty(), qPrintable(error));
        QVERIFY2(spanning.framesAfterAction >= 5,
                 qPrintable(describeHandoff(spanning)));
        qInfo().noquote() << describeHandoff(spanning);
        QCOMPARE(spanning.pages.size(), qsizetype(2));

        for (const HandoffRun &run : {cold, cached, spanning}) {
            // The 250 ms readiness wait from section 9 must cover the gap
            // between writing the clip origin and PDFKit drawing the target.
            QVERIFY2(run.convergence > 0 && run.convergence <= .25,
                     qPrintable(describeHandoff(run)));
            // Resolved signal (docs/v2/readiness.md): the page layers of
            // every visible page hold image contents. It must fire inside
            // the same budget, and no presented frame may stay incomplete
            // once it fires.
            QVERIFY2(run.fires.value("pageContents") >= 0 &&
                         run.fires.value("pageContents") <= .25,
                     qPrintable(describeHandoff(run)));
            QVERIFY2(run.falsePositives.value("pageContents") == 0,
                     qPrintable(describeHandoff(run)));
        }
    }

    void highZoomScrollPreviews() {
        QTemporaryDir temp;
        QFile file(temp.filePath("large.pdf"));
        QVERIFY(file.open(QIODevice::WriteOnly));
        QVERIFY(file.write(fixture(false, 4000)) > 0);
        file.close();
        auto *tab = application_->openFile(file.fileName());
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        activateNativeWindow(application_->windowFor(tab));
        auto *center = NSNotificationCenter.defaultCenter;
        constexpr int start = 1000;
        for (bool inverted : {true, false}) {
            tab->setAppearance(inverted ? AppearanceMode::Inverted
                                        : AppearanceMode::Normal);
            PDFView *pdf = native(tab->view());
            for (int target : {start + 1, start - 1}) {
                QSignalSpy changed(tab->view(), &PdfView::stateChanged);
                QVERIFY(tab->navigate(
                    {{start, {0, .25}}, ZoomState{ZoomMode::Manual, 2.22}}));
                QTRY_VERIFY(!changed.isEmpty());
                QTRY_VERIFY(std::abs(pdf.scaleFactor - 2.22) < .001);
                QCOMPARE(tab->view()->captureState().anchor.page, start);
                NSScrollView *scroll = scrollSurface(pdf);
                NSClipView *clip = scroll.contentView;
                const NSRect rect = logicalPageRect(pdf, target);
                [center postNotificationName:
                            NSScrollViewWillStartLiveScrollNotification
                                      object:scroll];
                NSPoint origin = clip.bounds.origin;
                origin.y = NSMidY(rect) - NSHeight(clip.bounds) / 2;
                [clip scrollToPoint:origin];
                CALayer *preview = nil;
                auto fill = [&] {
                    [center postNotificationName:
                                NSScrollViewDidLiveScrollNotification
                                          object:scroll];
                    for (CALayer *layer in previewSurface(pdf)
                             .layer.sublayers) {
                        // Page rasters, not the sharp tiles above them.
                        if (layer.contents && ![layer.name hasPrefix:@"T:"]) {
                            preview = layer;
                            return true;
                        }
                    }
                    return false;
                };
                QTRY_VERIFY_WITH_TIMEOUT(fill(), 2000);
                if (pdf.window.backingScaleFactor >= 2)
                    QVERIFY([preview.contentsGravity isEqual:kCAGravityResize]);
                QTest::qWait(150);
                QVERIFY(!previewSurface(pdf).hidden);
                QCOMPARE(tab->view()->captureState().anchor.page, target);
            }
        }
    }

    void scrollingPastPrefetchedPages() {
        const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        if (tab->view()->pageCount() < 8350)
            QSKIP("The jump uses pages around 8300 of the ARM manual");
        auto *window = application_->windowFor(tab);
        window->resize(655, 832);
        activateNativeWindow(window);
        auto *center = NSNotificationCenter.defaultCenter;
        for (bool inverted : {false, true}) {
            tab->setAppearance(inverted ? AppearanceMode::Inverted
                                        : AppearanceMode::Normal);
            constexpr int startPage = 8277;
            constexpr int targetPage = 8340;
            QVERIFY(tab->navigate(
                {{startPage, {0, .25}}, ZoomState{ZoomMode::Manual, 1.35}}));
            PDFView *pdf = native(tab->view());
            NSScrollView *scroll = scrollSurface(pdf);
            NSClipView *clip = scroll.contentView;
            QTRY_VERIFY(std::abs(pdf.scaleFactor - 1.35) < .001);
            QTest::qWait(1); // Deliver a same-scale queued navigation before
                             // synthetic input.
            QTRY_VERIFY(previewSurface(pdf).hidden);
            const NSRect rect = logicalPageRect(pdf, targetPage);
            const auto visible = clip.documentVisibleRect;
            QVERIFY(NSHeight(rect) > NSHeight(visible));
            [center
                postNotificationName:NSScrollViewWillStartLiveScrollNotification
                              object:scroll];
            NSPoint origin = clip.bounds.origin;
            origin.y = NSMidY(rect) - NSHeight(clip.bounds) / 2;
            [clip scrollToPoint:origin];
            [center postNotificationName:NSScrollViewDidLiveScrollNotification
                                  object:scroll];
            QVERIFY(!previewSurface(pdf).hidden);
            CALayer *paper = nil;
            for (CALayer *layer in previewSurface(pdf).layer.sublayers) {
                if (std::abs(NSHeight(layer.frame) - NSHeight(rect)) < 1) {
                    paper = layer;
                    break;
                }
            }
            QVERIFY(paper);
            QVERIFY(!paper.contents);
            QVERIFY(CGColorEqualToColor(
                paper.backgroundColor,
                CGColorGetConstantColor(inverted ? kCGColorBlack
                                                 : kCGColorWhite)));
            // Keep the gesture active while the worker fills the visible page.
            auto fill = [&] {
                [center
                    postNotificationName:NSScrollViewDidLiveScrollNotification
                                  object:scroll];
                for (CALayer *layer in previewSurface(pdf).layer.sublayers)
                    if ([layer.name
                            hasPrefix:[NSString
                                          stringWithFormat:@"%d:", targetPage]])
                        return layer.contents != nil;
                return false;
            };
            QTRY_VERIFY_WITH_TIMEOUT(fill(), 2000);
            QVERIFY(!previewSurface(pdf).hidden);
            QTest::qWait(150);
            QVERIFY(!previewSurface(pdf).hidden);
            QCOMPARE(tab->view()->captureState().anchor.page, targetPage);
        }
    }

    void scrollingAcrossPageGap() {
        const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        if (tab->view()->pageCount() < 4000)
            QSKIP("Bounds coalescing is for large documents");
        auto *window = application_->windowFor(tab);
        window->resize(1380, 980);
        activateNativeWindow(window);
        tab->setAppearance(AppearanceMode::Inverted);
        constexpr int page = 15;
        QVERIFY(tab->navigate(
            {{page, {0, .25}}, ZoomState{ZoomMode::Manual, 1.82}}));
        PDFView *pdf = native(tab->view());
        QTRY_COMPARE(tab->view()->captureState().anchor.page, page);
        QTRY_VERIFY(std::abs(pdf.scaleFactor - 1.82) < .001);
        NSScrollView *scroll = scrollSurface(pdf);
        NSClipView *clip = scroll.contentView;
        auto pageRect = [pdf](int index) {
            return logicalPageRect(pdf, index);
        };
        const auto current = pageRect(page);
        const auto next = pageRect(page + 1);
        const bool flipped = true;
        const double gap = flipped ? NSMinY(next) - NSMaxY(current)
                                   : NSMinY(current) - NSMaxY(next);
        QVERIFY(gap > 6);
        const double offset = 1 - (clip.documentVisibleRect.size.height + 20) /
                                      current.size.height;
        QVERIFY(tab->navigate({{page, {0, offset}}, std::nullopt}));
        auto gapEntry = [clip, current] {
            const auto visible = clip.documentVisibleRect;
            return flipped ? NSMaxY(visible) - NSMaxY(current)
                           : NSMinY(current) - NSMinY(visible);
        };
        QTRY_VERIFY(std::abs(gapEntry() + 20) < 1);

        bool sawGap = false;
        for (int step = 0; step < 12; ++step) {
            CGEventRef wheel = CGEventCreateScrollWheelEvent(
                nullptr, kCGScrollEventUnitPixel, 1, -6);
            [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
            CFRelease(wheel);
            QTest::qWait(3);
            const double distance = gapEntry();
            if (distance > 1 && distance < gap - 1) {
                sawGap = true;
                QVERIFY2(!previewSurface(pdf).hidden,
                         "The empty gap requires no PDFKit visibility check");
                break;
            }
        }
        QVERIFY(sawGap);
        QTest::qWait(150);
        QVERIFY(!previewSurface(pdf).hidden);
    }

    void invertedPageTransitions() {
        const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to the ARM manual");
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        QTRY_VERIFY(tab->view()->isReady());
        if (tab->view()->pageCount() < 13100)
            QSKIP("Page transitions need the contents and SIMD instruction "
                  "descriptions");
        auto *window = application_->windowFor(tab);
        window->resize(1095, 923);
        activateNativeWindow(window);
        tab->setAppearance(AppearanceMode::Inverted);
        auto *pdf = native(tab->view());
        const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
        int longestBand = 0;
        const int pages[] = {15, 20, 13009, 13020};
        for (int run = 0; run < 4; ++run) {
            const int page = pages[run];
            QVERIFY(tab->navigate(
                {{page, {0, .35}}, ZoomState{ZoomMode::Manual, 1.35}}));
            NSScrollView *scroll = scrollSurface(pdf);
            QString error;
            auto captured = captureScroll(
                pdf, 100, 1,
                ^(int step) {
                  const int delta =
                      (45 + (step % 50) * 3) * (run == 3 ? 1 : -1);
                  CGEventRef wheel = CGEventCreateScrollWheelEvent(
                      nullptr, kCGScrollEventUnitPixel, 1, delta);
                  [scroll scrollWheel:[NSEvent eventWithCGEvent:wheel]];
                  CFRelease(wheel);
                },
                error, 1.0 / 120, 120);
            QVERIFY2(captured, qPrintable(error));
            QVERIFY(std::abs(tab->view()->captureState().anchor.page - page) >=
                    5);
            std::lock_guard lock(captured->mutex);
            QVERIFY(captured->frames.size() >= 35);
            int runBand = 0;
            for (size_t i = 0; i < captured->frames.size(); ++i) {
                const auto &frame = captured->frames[i];
                // A smaller page image can cover the left half of a page.
                const int band = std::max(whitePaperBand(frame),
                                          whitePaperBand(frame, .04, .25));
                runBand = std::max(runBand, band);
                if (band >= visibleWhitePaper && !output.isEmpty()) {
                    QDir().mkpath(output);
                    frame.save(QString("%1/inverted-%2-%3.png")
                                   .arg(output)
                                   .arg(run)
                                   .arg(i));
                }
            }
            qInfo() << "Inverted transition start page/frames/white band"
                    << page + 1 << captured->frames.size() << runBand;
            longestBand = std::max(longestBand, runBand);
        }
        QVERIFY2(
            longestBand < visibleWhitePaper,
            "Inverted page transitions expose white paper or a white image");
    }
    void lateThumbnail_data() {
        QTest::addColumn<bool>("inverted");
        QTest::newRow("normal") << false;
        QTest::newRow("inverted") << true;
    }
    void lateThumbnail() {
        QFETCH(bool, inverted);
        QTemporaryDir temp;
        const auto path = temp.filePath("late-thumbnail.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        QVERIFY(file.write(fixture()) > 0);
        file.close();
        auto *tab = application_->openFile(path);
        QVERIFY(tab);
        auto *window = application_->windowFor(tab);
        window->resize(1095, 923);
        activateNativeWindow(window);
        QTRY_VERIFY(tab->view()->isReady());
        tab->setAppearance(inverted ? AppearanceMode::Inverted
                                    : AppearanceMode::Normal);
        QVERIFY(tab->navigate({{0, {0, 0}}, ZoomState{ZoomMode::Manual, .72}}));
        PDFView *pdf = native(tab->view());
        const auto findPaper = [pdf]() -> CALayer * {
            PDFPage *page = [pdf.document pageAtIndex:0];
            const NSRect expected =
                [pdf convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                        fromPage:page];
            for (CALayer *group in pdf.documentView.layer.sublayers) {
                CALayer *paper = group.sublayers.firstObject;
                if (!paper || !paper.backgroundColor) continue;
                const CGRect rect = [pdf.layer convertRect:paper.bounds
                                                 fromLayer:paper];
                if (std::abs(rect.origin.y - expected.origin.y) < 1 &&
                    std::abs(rect.size.height - expected.size.height) < 1 &&
                    std::abs(rect.size.width - expected.size.width) < 1)
                    return paper;
            }
            return nil;
        };
        QTRY_VERIFY(findPaper());
        CALayer *paper = findPaper();
        CALayer *thumbnail = [CALayer layer];
        QImage raw(320, 800, QImage::Format_ARGB32);
        raw.fill(Qt::magenta);
        id rawPixels = CFBridgingRelease(raw.toCGImage());
        QString error;
        auto captured = captureScroll(
            pdf, 1, 1,
            ^(int) {
              // Model a native preview that becomes visible and receives a
              // smaller, normal-color bitmap after entering the layer tree.
              [CATransaction begin];
              [CATransaction setDisableActions:YES];
              NSRect frame = paper.frame;
              frame.size.width *= .6;
              frame.size.height *= .6;
              thumbnail.frame = frame;
              thumbnail.zPosition = 10;
              [paper.superlayer addSublayer:thumbnail];
              thumbnail.backgroundColor =
                  CGColorGetConstantColor(kCGColorWhite);
              thumbnail.contentsScale = 1;
              thumbnail.contentsGravity = kCAGravityTopLeft;
              thumbnail.contents = rawPixels;
              thumbnail.opacity = 1;
              [CATransaction commit];
              CGEventRef wheel = CGEventCreateScrollWheelEvent(
                  nullptr, kCGScrollEventUnitPixel, 1, 0);
              [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:wheel]];
              CFRelease(wheel);
            },
            error);
        QVERIFY2(captured, qPrintable(error));
        QVERIFY(thumbnail.contents == rawPixels);
        QCOMPARE(thumbnail.opacity, 1.0f); // No mutation of PDFKit's page tree.
        QVERIFY(!previewSurface(pdf).hidden);
        [thumbnail removeFromSuperlayer];
        std::lock_guard lock(captured->mutex);
        QVERIFY(captured->frames.size() >= 2);
        for (const auto &frame : captured->frames) {
            int thumbnailPixels = 0;
            for (int y = 0; y < frame.height(); y += 4)
                for (int x = 0; x < frame.width(); x += 4) {
                    const auto pixel = frame.pixel(x, y);
                    thumbnailPixels += qRed(pixel) > 230 &&
                                       qBlue(pixel) > 230 && qGreen(pixel) < 25;
                }
            QVERIFY2(
                thumbnailPixels == 0,
                "A late native thumbnail overlays the page at its old size");
            if (inverted)
                QVERIFY2(whitePaperBand(frame, .25, .4) < visibleWhitePaper,
                         "A late native thumbnail exposes white paper");
        }
    }
    void pageImageBudget() {
        QTemporaryDir temp;
        const auto path = temp.filePath("budget.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture());
        file.close();
        auto *tab = application_->openFile(path);
        QTRY_VERIFY(tab->view()->isReady());
        activateNativeWindow(application_->windowFor(tab));
        // Repeated mode/zoom changes exercise replacement invalidation, layer
        // reuse and the high-zoom allocation bound on ordinary/rotated pages.
        for (int index : {0, 2, 0}) {
            for (auto mode :
                 {AppearanceMode::Normal, AppearanceMode::Inverted}) {
                tab->setAppearance(mode);
                auto *pdf = native(tab->view());
                QVERIFY(tab->navigate(
                    {{index, {.5, .3}}, ZoomState{ZoomMode::Manual, 10}}));
                QEventLoop loop;
                QTimer::singleShot(200, &loop, &QEventLoop::quit);
                loop.exec();
                QVERIFY(std::abs(pdf.scaleFactor - 10) < .001);
                CGEventRef wheel = CGEventCreateScrollWheelEvent(
                    nullptr, kCGScrollEventUnitPixel, 1, 0);
                [scrollSurface(pdf)
                    scrollWheel:[NSEvent eventWithCGEvent:wheel]];
                CFRelease(wheel);
                QTRY_VERIFY(
                    previewSurface(pdf).layer.sublayers.firstObject.contents);
                int images = 0;
                auto inspect = [&](auto &&self, CALayer *layer) -> bool {
                    id contents = layer.contents;
                    if (contents && ![contents isKindOfClass:NSImage.class] &&
                        (CFGetTypeID((__bridge CFTypeRef)contents) ==
                             CGImageGetTypeID() ||
                         CFGetTypeID((__bridge CFTypeRef)contents) ==
                             IOSurfaceGetTypeID())) {
                        auto image = (__bridge CGImageRef)contents;
                        const bool surface =
                            CFGetTypeID((__bridge CFTypeRef)contents) ==
                            IOSurfaceGetTypeID();
                        const auto w = surface ? IOSurfaceGetWidth(
                                                     (IOSurfaceRef)image)
                                               : CGImageGetWidth(image),
                                   h = surface ? IOSurfaceGetHeight(
                                                     (IOSurfaceRef)image)
                                               : CGImageGetHeight(image);
                        if (w > 4096 || h > 4096 || w * h > 8 * 1024 * 1024)
                            return false;
                        ++images;
                    }
                    for (CALayer *child in layer.sublayers)
                        if (!self(self, child)) return false;
                    return true;
                };
                QVERIFY2(inspect(inspect, previewSurface(pdf).layer),
                         "Temporary image exceeds 32 MiB");
                QVERIFY2(
                    images > 0,
                    "High-zoom capture must exercise temporary page images");
            }
        }
    }
    void endTextHandoff() {
        // The final partial tile must share the full tiles' pixel grid.
        // At 421% this italic footer crosses their horizontal boundary.
        QTemporaryDir temp;
        QFile file(temp.filePath("end-click.pdf"));
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture(false, 260,
                           "BT /F1 8 Tf 174 36 Td (Copyright 2006 ARM Limited. "
                           "All rights reserved.) Tj ET\n",
                           "Helvetica-Oblique", {}, QSizeF(540, 648)));
        file.close();
        const auto realDocument =
            qEnvironmentVariable("MYPDFVIEWER_END_DOCUMENT");
        auto *tab = application_->openFile(
            realDocument.isEmpty() ? file.fileName() : realDocument);
        QVERIFY(tab);
        auto *window = application_->windowFor(tab);
        window->resize(1095, 923);
        QTRY_VERIFY(tab->view()->isReady());
        activateNativeWindow(window);
        auto *pdf = native(tab->view());
        auto click = [&] {
            const auto point = [pdf convertPoint:NSMakePoint(20, 20)
                                          toView:nil];
            for (NSEventType type :
                 {NSEventTypeLeftMouseDown, NSEventTypeLeftMouseUp})
                [NSApp
                    postEvent:[NSEvent
                                  mouseEventWithType:type
                                            location:point
                                       modifierFlags:0
                                           timestamp:NSProcessInfo.processInfo
                                                         .systemUptime
                                        windowNumber:pdf.window.windowNumber
                                             context:nil
                                         eventNumber:1
                                          clickCount:1
                                            pressure:0]
                      atStart:NO];
        };
        for (bool inverted : {false, true}) {
            tab->setAppearance(inverted ? AppearanceMode::Inverted
                                        : AppearanceMode::Normal);
            for (double zoom : {4.21, 4.37, 5.1}) {
                QVERIFY(tab->navigate(
                    {{0, {.5, .5}}, ZoomState{ZoomMode::Manual, zoom}}));
                QTest::qWait(500);
                click();
                QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
                QTest::qWait(250);
                [pdf.window makeFirstResponder:pdf];
                [NSApp
                    postEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown
                                                     location:NSZeroPoint
                                                modifierFlags:0
                                                    timestamp:NSProcessInfo
                                                                  .processInfo
                                                                  .systemUptime
                                                 windowNumber:pdf.window
                                                                  .windowNumber
                                                      context:nil
                                                   characters:@"\uf72b"
                                  charactersIgnoringModifiers:@"\uf72b"
                                                    isARepeat:NO
                                                      keyCode:119]
                      atStart:NO];
                QTRY_COMPARE(tab->view()->captureState().anchor.page, 259);
                QTRY_VERIFY(!previewSurface(pdf).hidden);
                QTest::qWait(500);
                const auto preview = snapshot(pdf.superview);
                const auto anchor = tab->view()->captureState().anchor;
                click();
                QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
                QTest::qWait(150);
                const auto nativeImage = snapshot(pdf.superview);
                QCOMPARE(tab->view()->captureState().anchor.position,
                         anchor.position);
                NSRect footer =
                    [pdf convertRect:NSMakeRect(150, 30, 340, 25)
                            fromPage:[pdf.document pageAtIndex:259]];
                footer = [pdf.superview convertRect:footer fromView:pdf];
                if (!pdf.superview.isFlipped)
                    footer.origin.y =
                        NSHeight(pdf.superview.bounds) - NSMaxY(footer);
                const double backing = pdf.window.backingScaleFactor;
                const QRect region = QRect(qCeil(NSMinX(footer) * backing),
                                           qCeil(NSMinY(footer) * backing),
                                           qFloor(NSWidth(footer) * backing),
                                           qFloor(NSHeight(footer) * backing))
                                         .intersected(nativeImage.rect());
                QVERIFY(!region.isEmpty());
                double error = 0;
                int ink = 0;
                for (int y = region.top(); y <= region.bottom(); ++y)
                    for (int x = region.left(); x <= region.right(); ++x) {
                        const int value = qGray(nativeImage.pixel(x, y));
                        ink += inverted ? value > 128 : value < 128;
                        error += std::abs(value - qGray(preview.pixel(x, y)));
                    }
                QVERIFY(ink > 100);
                error /= region.width() * region.height();
                qInfo() << "End footer mode/zoom/error" << inverted << zoom
                        << error;
                const auto output =
                    qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
                if (!output.isEmpty()) {
                    QDir().mkpath(output);
                    const auto prefix = QString("%1/end-%2-%3")
                                            .arg(output)
                                            .arg(inverted)
                                            .arg(zoom);
                    preview.save(prefix + "-preview.png");
                    nativeImage.save(prefix + "-native.png");
                }
                QVERIFY2(
                    error < .5,
                    "Footer changes across the final tile boundary on click");
            }
        }
    }
    void highZoomTextHandoff() {
        // Compare fixed pane coordinates: cropping to PDFView itself would
        // hide a movement of the native surface during the handoff.
        QTemporaryDir temp;
        QFile file(temp.filePath("zoom-click.pdf"));
        QVERIFY(file.open(QIODevice::WriteOnly));
        // Fractional page dimensions and baselines exercise glyph snapping,
        // including deep pages whose converted coordinates lose precision.
        QByteArray textLines;
        for (int line = 0; line < 36; ++line)
            textLines += "BT /F1 9 Tf 50 " +
                         QByteArray::number(675.0 - line * 10.125, 'f', 3) +
                         " Td (Fractional baseline: thin strokes and "
                         "antialiasing) Tj ET\n";
        file.write(fixture(false, 28, textLines, "Times-Roman", {},
                           QSizeF(595.28, 800.125)));
        file.close();
        auto *tab = application_->openFile(file.fileName());
        QVERIFY(tab);
        auto *window = application_->windowFor(tab);
        QTRY_VERIFY(tab->view()->isReady());
        activateNativeWindow(window);
        auto *pdf = native(tab->view());
        const auto output = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
        if (!output.isEmpty()) QDir().mkpath(output);
        for (bool inverted : {false, true}) {
            tab->view()->setPointerTool(inverted ? PointerTool::SelectText
                                                 : PointerTool::Browse);
            tab->setAppearance(inverted ? AppearanceMode::Inverted
                                        : AppearanceMode::Normal);
            const int index = inverted ? 26 : 25;
            for (QSize size :
                 {QSize(750, 923), QSize(1095, 923), QSize(1095, 600)}) {
                window->resize(size);
                QTest::qWait(150);
                for (double zoom :
                     {2.1, 2.5, 2.97, 3.0, std::nextafter(3.0, 0.0), 4.0}) {
                    QVERIFY(tab->navigate(
                        {{index, {0, 0}}, ZoomState{ZoomMode::Manual, zoom}}));
                    QTest::qWait(150);
                    QTRY_VERIFY(std::abs(pdf.scaleFactor - zoom) < .00001);
                    QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden, 2000);
                    // A second swipe must retain the same placement after the
                    // first click has already aligned the native surface.
                    for (int run = 0; run < (zoom == 2.1 ? 2 : 1); ++run) {
                        CGEventRef wheel = CGEventCreateScrollWheelEvent(
                            nullptr, kCGScrollEventUnitPixel, 1, -31);
                        [scrollSurface(pdf)
                            scrollWheel:[NSEvent eventWithCGEvent:wheel]];
                        CFRelease(wheel);
                        QTRY_VERIFY_WITH_TIMEOUT(
                            sliceLayers(previewSurface(pdf)).count > 0, 2000);
                        QTest::qWait(350);
                        QVERIFY(!previewSurface(pdf).hidden);
                        const QImage preview = snapshot(pdf.superview);
                        const auto anchor = tab->view()->captureState().anchor;
                        const NSPoint point =
                            [pdf convertPoint:NSMakePoint(20, 20) toView:nil];
                        for (NSEventType type : {NSEventTypeLeftMouseDown,
                                                 NSEventTypeLeftMouseUp}) {
                            [NSApp postEvent:
                                       [NSEvent
                                           mouseEventWithType:type
                                                     location:point
                                                modifierFlags:0
                                                    timestamp:NSProcessInfo
                                                                  .processInfo
                                                                  .systemUptime
                                                 windowNumber:pdf.window
                                                                  .windowNumber
                                                      context:nil
                                                  eventNumber:1
                                                   clickCount:1
                                                     pressure:0]
                                     atStart:NO];
                        }
                        QTRY_VERIFY_WITH_TIMEOUT(previewSurface(pdf).hidden,
                                                 2000);
                        QTest::qWait(150);
                        const QImage nativeImage = snapshot(pdf.superview);
                        QVERIFY(!preview.isNull() && !nativeImage.isNull());
                        QCOMPARE(preview.size(), nativeImage.size());
                        QCOMPARE(tab->view()->captureState().anchor.page,
                                 anchor.page);
                        QCOMPARE(tab->view()->captureState().anchor.position,
                                 anchor.position);
                        NSRect text =
                            [pdf convertRect:NSMakeRect(45, 380, 400, 350)
                                    fromPage:[pdf.document pageAtIndex:index]];
                        text = [pdf.superview convertRect:text fromView:pdf];
                        if (!pdf.superview.isFlipped)
                            text.origin.y =
                                NSHeight(pdf.superview.bounds) - NSMaxY(text);
                        const double backing = pdf.window.backingScaleFactor;
                        const QRect region =
                            QRect(qCeil(NSMinX(text) * backing),
                                  qCeil(NSMinY(text) * backing),
                                  qFloor(NSWidth(text) * backing),
                                  qFloor(NSHeight(text) * backing))
                                .intersected(
                                    nativeImage.rect().adjusted(8, 8, -8, -8));
                        QVERIFY(!region.isEmpty());
                        QPoint displacement;
                        double best = std::numeric_limits<double>::infinity();
                        for (int dy = -3; dy <= 3; ++dy)
                            for (int dx = -3; dx <= 3; ++dx) {
                                double error = 0;
                                for (int y = region.top(); y <= region.bottom();
                                     ++y)
                                    for (int x = region.left();
                                         x <= region.right(); ++x)
                                        error += std::abs(
                                            qGray(nativeImage.pixel(x, y)) -
                                            qGray(
                                                preview.pixel(x + dx, y + dy)));
                                if (error < best) {
                                    best = error;
                                    displacement = QPoint(dx, dy);
                                }
                            }
                        auto energy = [&](const QImage &image) {
                            double sum = 0;
                            for (int y = region.top(); y < region.bottom(); ++y)
                                for (int x = region.left(); x < region.right();
                                     ++x) {
                                    const int value = qGray(image.pixel(x, y));
                                    const int dx =
                                        value - qGray(image.pixel(x + 1, y));
                                    const int dy =
                                        value - qGray(image.pixel(x, y + 1));
                                    sum += dx * dx + dy * dy;
                                }
                            return sum;
                        };
                        const double nativeEnergy = energy(nativeImage);
                        QVERIFY(nativeEnergy > 0);
                        const double sharpness = energy(preview) / nativeEnergy;
                        const double error =
                            best / (region.width() * region.height());
                        qInfo() << "Handoff "
                                   "mode/size/zoom/run/offset/sharpness/error"
                                << inverted << size << zoom << run
                                << displacement << sharpness << error;
                        if (!output.isEmpty()) {
                            const auto prefix =
                                QString("%1/handoff-%2-%3x%4-%5-%6")
                                    .arg(output)
                                    .arg(inverted)
                                    .arg(size.width())
                                    .arg(size.height())
                                    .arg(zoom, 0, 'g', 17)
                                    .arg(run);
                            preview.save(prefix + "-preview.png");
                            nativeImage.save(prefix + "-native.png");
                        }
                        // A whole-region match can hide a single shifted line.
                        // Check each fractional baseline independently.
                        int comparedLines = 0;
                        for (int line = 0; line < 36; ++line) {
                            const double baseline = 675.0 - line * 10.125;
                            NSRect box = [pdf
                                convertRect:NSMakeRect(48, baseline - 2, 350,
                                                       9.5)
                                   fromPage:[pdf.document pageAtIndex:index]];
                            box = [pdf.superview convertRect:box fromView:pdf];
                            if (!pdf.superview.isFlipped)
                                box.origin.y = NSHeight(pdf.superview.bounds) -
                                               NSMaxY(box);
                            QRect band(qCeil(NSMinX(box) * backing),
                                       qCeil(NSMinY(box) * backing),
                                       qFloor(NSWidth(box) * backing),
                                       qFloor(NSHeight(box) * backing));
                            band.setLeft(std::max(band.left(), 4));
                            band.setRight(std::min(band.right(),
                                                   nativeImage.width() - 5));
                            if (!nativeImage.rect()
                                     .adjusted(4, 4, -4, -4)
                                     .contains(band))
                                continue;
                            ++comparedLines;
                            double bestLine =
                                std::numeric_limits<double>::infinity();
                            QPoint lineOffset;
                            for (int dy = -2; dy <= 2; ++dy)
                                for (int dx = -2; dx <= 2; ++dx) {
                                    double difference = 0;
                                    for (int y = band.top(); y <= band.bottom();
                                         ++y)
                                        for (int x = band.left();
                                             x <= band.right(); ++x)
                                            difference += std::abs(
                                                qGray(nativeImage.pixel(x, y)) -
                                                qGray(preview.pixel(x + dx,
                                                                    y + dy)));
                                    if (difference < bestLine) {
                                        bestLine = difference;
                                        lineOffset = QPoint(dx, dy);
                                    }
                                }
                            QVERIFY2(
                                lineOffset == QPoint(),
                                qPrintable(QString("Text line %1 shifted by "
                                                   "%2,%3 pixels at %4%")
                                               .arg(line)
                                               .arg(lineOffset.x())
                                               .arg(lineOffset.y())
                                               .arg(zoom * 100)));
                        }
                        QVERIFY(comparedLines > 0);
                        QCOMPARE(displacement, QPoint());
                        QVERIFY2(sharpness > .98 && sharpness < 1.05,
                                 "Preview text changes sharpness when clicked");
                        QVERIFY2(error < 2, "Preview text differs from PDFKit");
                    }
                }
            }
        }
    }
    void renderingPixels() {
        QTemporaryDir temp;
        const auto path = temp.filePath("pixels.pdf");
        const QByteArray bytes =
            fixture(true, 4,
                    "BT /F1 9 Tf 50 675 Td (Small serif text: thin strokes and "
                    "antialiasing) Tj ET\n"
                    "BT /F1 12 Tf 50 655 Td (Regular serif text: readable "
                    "edges) Tj ET\n"
                    "0.25 g 50 570 45 30 re f 0.5 g 100 570 45 30 re f "
                    "0.75 g 150 570 45 30 re f 0 g\n"
                    "1 0 0 rg 220 570 30 30 re f 0 1 0 rg 260 570 30 30 re f "
                    "0 0 1 rg 300 570 30 30 re f 0 0 0 rg\n"
                    "q 30 0 0 30 350 570 cm BI /W 2 /H 2 /CS /RGB /BPC 8 "
                    "/F /AHx ID FF000000FF000000FFFFFFFF> EI Q\n",
                    "Times-Roman", {0, 180, 90, 270});
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        QCOMPARE(file.write(bytes), bytes.size());
        file.close();
        auto *tab = application_->openFile(path);
        auto *window = application_->windowFor(tab);
        QTRY_VERIFY(tab->view()->isReady());
        activateNativeWindow(window);
        auto *pdf = native(tab->view());
        PDFDocument *document = pdf.document;
        bool withinTolerance = true;
        auto settle = [] {
            // Deliver native idle notifications as in the running application.
            QEventLoop loop;
            QTimer::singleShot(350, &loop, &QEventLoop::quit);
            loop.exec();
        };
        for (double zoom : {1.0, 1.35, 1.8}) {
            for (int index : {0, 2, 1, 3}) {
                tab->setAppearance(AppearanceMode::Normal);
                pdf = native(tab->view());
                const QPointF anchor = index == 2   ? QPointF(.5, 0)
                                       : index == 1 ? QPointF(.25, .35)
                                       : index == 3 ? QPointF(0, .15)
                                                    : QPointF();
                QVERIFY(tab->navigate(
                    {{index, anchor}, ZoomState{ZoomMode::Manual, zoom}}));
                settle();
                PDFPage *page = [document pageAtIndex:index];
                // Native tiles normally cover the temporary image. Exercise
                // each path explicitly so a settled screenshot cannot hide a
                // blank, low-resolution or uninverted temporary image.
                int temporaryImages = 0;
                bool correctDensity = true;
                auto capturePath = [&](bool temporary) {
                    if (temporary) {
                        CGEventRef wheel = CGEventCreateScrollWheelEvent(
                            nullptr, kCGScrollEventUnitPixel, 1, 0);
                        [scrollSurface(pdf)
                            scrollWheel:[NSEvent eventWithCGEvent:wheel]];
                        CFRelease(wheel);
                    } else if (!previewSurface(pdf).hidden) {
                        [pdf accessibilityHitTest:NSZeroPoint];
                    }
                    settle();
                    PreviewHost *host = previewSurface(pdf);
                    temporaryImages = host.displayedPageCount;
                    correctDensity = true;
                    for (CALayer *layer in host.layer.sublayers) {
                        id contents = layer.contents;
                        if (!contents) {
                            correctDensity = false;
                            continue;
                        }
                        CFTypeRef pixels = (__bridge CFTypeRef)contents;
                        const size_t width =
                            CFGetTypeID(pixels) == IOSurfaceGetTypeID()
                                ? IOSurfaceGetWidth((IOSurfaceRef)pixels)
                                : CGImageGetWidth((CGImageRef)pixels);
                        const size_t height =
                            CFGetTypeID(pixels) == IOSurfaceGetTypeID()
                                ? IOSurfaceGetHeight((IOSurfaceRef)pixels)
                                : CGImageGetHeight((CGImageRef)pixels);
                        correctDensity &= width <= 4096 && height <= 4096 &&
                                          width * height <= 8 * 1024 * 1024;
                    }
                    return snapshot(pdf);
                };
                const auto normal = capturePath(false);
                QVERIFY2(temporaryImages > 0,
                         "Capture must exercise the page's temporary image");
                const auto temporaryNormal = capturePath(true);
                QVERIFY2(temporaryImages > 0 && correctDensity,
                         "Temporary image must use the current zoom's display "
                         "density");
                QVERIFY(!temporaryNormal.isNull());
                QVERIFY(!normal.isNull());
                const auto beforeState = tab->captureState();
                // Include 9/12/24-point serif glyphs, grayscale patches, RGB
                // vector fills, and an inline color image. Stay within the
                // page.
                NSRect content = [pdf convertRect:NSMakeRect(45, 560, 400, 165)
                                         fromPage:page];
                if (!pdf.isFlipped)
                    content.origin.y = pdf.bounds.size.height - NSMaxY(content);
                const double scale = normal.width() / pdf.bounds.size.width;
                QRect region(qCeil(content.origin.x * scale),
                             qCeil(content.origin.y * scale),
                             qFloor(content.size.width * scale),
                             qFloor(content.size.height * scale));
                NSClipView *clip =
                    [pdf.documentView enclosingScrollView].contentView;
                NSRect viewport = [pdf convertRect:clip.bounds fromView:clip];
                if (!pdf.isFlipped)
                    viewport.origin.y =
                        pdf.bounds.size.height - NSMaxY(viewport);
                region = region
                             .intersected(
                                 QRect(qCeil(viewport.origin.x * scale),
                                       qCeil(viewport.origin.y * scale),
                                       qFloor(viewport.size.width * scale),
                                       qFloor(viewport.size.height * scale)))
                             .intersected(normal.rect());
                QVERIFY(region.width() > 100 && region.height() > 100);
                NSRect glyph = [pdf
                    convertRect:NSInsetRect(
                                    [[page
                                        selectionForRange:NSMakeRange(
                                                              0, page.string
                                                                     .length)]
                                        boundsForPage:page],
                                    -3, -3)
                       fromPage:page];
                if (!pdf.isFlipped)
                    glyph.origin.y = pdf.bounds.size.height - NSMaxY(glyph);
                const QRect glyphs = QRect(qCeil(glyph.origin.x * scale),
                                           qCeil(glyph.origin.y * scale),
                                           qFloor(glyph.size.width * scale),
                                           qFloor(glyph.size.height * scale))
                                         .intersected(region);
                QVERIFY(!glyphs.isEmpty());
                tab->setAppearance(AppearanceMode::Inverted);
                pdf = native(tab->view());
                settle();
                QVERIFY(pdf.document == document);
                QVERIFY([pdf.document pageAtIndex:index] == page);
                const auto inverted = capturePath(false);
                const auto temporaryInverted = capturePath(true);
                QVERIFY2(correctDensity, "Inverted temporary image must use "
                                         "the current display density");
                QVERIFY2(temporaryImages > 0,
                         "Inverted capture must exercise the temporary image");
                QVERIFY(!temporaryInverted.isNull());
                NSRect invertedContent =
                    [pdf convertRect:NSMakeRect(45, 560, 400, 165)
                            fromPage:page];
                if (!pdf.isFlipped)
                    invertedContent.origin.y =
                        pdf.bounds.size.height - NSMaxY(invertedContent);
                // Reattaching the document can round the restored clip origin
                // by one physical pixel. Start from the same PDF coordinates;
                // capture/compositor rounding is checked below without
                // resampling.
                const QPoint offset(
                    qRound((invertedContent.origin.x - content.origin.x) *
                           scale),
                    qRound((invertedContent.origin.y - content.origin.y) *
                           scale));
                QVERIFY(std::abs(offset.x()) <= 1 && std::abs(offset.y()) <= 1);
                const auto output =
                    qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
                if (!output.isEmpty()) {
                    QDir().mkpath(output);
                    const auto prefix = QString("%1/inversion-%2-%3")
                                            .arg(output)
                                            .arg(index)
                                            .arg(zoom);
                    normal.save(prefix + "-normal.png");
                    inverted.save(prefix + "-inverted.png");
                    temporaryNormal.save(prefix + "-temporary-normal.png");
                    temporaryInverted.save(prefix + "-temporary-inverted.png");
                }
                const auto afterState = tab->captureState();
                QCOMPARE(afterState.anchor.page, beforeState.anchor.page);
                QVERIFY(QLineF(afterState.anchor.position,
                               beforeState.anchor.position)
                            .length() < .002);
                QCOMPARE(inverted.size(), normal.size());
                auto compare = [&](const char *label, const QImage &reference,
                                   const QImage &candidate, bool complement,
                                   QPoint displacement = {}) {
                    if (candidate.size() != reference.size()) return false;
                    auto colorError = [&](QPoint delta) {
                        if (!candidate.rect().contains(
                                region.translated(delta)))
                            return std::numeric_limits<double>::infinity();
                        double error = 0;
                        for (int y = region.top(); y <= region.bottom(); ++y)
                            for (int x = region.left(); x <= region.right();
                                 ++x) {
                                const auto n = reference.pixelColor(x, y);
                                const auto v = candidate.pixelColor(
                                    x + delta.x(), y + delta.y());
                                error += std::abs(n.red() - (complement
                                                                 ? 255 - v.red()
                                                                 : v.red())) +
                                         std::abs(n.green() -
                                                  (complement ? 255 - v.green()
                                                              : v.green())) +
                                         std::abs(n.blue() -
                                                  (complement ? 255 - v.blue()
                                                              : v.blue()));
                            }
                        return error;
                    };
                    // Native capture can differ by one physical pixel after
                    // a mode change even when PDFKit reports the same geometry.
                    // Register integer pixels only, with the reading-position
                    // assertion above independently bounding actual movement.
                    {
                        double best = colorError(displacement);
                        for (int dy = -1; dy <= 1; ++dy)
                            for (int dx = -1; dx <= 1; ++dx) {
                                const QPoint delta(dx, dy);
                                const double error = colorError(delta);
                                if (error < best) {
                                    best = error;
                                    displacement = delta;
                                }
                            }
                    }
                    if (!candidate.rect().contains(
                            region.translated(displacement)))
                        return false;
                    double expectedInk = 0, actualInk = 0, error = 0;
                    double expectedEdge = 0, actualEdge = 0;
                    auto gray = [&](int x, int y) {
                        const int value = qGray(candidate.pixel(
                            x + displacement.x(), y + displacement.y()));
                        return complement ? 255 - value : value;
                    };
                    for (int y = region.top(); y <= region.bottom(); ++y)
                        for (int x = region.left(); x <= region.right(); ++x) {
                            const QColor n = reference.pixelColor(x, y);
                            const QColor v = candidate.pixelColor(
                                x + displacement.x(), y + displacement.y());
                            error +=
                                std::abs(n.red() - (complement ? 255 - v.red()
                                                               : v.red())) +
                                std::abs(n.green() - (complement
                                                          ? 255 - v.green()
                                                          : v.green())) +
                                std::abs(n.blue() - (complement ? 255 - v.blue()
                                                                : v.blue()));
                            if (!glyphs.contains(x, y)) continue;
                            const int value = qGray(n.rgb());
                            const int other = gray(x, y);
                            expectedInk += 255 - value;
                            actualInk += 255 - other;
                            if (x < glyphs.right()) {
                                expectedEdge += std::abs(
                                    value - qGray(reference.pixel(x + 1, y)));
                                actualEdge += std::abs(other - gray(x + 1, y));
                            }
                            if (y < glyphs.bottom()) {
                                expectedEdge += std::abs(
                                    value - qGray(reference.pixel(x, y + 1)));
                                actualEdge += std::abs(other - gray(x, y + 1));
                            }
                        }
                    const double meanError =
                        error / (3 * region.width() * region.height());
                    qInfo() << label << "page/zoom/error/ink/edge" << index
                            << zoom << meanError << actualInk / expectedInk
                            << actualEdge / expectedEdge << "pixel offset"
                            << displacement;
                    // Both rendering paths must preserve weight and sharpness,
                    // including the transition from temporary image to tiles.
                    return expectedInk > 0 && expectedEdge > 0 &&
                           meanError < 2 && actualInk / expectedInk > .98 &&
                           actualInk / expectedInk < 1.02 &&
                           actualEdge / expectedEdge > .98 &&
                           actualEdge / expectedEdge < 1.02;
                };
                withinTolerance &=
                    compare("Native inversion", normal, inverted, true, offset);
                withinTolerance &=
                    compare("Temporary inversion", temporaryNormal,
                            temporaryInverted, true, offset);
                withinTolerance &= compare("Temporary sharpness", normal,
                                           temporaryNormal, false);
                // Selection and copy survive invalidating the native tile
                // cache.
                pdf.currentSelection =
                    [page selectionForRange:NSMakeRange(0, 20)];
                const QString selected =
                    QString::fromNSString(pdf.currentSelection.string);
                QVERIFY(!selected.isEmpty());
                tab->setAppearance(AppearanceMode::Normal);
                pdf = native(tab->view());
                QTest::qWait(50);
                QCOMPARE(QString::fromNSString(pdf.currentSelection.string),
                         selected);
                tab->view()->copySelection();
                QCOMPARE(QString::fromNSString([NSPasteboard.generalPasteboard
                             stringForType:NSPasteboardTypeString]),
                         selected);
                pdf.currentSelection = nil;
            }
        }
        QVERIFY(file.open(QIODevice::ReadOnly));
        QCOMPARE(file.readAll(), bytes);
        QVERIFY2(withinTolerance,
                 "Inversion must preserve native color and antialiasing");
    }
    void fileLifecycle() {
        QTemporaryDir temp;
        const auto path = temp.filePath("watched.pdf");
        auto write = [](const QString &path, const QByteArray &bytes,
                        bool atomic) {
            if (atomic) {
                QSaveFile file(path);
                return file.open(QIODevice::WriteOnly) &&
                       file.write(bytes) == bytes.size() && file.commit();
            }
            QFile file(path);
            return file.open(QIODevice::WriteOnly | QIODevice::Truncate) &&
                   file.write(bytes) == bytes.size();
        };
        QVERIFY(write(path, fixture(), false));
        auto &app = *application_;
        auto *first = app.openFile(path);
        auto *second = app.duplicateTab(first);
        auto *otherWindow = app.createWindow();
        QVERIFY(app.transferTab(second, otherWindow));
        second = otherWindow->activeTab();
        QTRY_VERIFY(first->view()->isReady());
        QTRY_VERIFY(second->view()->isReady());
        first->restoreState(
            {{3, {0, .2}}, {ZoomMode::Manual, 1.7}, AppearanceMode::Inverted});
        second->restoreState(
            {{1, {0, .1}}, {ZoomMode::FitPage, 1}, AppearanceMode::Normal});
        auto *tree = first->findChild<QTreeView *>();
        tree->expandAll();
        auto *search = first->findChild<QLineEdit *>();
        search->setText("Second");
        const auto firstId = first->id(), secondId = second->id();
        auto document = first->document();
        const auto documentId = document->id;
        const auto original = document->revision;
        QTRY_COMPARE(first->captureState().anchor.page, 3);
        QVERIFY(first->navigate({{0, {}}, {}}));
        QVERIFY(first->navigate({{3, {0, .2}}, {}}));

        // A partial external write leaves every loaded view and shared bytes
        // intact.
        QVERIFY(write(path, "partial", false));
        QTRY_VERIFY(!document->error.isEmpty());
        QCOMPARE(document->revision, original);
        QCOMPARE(first->view()->revision(), original);
        QCOMPARE(second->view()->revision(), original);
        QCOMPARE(original->bytes(), fixture());
        auto messages = first->findChildren<QLabel *>();
        QVERIFY(
            std::any_of(messages.begin(), messages.end(), [](QLabel *label) {
                return label->text().contains("Keeping the previous version") &&
                       !label->isHidden();
            }));

        // Atomic rename-over publication updates all windows and clamps
        // shortening.
        const auto shortened = fixture(true, 2);
        QVERIFY(write(path, shortened, true));
        QTRY_COMPARE_WITH_TIMEOUT(document->revision->pageCount(), 2, 5000);
        QTRY_VERIFY(first->view()->isReady());
        QTRY_VERIFY(second->view()->isReady());
        QCOMPARE(first->id(), firstId);
        QCOMPARE(second->id(), secondId);
        QCOMPARE(document->id, documentId);
        QCOMPARE(first->view()->revision(), document->revision);
        QCOMPARE(second->view()->revision(), document->revision);
        QTRY_COMPARE(first->captureState().anchor.page, 1);
        QCOMPARE(first->captureState().zoom.mode, ZoomMode::Manual);
        QCOMPARE(first->captureState().zoom.factor, 1.7);
        QCOMPARE(first->captureState().appearance, AppearanceMode::Inverted);
        QCOMPARE(second->captureState().zoom.mode, ZoomMode::FitPage);
        QCOMPARE(second->captureState().appearance, AppearanceMode::Normal);
        QCOMPARE(search->text(), QString("Second"));
        QVERIFY(tree->currentIndex().isValid());
        first->back();
        QTRY_COMPARE(first->captureState().anchor.page, 0);
        QVERIFY(!first->canBack()); // Removed page 4 was pruned, rather than
                                    // clamped.
        first->forward();
        QTRY_COMPARE(first->captureState().anchor.page, 1);
        QVERIFY(document->error.isEmpty());
        QFile source(path);
        QVERIFY2(source.open(QIODevice::ReadOnly),
                 qPrintable(source.errorString()));
        QCOMPARE(source.readAll(), shortened); // Viewer never rewrites the PDF.
        source.close();

        // The watch is re-established: another in-place update is observed.
        QVERIFY(write(path, fixture(false), false));
        QTRY_COMPARE(document->revision->pageCount(), 4);
        QTRY_VERIFY(document->outline->rowCount() == 0);
        QCOMPARE(search->text(), QString("Second"));
        QCOMPARE(first->captureState().appearance, AppearanceMode::Inverted);

        // A same-directory rename retains ID, and the new path remains watched.
        const auto renamed = temp.filePath("renamed.pdf");
        QVERIFY(QFile::rename(path, renamed));
        QTRY_COMPARE(document->path, QFileInfo(renamed).canonicalFilePath());
        QCOMPARE(app.openFile(renamed), second);
        QCOMPARE(document->id, documentId);
        QVERIFY(write(renamed, shortened, true));
        QTRY_COMPARE(document->revision->pageCount(), 2);

        // Unresolved removal retains old views; recreating the path recovers.
        const auto retained = document->revision;
        QVERIFY(QFile::remove(renamed));
        QTRY_VERIFY(!document->error.isEmpty());
        QCOMPARE(first->view()->revision(), retained);
        QCOMPARE(second->view()->revision(), retained);
        QVERIFY(write(renamed, fixture(), true));
        QTRY_COMPARE(document->revision->pageCount(), 4);
        QTRY_VERIFY(document->error.isEmpty());
    }
    void reloadTransactions() {
        QTemporaryDir temp;
        const auto path = temp.filePath("first.pdf");
        const auto replacement = temp.filePath("replacement.pdf");
        for (const auto &location : {path, replacement}) {
            QFile file(location);
            QVERIFY(file.open(QIODevice::WriteOnly));
            file.write(location == path ? fixture() : fixture(true, 2));
        }
        auto &app = *application_;
        auto *tab = app.openFile(path);
        auto *duplicate = app.duplicateTab(tab);
        auto document = tab->document();
        const auto original = document->revision;
        tab->restoreState(
            {{2, {0, .31}}, {ZoomMode::Manual, 1.4}, AppearanceMode::Inverted});
        duplicate->restoreState(
            {{1, {0, .12}}, {ZoomMode::FitWidth, 1}, AppearanceMode::Normal});
        auto saved = tab->captureState();
        auto duplicateSaved = duplicate->captureState();
        const auto connection =
            connect(&app.registry(), &DocumentRegistry::revisionStaging, this,
                    [](DocumentRecord *, PdfRevision, bool &accepted) {
                        accepted = false;
                    });
        QVERIFY(!app.registry().relocate(document, replacement));
        QCOMPARE(document->path, QFileInfo(path).canonicalFilePath());
        QCOMPARE(document->revision, original);
        QCOMPARE(tab->view()->revision(), original);
        QCOMPARE(duplicate->view()->revision(), original);
        QCOMPARE(tab->captureState().anchor.page, saved.anchor.page);
        QCOMPARE(tab->captureState().anchor.position, saved.anchor.position);
        QCOMPARE(tab->captureState().appearance, saved.appearance);
        QCOMPARE(duplicate->captureState().anchor.page,
                 duplicateSaved.anchor.page);
        disconnect(connection);
        // Explicit Retry cancels the backoff and keeps shared views
        // coordinated.
        tab->retry();
        QTRY_VERIFY(document->error.isEmpty());
        QTRY_VERIFY(!document->preparing);

        // Queue an old read, then synchronously Locate a newer revision before
        // delivering its completion. The obsolete result must never be staged.
        int staged = 0;
        auto count = connect(
            &app.registry(), &DocumentRegistry::revisionStaging, this,
            [&staged](DocumentRecord *, PdfRevision, bool &) { ++staged; });
        app.registry().reload(document);
        QTest::qSleep(
            50); // Worker can finish, GUI callbacks intentionally withheld.
        QVERIFY(app.registry().relocate(document, replacement));
        const auto located = document->revision;
        QCOMPARE(located->pageCount(), 2);
        QTest::qWait(100);
        QCOMPARE(staged, 1);
        QCOMPARE(document->revision, located);
        QCOMPARE(document->path, QFileInfo(replacement).canonicalFilePath());
        disconnect(count);

        // Closing a record during preparation cannot resurrect it or emit
        // changes.
        DocumentRegistry registry;
        auto closing = registry.resolve(path);
        QSignalSpy changes(&registry, &DocumentRegistry::documentChanged);
        std::weak_ptr<DocumentRecord> weak = closing;
        registry.reload(closing);
        closing.reset();
        QVERIFY(weak.expired());
        QTest::qWait(100);
        QCOMPARE(changes.size(), 0);

        // Exhausted retries stop; a later directory event still recovers a
        // missing tab.
        const auto missing = temp.filePath("missing.pdf");
        auto absent = registry.resolve(missing);
        QTRY_VERIFY_WITH_TIMEOUT(!absent->reloadTimer.isActive() &&
                                     !absent->preparing && absent->retries == 4,
                                 12000);
        QVERIFY(!absent->revision);
        QFile file(missing);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture());
        file.close();
        QTRY_VERIFY(absent->revision);
        QVERIFY(absent->error.isEmpty());
    }
    void largeDocumentAcceptance() {
        const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (path.isEmpty())
            QSKIP("Set MYPDFVIEWER_TEST_PDF to the supplied ARM manual.");
        QFile source(path);
        QVERIFY2(source.open(QIODevice::ReadOnly),
                 qPrintable(source.errorString()));
        const auto hash = QCryptographicHash::hash(source.readAll(),
                                                   QCryptographicHash::Sha256);
        source.close();
        QElapsedTimer elapsed;
        elapsed.start();
        auto &app = *application_;
        auto *tab = app.openFile(path);
        QVERIFY(tab->isLoaded());
        QTRY_VERIFY(tab->view()->isReady());
        const auto revision = tab->document()->revision;
        QVERIFY(revision->pageCount() > 100);
        QVERIFY(!revision->outline().isEmpty());
        qInfo() << "Large manual pages:" << revision->pageCount()
                << "open/ready ms:" << elapsed.elapsed();
        auto *window = app.windows().first();
        QCOMPARE(app.openFile(path, window), tab);
        QString error;
        QVERIFY(tab->enterPage("#69", error));
        QTRY_COMPARE(tab->captureState().anchor.page, 68);
        auto *duplicate = app.duplicateTab(tab);
        auto *other = app.createWindow();
        QVERIFY(app.transferTab(duplicate, other));
        duplicate = other->activeTab();
        QTRY_VERIFY(duplicate->view()->isReady());
        QVERIFY(duplicate->enterPage("#100", error));
        QTRY_COMPARE(duplicate->captureState().anchor.page, 99);
        QCOMPARE(tab->captureState().anchor.page, 68);
        bool checkedLabel = false;
        for (int page = 0; page < revision->pageCount(); ++page) {
            const auto label = revision->pageLabels()[page];
            if (label == QString::number(page + 1) ||
                revision->resolvePage(label, error) != page)
                continue;
            QVERIFY(tab->enterPage(label, error));
            QTRY_COMPARE(tab->captureState().anchor.page, page);
            checkedLabel = true;
            break;
        }
        QVERIFY2(checkedLabel,
                 "The representative manual should contain custom page labels");
        auto *tree = tab->findChild<QTreeView *>();
        auto *search = tab->findChild<QLineEdit *>();
        auto *filter = static_cast<OutlineFilter *>(tree->model());
        auto *model = tab->document()->outline.get();
        QModelIndex selected;
        auto findNested = [&](auto &&self, const QModelIndex &parent) -> void {
            for (int row = 0;
                 row < model->rowCount(parent) && !selected.isValid(); ++row) {
                auto index = model->index(row, 0, parent);
                auto *node = model->node(index);
                if (parent.isValid() && node->destination &&
                    node->destination->anchor.page > 0)
                    selected = index;
                else
                    self(self, index);
            }
        };
        findNested(findNested, {});
        QVERIFY(selected.isValid());
        const auto *node = model->node(selected);
        const auto before = tab->captureState().anchor.page;
        elapsed.restart();
        search->setText(node->title);
        const auto target = filter->mapFromSource(selected);
        QVERIFY(target.isValid());
        QVERIFY(target.parent().isValid());
        QCOMPARE(tab->captureState().anchor.page, before);
        qInfo() << "Large TOC filter ms:" << elapsed.elapsed();
        tree->setCurrentIndex(target);
        QTest::keyClick(tree, Qt::Key_Up);
        QTest::keyClick(tree, Qt::Key_Down);
        QCOMPARE(tree->currentIndex(), target);
        QTest::keyClick(tree, Qt::Key_Return);
        QTRY_COMPARE(tab->captureState().anchor.page,
                     node->destination->anchor.page);
        tab->back();
        QTRY_COMPARE(tab->captureState().anchor.page, before);
        tab->forward();
        QTRY_COMPARE(tab->captureState().anchor.page,
                     node->destination->anchor.page);
        QTest::keyClick(search, Qt::Key_Escape);
        QVERIFY(search->text().isEmpty());
        tab->view()->fitWidth();
        for (int width : {1080, 973, 972, 811, 812, 1080}) {
            window->resize(width, 760);
            QTest::qWait(40);
            auto *nativeView = native(tab->view());
            auto *scroll = scrollSurface(nativeView);
            QTRY_VERIFY(nativeView.documentView.frame.size.width <=
                        scroll.contentView.bounds.size.width + 1);
            QCOMPARE(tab->captureState().zoom.mode, ZoomMode::FitWidth);
        }
        tab->view()->setZoom({ZoomMode::FitPage, 1});
        QTRY_COMPARE(tab->captureState().zoom.mode, ZoomMode::FitPage);
        tab->view()->setZoom({ZoomMode::Manual, 1.25});
        QTRY_VERIFY(std::abs(tab->view()->scaleFactor() - 1.25) < .01);
        tab->setAppearance(AppearanceMode::Inverted);
        QTRY_VERIFY(pageIsInverted(native(tab->view())));
        tab->setAppearance(AppearanceMode::Normal);
        QTRY_VERIFY(!pageIsInverted(native(tab->view())));
        QVERIFY(source.open(QIODevice::ReadOnly));
        QCOMPARE(QCryptographicHash::hash(source.readAll(),
                                          QCryptographicHash::Sha256),
                 hash);
    }
    void largeDocumentLifecycle() {
        const auto sourcePath = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
        if (sourcePath.isEmpty())
            QSKIP("Set MYPDFVIEWER_TEST_PDF to a large PDF for this opt-in "
                  "check.");
        QFile source(sourcePath);
        QVERIFY2(source.open(QIODevice::ReadOnly),
                 qPrintable(source.errorString()));
        const auto bytes = source.readAll();
        const auto sourceHash =
            QCryptographicHash::hash(bytes, QCryptographicHash::Sha256);
        source.close();
        QTemporaryDir temp;
        const auto path = temp.filePath("manual.pdf");
        QFile copy(path);
        QVERIFY(copy.open(QIODevice::WriteOnly));
        QCOMPARE(copy.write(bytes), bytes.size());
        copy.close();
        auto &app = *application_;
        auto *first = app.openFile(path);
        QVERIFY(first->isLoaded());
        auto document = first->document();
        QVERIFY(document->revision->pageCount() > 100);
        const int pageCount = document->revision->pageCount();
        first->restoreState(
            {{68, {0, .2}}, {ZoomMode::Manual, 1.5}, AppearanceMode::Inverted});
        auto *second = app.duplicateTab(first);
        auto *window = app.createWindow();
        QVERIFY(app.transferTab(second, window));
        second = window->activeTab();
        second->restoreState(
            {{99, {}}, {ZoomMode::FitWidth, 1}, AppearanceMode::Normal});
        QTRY_VERIFY(first->view()->isReady());
        QTRY_VERIFY(second->view()->isReady());
        const auto retained = document->revision;
        QVERIFY(copy.open(QIODevice::WriteOnly | QIODevice::Truncate));
        copy.write("partial update");
        copy.close();
        QTRY_VERIFY(!document->error.isEmpty());
        QCOMPARE(first->view()->revision(), retained);
        QCOMPARE(second->view()->revision(), retained);
        QSaveFile replacement(path);
        QVERIFY(replacement.open(QIODevice::WriteOnly));
        QCOMPARE(replacement.write(bytes), bytes.size());
        QVERIFY(replacement.commit());
        QTRY_VERIFY_WITH_TIMEOUT(document->revision != retained, 10000);
        QCOMPARE(document->revision->pageCount(), pageCount);
        QTRY_VERIFY(first->view()->isReady());
        QTRY_VERIFY(second->view()->isReady());
        QTRY_COMPARE(first->captureState().anchor.page, 68);
        QTRY_COMPARE(second->captureState().anchor.page, 99);
        QCOMPARE(first->captureState().zoom.factor, 1.5);
        QCOMPARE(first->captureState().appearance, AppearanceMode::Inverted);
        QCOMPARE(second->captureState().zoom.mode, ZoomMode::FitWidth);
        QCOMPARE(second->captureState().appearance, AppearanceMode::Normal);
        QVERIFY(copy.open(QIODevice::ReadOnly));
        QCOMPARE(QCryptographicHash::hash(copy.readAll(),
                                          QCryptographicHash::Sha256),
                 sourceHash);
        QVERIFY2(source.open(QIODevice::ReadOnly),
                 qPrintable(source.errorString()));
        QCOMPARE(QCryptographicHash::hash(source.readAll(),
                                          QCryptographicHash::Sha256),
                 sourceHash);
    }
    void keyboard() {
        QTemporaryDir temp;
        const QString path = temp.filePath("keys.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture());
        file.close();
        auto &controller = *application_;
        MainWindow &window = *controller.createWindow();
        window.show();
        window.activateWindow();
        window.raise();
        QVERIFY(window.openFile(path));
        auto *view = window.findChild<PdfView *>();
        QVERIFY(view);
        QTRY_VERIFY(view->isReady());
        activateNativeWindow(&window);
        QTRY_VERIFY(window.isActiveWindow());
        PDFView *pdf = native(view);
        QVERIFY(pdf);
        view->focusDocument();
        pdf.currentSelection =
            [[pdf.document pageAtIndex:0] selectionForRange:NSMakeRange(0, 7)];
        [[NSPasteboard generalPasteboard] clearContents];
        auto key = [&](NSString *text, unsigned short code) {
            NSEvent *event =
                [NSEvent keyEventWithType:NSEventTypeKeyDown
                                       location:NSZeroPoint
                                  modifierFlags:NSEventModifierFlagCommand
                                      timestamp:0
                                   windowNumber:pdf.window.windowNumber
                                        context:nil
                                     characters:text
                    charactersIgnoringModifiers:text
                                      isARepeat:NO
                                        keyCode:code];
            [NSApp sendEvent:event];
        };
        key(@"c", 8);
        QTRY_COMPARE(QString::fromNSString([[NSPasteboard generalPasteboard]
                         stringForType:NSPasteboardTypeString]),
                     QString("Adapter"));
        view->setScaleFactor(1.5);
        QTRY_COMPARE(view->scaleFactor(), 1.5);
        key(@"0", 29);
        QTRY_COMPARE(view->scaleFactor(), 1.0);
        auto *page = window.findChild<QLineEdit *>("pageEntry");
        page->setFocus();
        QTRY_VERIFY(page->hasFocus());
        clickLink(pdf, 0);
        QTRY_VERIFY(!page->hasFocus());
        QTRY_COMPARE(page->text(), QString("21"));
    }
    void middleClickOutline() {
        QTemporaryDir temp;
        const auto path = temp.filePath("outline.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture(true, 6));
        file.close();
        auto &app = *application_;
        auto *window = app.createWindow();
        auto *tab = app.openFile(path, window);
        QTRY_VERIFY(tab->view()->isReady());
        activateNativeWindow(window);
        QTRY_VERIFY(window->isActiveWindow());
        if (!tab->sidebarVisible()) tab->toggleSidebar();
        auto *tree = tab->findChild<QTreeView *>();
        auto *search = tab->findChild<QLineEdit *>();
        QVERIFY(tree);
        QVERIFY(search);
        search->setText("last");
        QTRY_COMPARE(tree->model()->rowCount(), 1);
        const auto index = tree->model()->index(0, 0);
        const auto selection = tree->currentIndex();
        const auto departure = tab->captureState();
        const auto count = window->tabs().size();
        const auto point = tree->visualRect(index).center();
        QVERIFY(tree->viewport()->rect().contains(point));

        // Releasing over empty space cancels the click.
        const QPoint empty(tree->viewport()->width() / 2,
                           tree->viewport()->height() - 2);
        QVERIFY(!tree->indexAt(empty).isValid());
        QTest::mousePress(tree->viewport(), Qt::MiddleButton, {}, point);
        QTest::mouseRelease(tree->viewport(), Qt::MiddleButton, {}, empty);
        QCOMPARE(window->tabs().size(), count);
        QTest::mouseClick(tree->viewport(), Qt::MiddleButton, {}, empty);
        QCOMPARE(window->tabs().size(), count);

        QTest::mouseClick(tree->viewport(), Qt::MiddleButton, {}, point);
        QTRY_COMPARE(window->tabs().size(), count + 1);
        auto *opened = window->activeTab();
        QVERIFY(opened != tab);
        QCOMPARE(opened->document(), tab->document());
        QTRY_VERIFY(opened->view()->isReady());
        QTRY_COMPARE(opened->view()->currentPage(), 4);
        QCOMPARE(tab->captureState().anchor.page, departure.anchor.page);
        QCOMPARE(tree->currentIndex(), selection);
    }

    void outlineExpansionMenu() {
        QString error;
        auto source = preparePdfDocumentBytes(fixture(), 1, error);
        QVERIFY2(source, qPrintable(error));
        QVector<OutlineNode> outline{
            {1,
             "Root",
             {},
             {{2,
               "Child",
               {},
               {{3, "Grandchild", {}, {{4, "Leaf", {}, {}}}}}}}},
            {5, "Other", {}, {{6, "Other leaf", {}, {}}}}};
        auto document = std::make_shared<DocumentRecord>();
        document->revision = std::make_shared<PdfDocument>(
            1, source->bytes(), source->pageLabels(), std::move(outline));
        document->outline = std::make_shared<OutlineModel>(document->revision);
        DocumentRegistry registry;
        TabController tab(document, registry);
        tab.resize(900, 700);
        tab.show();
        if (!tab.sidebarVisible()) tab.toggleSidebar();
        auto *tree = tab.findChild<QTreeView *>();
        QVERIFY(tree);
        QTRY_VERIFY(tab.view()->isReady());
        const auto root = tree->model()->index(0, 0);
        const auto child = tree->model()->index(0, 0, root);
        const auto grandchild = tree->model()->index(0, 0, child);
        const auto other = tree->model()->index(1, 0);
        tree->collapseAll();
        const auto point = tree->visualRect(root).center();
        for (bool expanded : {false, true}) {
            tree->setExpanded(root, expanded);
            QTest::mouseClick(tree->viewport(), Qt::RightButton, {}, point);
            QTest::mouseDClick(tree->viewport(), Qt::RightButton, {}, point);
            QCOMPARE(tree->isExpanded(root), expanded);
        }
        QTest::mouseClick(tree->viewport(), Qt::LeftButton, {}, point);
        QTest::mouseDClick(tree->viewport(), Qt::LeftButton, {}, point);
        QVERIFY(!tree->isExpanded(root));
        auto openMenu = [&](const QModelIndex &index) {
            const auto at = tree->visualRect(index).center();
            QContextMenuEvent event(QContextMenuEvent::Mouse, at,
                                    tree->viewport()->mapToGlobal(at));
            QApplication::sendEvent(tree->viewport(), &event);
            return tree->findChild<QMenu *>();
        };
        auto trigger = [](QMenu *menu, int action) {
            menu->actions()[action]->trigger();
            menu->close();
            QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
        };
        auto *menu = openMenu(root);
        QVERIFY(menu);
        QCOMPARE(menu->actions()[0]->text(), QString("Expand section"));
        trigger(menu, 0);
        QVERIFY(tree->isExpanded(root));
        QVERIFY(!tree->isExpanded(child));
        menu = openMenu(root);
        QCOMPARE(menu->actions()[0]->text(), QString("Collapse section"));
        QCOMPARE(menu->actions()[1]->text(), QString("Expand subsections"));
        QCOMPARE(menu->actions()[2]->text(), QString("Collapse subsections"));
        tree->setExpanded(root, false);
        QVERIFY(!tree->isExpanded(root));
        trigger(menu, 1);
        QVERIFY(tree->isExpanded(root));
        QVERIFY(tree->isExpanded(child));
        QVERIFY(tree->isExpanded(grandchild));
        QVERIFY(!tree->isExpanded(other));
        trigger(openMenu(root), 2);
        QVERIFY(tree->isExpanded(root));
        QVERIFY(!tree->isExpanded(child));
        QVERIFY(!tree->isExpanded(grandchild));
        menu = openMenu(child);
        QVERIFY(menu->actions()[0]->isEnabled());
        trigger(menu, 0);
        const auto leaf = tree->model()->index(0, 0, grandchild);
        tree->expand(grandchild);
        menu = openMenu(leaf);
        QVERIFY(menu);
        for (int action = 0; action < 3; ++action)
            QVERIFY(!menu->actions()[action]->isEnabled());
        QVERIFY(menu->actions()[3]->isSeparator());
        QCOMPARE(menu->actions()[4]->text(), QString("Expand all"));
        QCOMPARE(menu->actions()[5]->text(), QString("Collapse all"));
        QVERIFY(menu->actions()[4]->isEnabled());
        QVERIFY(menu->actions()[5]->isEnabled());
        trigger(menu, 4);
        for (const auto &index : {root, child, grandchild, other})
            QVERIFY(tree->isExpanded(index));
        trigger(openMenu(leaf), 5);
        for (const auto &index : {root, child, grandchild, other})
            QVERIFY(!tree->isExpanded(index));
        auto *pdf = native(tab.view());
        QVERIFY(pdf);
        const auto at = [pdf convertPoint:NSMakePoint(100, 100) toView:nil];
        for (const auto type :
             {NSEventTypeLeftMouseDown, NSEventTypeRightMouseDown,
              NSEventTypeOtherMouseDown}) {
            menu = openMenu(root);
            QVERIFY(menu);
            QTRY_VERIFY(menu->isVisible());
            QVERIFY(QApplication::activePopupWidget() == menu);
            NSEvent *press = [NSEvent
                mouseEventWithType:type
                          location:at
                     modifierFlags:0
                         timestamp:NSProcessInfo.processInfo.systemUptime
                      windowNumber:pdf.window.windowNumber
                           context:nil
                       eventNumber:1
                        clickCount:1
                          pressure:1];
            QPointer<QMenu> popup(menu);
            [NSApp sendEvent:press];
            QTRY_VERIFY(!popup || !popup->isVisible());
            QVERIFY(!QApplication::activePopupWidget());
            QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
        }
    }

    void outlineFollowsReading() {
        // The contents panel selects the section at the reading position and
        // reveals it: a matching section nested under a collapsed branch is
        // invisible until its ancestors open, and QTreeView cannot scroll to
        // it.
        QTemporaryDir temp;
        auto path = temp.filePath("outline.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        // Six pages, so the reading position can pass the last section.
        file.write(fixture(true, 6));
        file.close();
        auto &app = *application_;
        auto *window = app.createWindow();
        auto *tab = app.openFile(path, window);
        auto *view = tab->view();
        QTRY_VERIFY(view->isReady());
        activateNativeWindow(window);
        QTRY_VERIFY(window->isActiveWindow());
        if (!tab->sidebarVisible()) tab->toggleSidebar();
        auto *tree = tab->findChild<QTreeView *>();
        QVERIFY(tree);
        // The fixture's sections start at page 1, nested under a collapsed
        // branch, and the first page belongs to none of them.
        const auto branch = tree->model()->index(0, 0);
        QVERIFY(branch.isValid());
        QCOMPARE(branch.data().toString(), QString("Last section"));
        QVERIFY(!tree->isExpanded(branch));
        QVERIFY(!tree->currentIndex().isValid());

        tab->restoreState(
            {{1, {0, 0}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
        QTRY_COMPARE_WITH_TIMEOUT(tab->captureState().anchor.page, 1, 5000);
        QTRY_VERIFY_WITH_TIMEOUT(tree->currentIndex().isValid(), 5000);
        const auto nested = tree->currentIndex();
        QCOMPARE(nested.data().toString(), QString("Second section"));
        QVERIFY2(tree->isExpanded(tree->model()->index(0, 0)),
                 "the matching branch must be revealed");
        QVERIFY2(!tree->visualRect(nested).isEmpty(),
                 "the matching section must be visible in the sidebar");

        // A wheel scroll moves the selection with the page.
        auto *pdf = native(view);
        const NSPoint center =
            [pdf convertPoint:NSMakePoint(NSMidX(pdf.visibleRect),
                                          NSMidY(pdf.visibleRect))
                       toView:nil];
        auto wheel = [&](int pixels) {
            CGEventRef event = CGEventCreateScrollWheelEvent(
                nullptr, kCGScrollEventUnitPixel, 1, pixels);
            CGEventSetLocation(event, NSPointToCGPoint([pdf.window
                                          convertPointToScreen:center]));
            [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:event]];
            CFRelease(event);
        };
        for (int i = 0; i < 12; ++i) {
            wheel(-800);
            QTest::qWait(12);
        }
        QTRY_VERIFY_WITH_TIMEOUT(tab->captureState().anchor.page > 3, 5000);
        QTRY_COMPARE_WITH_TIMEOUT(tree->currentIndex().data().toString(),
                                  QString("Last section"), 5000);
        QVERIFY(!tree->visualRect(tree->currentIndex()).isEmpty());

        for (int i = 0; i < 12; ++i) {
            wheel(800);
            QTest::qWait(12);
        }
        QTRY_COMPARE_WITH_TIMEOUT(tab->captureState().anchor.page, 0, 5000);
        QTRY_VERIFY_WITH_TIMEOUT(!tree->currentIndex().isValid(), 5000);
    }
    void readingNavigation() {
        QTemporaryDir temp;
        auto path = temp.filePath("reading.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture());
        file.close();
        const auto hash =
            QCryptographicHash::hash(fixture(), QCryptographicHash::Sha256);
        auto &app = *application_;
        auto *window = app.createWindow();
        auto *tab = app.openFile(path, window);
        auto *view = tab->view();
        QTRY_VERIFY(view->isReady());
        activateNativeWindow(window);
        QTRY_VERIFY(window->isActiveWindow());
        auto *search = tab->findChild<QLineEdit *>();
        auto *tree = tab->findChild<QTreeView *>();
        auto *entry = window->findChild<QLineEdit *>("pageEntry");
        auto action = [window](const QString &title) -> QAction * {
            for (auto *a : window->findChildren<QAction *>())
                if (a->text() == title) return a;
            return nullptr;
        };
        view->setScaleFactor(1.6);
        QTRY_COMPARE(view->scaleFactor(), 1.6);
        tab->restoreState(
            {{0, {0, .25}}, {ZoomMode::Manual, 1.6}, AppearanceMode::Normal});
        QTRY_VERIFY(std::abs(tab->captureState().anchor.position.y() - .25) <
                    .02);
        const auto departure = tab->captureState();
        // Native ordinary links go through application history.
        clickLink(native(view), 0);
        QTRY_COMPARE(view->currentPage(), 4);
        QVERIFY(tab->canBack());
        sendKey(
            native(view),
            [NSString stringWithFormat:@"%C", (unichar)NSLeftArrowFunctionKey],
            [NSString stringWithFormat:@"%C", (unichar)NSLeftArrowFunctionKey],
            123, NSEventModifierFlagCommand | NSEventModifierFlagOption);
        QTRY_COMPARE(view->currentPage(), 1);
        QTRY_VERIFY(std::abs(tab->captureState().anchor.position.y() -
                             departure.anchor.position.y()) < .02);
        sendKey(
            native(view),
            [NSString stringWithFormat:@"%C", (unichar)NSRightArrowFunctionKey],
            [NSString stringWithFormat:@"%C", (unichar)NSRightArrowFunctionKey],
            124, NSEventModifierFlagCommand | NSEventModifierFlagOption);
        QTRY_COMPARE(view->currentPage(), 4);
        view->setAppearanceMode(AppearanceMode::Inverted);
        view->setInverted(true);
        tab->back();
        QTRY_COMPARE(view->currentPage(), 1);
        QCOMPARE(tab->captureState().appearance, AppearanceMode::Inverted);
        // Filtering selects without navigating. Keyboard Enter activates.
        sendKey(native(view), @"f", @"f", 3, NSEventModifierFlagCommand);
        QTRY_VERIFY(search->hasFocus());
        QTest::keyClicks(search, "last");
        QCOMPARE(tree->model()->rowCount(), 1);
        QCOMPARE(view->currentPage(), 1);
        QTest::keyClick(search, Qt::Key_Down);
        QVERIFY(tree->hasFocus());
        QTest::keyClick(tree, Qt::Key_Return);
        QTRY_COMPARE(view->currentPage(), 4);
        QVERIFY(!tab->canForward());
        QTest::keyClick(tree, Qt::Key_Escape);
        QVERIFY(search->text().isEmpty());
        const auto searchTop = search->geometry().top();
        const auto searchHeight = search->height();
        tab->focusOutlineSearch();
        QTRY_VERIFY(search->hasFocus());
        search->setText("section unwanted suffix");
        search->setCursorPosition(7);
        sendKey(native(view), @"k", @"k", 40, NSEventModifierFlagControl);
        QTRY_COMPARE(search->text(), QString("section"));
        QTest::keyClick(search, Qt::Key_Z, Qt::ControlModifier);
        QCOMPARE(search->text(), QString("section unwanted suffix"));
        search->setText("no matching entry");
        QCOMPARE(tree->model()->rowCount(), 0);
        QCoreApplication::processEvents();
        QCOMPARE(search->geometry().top(), searchTop);
        QCOMPARE(search->height(), searchHeight);
        QLabel *emptyMessage = nullptr;
        for (auto *label : tab->findChildren<QLabel *>())
            if (label->text() == "No matching contents") emptyMessage = label;
        QVERIFY(emptyMessage && emptyMessage->isVisible());
        QVERIFY(emptyMessage->geometry().top() <= 1);
        QVERIFY(!tree->isVisible());
        search->clear();
        search->setText("section");
        tab->focusOutlineSearch();
        auto down =
            [NSString stringWithFormat:@"%C", (unichar)NSDownArrowFunctionKey];
        auto postKey = [&](NSString *text, unsigned short code) {
            auto event =
                [NSEvent keyEventWithType:NSEventTypeKeyDown
                                       location:NSZeroPoint
                                  modifierFlags:0
                                      timestamp:0
                                   windowNumber:native(view).window.windowNumber
                                        context:nil
                                     characters:text
                    charactersIgnoringModifiers:text
                                      isARepeat:NO
                                        keyCode:code];
            [NSApp postEvent:event atStart:NO];
            QCoreApplication::processEvents();
        };
        postKey(down, 125);
        postKey(down, 125);
        postKey(@"\r", 36);
        QTRY_COMPARE(view->currentPage(), 2);
        search->clear();
        // Page field accepts labels and explicit physical pages; invalid input
        // stays put.
        entry->setFocus();
        entry->setText("ii");
        QTest::keyClick(entry, Qt::Key_Return);
        QTRY_COMPARE(view->currentPage(), 2);
        entry->setFocus();
        entry->setText("#3");
        QTest::keyClick(entry, Qt::Key_Return);
        QTRY_COMPARE(view->currentPage(), 3);
        entry->setFocus();
        entry->setText("missing");
        QTest::keyClick(entry, Qt::Key_Return);
        QCOMPARE(view->currentPage(), 3);
        QCOMPARE(entry->text(), QString("missing"));
        view->focusDocument();
        // Fit modes survive a resize; native zoom turns the mode into Manual.
        action("Fit page")->trigger();
        QTRY_COMPARE(view->captureState().zoom.mode, ZoomMode::FitPage);
        auto scale = view->scaleFactor();
        window->resize(900, 650);
        QTRY_VERIFY(std::abs(view->scaleFactor() - scale) > .01);
        QCOMPARE(view->captureState().zoom.mode, ZoomMode::FitPage);
        action("Fit width")->trigger();
        QTRY_COMPARE(view->captureState().zoom.mode, ZoomMode::FitWidth);
        scale = view->scaleFactor();
        window->resize(1200, 850);
        QTRY_VERIFY(std::abs(view->scaleFactor() - scale) > .01);
        QCOMPARE(view->captureState().zoom.mode, ZoomMode::FitWidth);
        native(view).scaleFactor = 1.33;
        QTRY_COMPARE(view->captureState().zoom.mode, ZoomMode::Manual);
        // Duplicates start with independent history; transfers retain it and
        // the filter.
        search->setText("section");
        tree->collapseAll();
        auto *duplicate = app.duplicateTab(tab);
        QVERIFY(!duplicate->canBack());
        QVERIFY(tab->canBack());
        auto id = tab->id();
        auto *other = app.createWindow();
        QVERIFY(app.transferTab(tab, other));
        tab = other->activeTab();
        QCOMPARE(tab->id(), id);
        QVERIFY(tab->canBack());
        QCOMPARE(tab->findChild<QLineEdit *>()->text(), QString("section"));
        auto *transferredTree = tab->findChild<QTreeView *>();
        QVERIFY(!transferredTree->isExpanded(
            transferredTree->model()->index(0, 0)));
        auto noOutlinePath = temp.filePath("no-outline.pdf");
        QFile noOutlineFile(noOutlinePath);
        QVERIFY(noOutlineFile.open(QIODevice::WriteOnly));
        noOutlineFile.write(fixture(false));
        noOutlineFile.close();
        auto *emptyOutline = app.openFile(noOutlinePath, other);
        QTRY_VERIFY(emptyOutline->view()->isReady());
        QVERIFY(emptyOutline->document()->revision->outline().isEmpty());
        bool showsEmpty = false;
        for (auto *label : emptyOutline->findChildren<QLabel *>())
            if (label->text() == "This PDF has no table of contents" &&
                label->isVisible())
                showsEmpty = true;
        QVERIFY(showsEmpty);
        QVERIFY(file.open(QIODevice::ReadOnly));
        QCOMPARE(QCryptographicHash::hash(file.readAll(),
                                          QCryptographicHash::Sha256),
                 hash);
    }
    void fileDropOverPdfPane() {
        QTemporaryDir temp;
        const auto firstPath = temp.filePath("first.pdf");
        const auto secondPath = temp.filePath("second file.pdf");
        const auto bytes = fixture();
        for (const auto &path : {firstPath, secondPath}) {
            QFile file(path);
            QVERIFY(file.open(QIODevice::WriteOnly));
            QCOMPARE(file.write(bytes), bytes.size());
        }
        auto *window = application_->createWindow();
        auto *first = application_->openFile(firstPath, window);
        QVERIFY(first->isLoaded());
        QTRY_VERIFY(first->view()->isReady());

        PDFView *pdf = native(first->view());
        QVERIFY(pdf);
        NSView *host = pdf.superview;
        QVERIFY([host.registeredDraggedTypes
            containsObject:NSPasteboardTypeFileURL]);
        QCOMPARE(pdf.registeredDraggedTypes.count, NSUInteger{0});
        FileDropPayload *payload = [FileDropPayload new];
        payload.draggingPasteboard = [NSPasteboard pasteboardWithUniqueName];
        const auto release =
            qScopeGuard([&] { [payload.draggingPasteboard releaseGlobally]; });
        QVERIFY(([payload.draggingPasteboard writeObjects:@[
            [NSURL fileURLWithPath:secondPath.toNSString()],
            [NSURL fileURLWithPath:temp.path().toNSString() isDirectory:YES]
        ]]));
        auto drop = (id<NSDraggingInfo>)payload;
        QCOMPARE([host draggingEntered:drop], NSDragOperationCopy);
        QCOMPARE([host draggingUpdated:drop], NSDragOperationCopy);
        QVERIFY([host prepareForDragOperation:drop]);
        QVERIFY([host performDragOperation:drop]);
        QCOMPARE(window->tabs().size(), 2);
        QCOMPARE(window->tabs().first(), first);
        QVERIFY(window->activeTab()->isLoaded());
        QCOMPARE(window->activeTab()->document()->path,
                 QFileInfo(secondPath).canonicalFilePath());
    }
    void applicationShell() {
        QTemporaryDir temp;
        auto write = [&](const QString &name) {
            auto path = temp.filePath(name);
            QFile file(path);
            if (!file.open(QIODevice::WriteOnly)) return QString();
            file.write(fixture());
            return path;
        };
        const auto firstPath = write("first.pdf");
        const auto secondPath = write("second.pdf");
        QVERIFY(!firstPath.isEmpty());
        QVERIFY(!secondPath.isEmpty());
        auto &app = *application_;
        auto *window = app.createWindow();
        activateNativeWindow(window);
        QTRY_VERIFY(window->isActiveWindow());
        auto *source = app.openFile(firstPath, window);
        QVERIFY(source->isLoaded());
        QTRY_VERIFY(source->view()->isReady());
        auto *browse = window->findChild<QAction *>("browseTool");
        auto *selectText = window->findChild<QAction *>("selectTextTool");
        QVERIFY(browse);
        QVERIFY(selectText);
        QVERIFY(browse->isChecked());
        selectText->trigger();
        QVERIFY(selectText->isChecked());
        QVERIFY(!browse->isChecked());
        browse->trigger();
        QVERIFY(browse->isChecked());
        QVERIFY(!selectText->isChecked());
        source->restoreState({{1, {0, 0.32}},
                              {ZoomMode::Manual, 1.7},
                              AppearanceMode::Inverted});
        QTRY_COMPARE(source->view()->currentPage(), 2);
        QTRY_COMPARE(source->view()->scaleFactor(), 1.7);
        auto originalState = source->captureState();
        PDFDocument *nativeSource = native(source->view()).document;
        QVERIFY(nativeSource);
        auto *duplicate = app.duplicateTab(source);
        QVERIFY(duplicate);
        QCOMPARE(window->tabs(), QList<TabController *>({source, duplicate}));
        QCOMPARE(window->activeTab(), duplicate);
        QVERIFY(source->id() != duplicate->id());
        QCOMPARE(source->document(), duplicate->document());
        QCOMPARE(source->view()->revision(), duplicate->view()->revision());
        QTRY_VERIFY(duplicate->view()->isReady());
        QTRY_COMPARE(duplicate->view()->currentPage(), 2);
        QCOMPARE(duplicate->captureState().appearance,
                 AppearanceMode::Inverted);
        QCOMPARE(duplicate->captureState().zoom.factor, 1.7);
        QVERIFY(native(duplicate->view()).document != nativeSource);
        QVERIFY((duplicate->captureState().anchor.position -
                 originalState.anchor.position)
                    .manhattanLength() < 0.02);
        duplicate->view()->goToPage(4);
        duplicate->view()->setScaleFactor(1.25);
        QTRY_COMPARE(duplicate->view()->currentPage(), 4);
        QTRY_COMPARE(duplicate->view()->scaleFactor(), 1.25);
        QCOMPARE(source->view()->currentPage(), 2);
        QCOMPARE(source->view()->scaleFactor(), 1.7);

        // Inactive native notifications must not overwrite active controls.
        auto *page = window->findChild<QLineEdit *>("pageEntry");
        auto *zoom = window->findChild<QDoubleSpinBox *>();
        QTRY_COMPARE(page->text(), QString("21"));
        source->view()->setScaleFactor(2.0);
        QCoreApplication::processEvents();
        QCOMPARE(page->text(), QString("21"));
        QCOMPARE(zoom->value(), 125.0);
        window->selectTab(source);
        QTRY_COMPARE(page->text(), QString("ii"));
        QTRY_COMPARE(zoom->value(), 200.0);
        activateNativeWindow(window);
        QTRY_VERIFY(window->isActiveWindow());
        page->setFocus();
        QTRY_VERIFY(page->hasFocus());
        window->selectTab(duplicate);
        QTRY_VERIFY(!page->hasFocus());
        QCOMPARE(page->text(), QString("21"));
        QCOMPARE(zoom->value(), 125.0);

        // Every open route shares identity and most-recent-view selection.
        const auto alias = temp.filePath("alias.pdf");
        QVERIFY(QFile::link(firstPath, alias));
        QCOMPARE(app.openFile(alias), duplicate);
        window->selectTab(source);
        QFileOpenEvent finder(alias);
        QVERIFY(QCoreApplication::sendEvent(qApp, &finder));
        QCOMPARE(window->activeTab(), source);
        QCOMPARE(window->tabs().size(), 2);
        auto *other = app.openFile(secondPath, window);
        QCOMPARE(window->tabs(),
                 QList<TabController *>({source, other, duplicate}));
        auto *bar = window->findChild<QTabBar *>();
        bar->moveTab(1, 2);
        QCOMPARE(window->tabs(),
                 QList<TabController *>({source, duplicate, other}));
        window->selectTab(duplicate);

        // Transfer retains logical tab ID and state but replaces the NSView.
        const auto transferredId = duplicate->id();
        const auto transferredState = duplicate->captureState();
        QPointer<TabController> retired(duplicate);
        auto *second = app.createWindow();
        QVERIFY(app.transferTab(duplicate, second));
        QVERIFY(retired.isNull());
        auto *transferred = second->activeTab();
        QCOMPARE(transferred->id(), transferredId);
        QCOMPARE(transferred->document(), source->document());
        QTRY_VERIFY(transferred->view()->isReady());
        QTRY_COMPARE(transferred->view()->currentPage(), 4);
        QCOMPARE(transferred->captureState().zoom.factor,
                 transferredState.zoom.factor);
        QVERIFY((transferred->captureState().anchor.position -
                 transferredState.anchor.position)
                    .manhattanLength() < 0.02);
        QCOMPARE(app.openFile(firstPath, window), transferred);
        QCOMPARE(second->activeTab(), transferred);
        QCOMPARE(window->tabs().size(), 2);

        // Cmd-click creates and selects a destination tab without moving
        // source.
        window->selectTab(source);
        source->restoreState(
            {{0, {}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
        QTRY_COMPARE(source->view()->currentPage(), 1);
        auto departure = source->captureState();
        clickLink(native(source->view()), NSEventModifierFlagCommand);
        QCOMPARE(window->tabs().size(), 3);
        auto *destination = window->activeTab();
        QVERIFY(destination != source);
        QTRY_VERIFY(destination->view()->isReady());
        QTRY_COMPARE(destination->view()->currentPage(), 4);
        QCOMPARE(destination->view()->scaleFactor(), 1.5);
        QCOMPARE(source->captureState().anchor.page, departure.anchor.page);
        QCOMPARE(source->captureState().anchor.position,
                 departure.anchor.position);
        QCOMPARE(source->view()->scaleFactor(), departure.zoom.factor);

        // Selection commands must target the selected tab.
        auto findAction = [&](const QString &text) -> QAction * {
            for (auto *action : window->findChildren<QAction *>())
                if (action->text() == text) return action;
            return nullptr;
        };
        auto *previous = findAction("Select Previous Tab");
        QVERIFY(previous);
        previous->trigger();
        QCOMPARE(window->activeTab(), source);
        auto *selectThird = findAction("Select Tab 3");
        QVERIFY(selectThird);
        selectThird->trigger();
        QCOMPARE(window->activeTab(), other);
        // Real native shortcuts still reach Qt when PDFKit owns focus.
        window->selectTab(source);
        activateNativeWindow(window);
        QTRY_VERIFY(window->isActiveWindow());
        source->focusDocument();
        sendKey(native(source->view()), @"}", @"]", 30,
                NSEventModifierFlagCommand | NSEventModifierFlagShift);
        QTRY_COMPARE(window->activeTab(), destination);
        sendKey(native(destination->view()), @"1", @"1", 18,
                NSEventModifierFlagCommand);
        QTRY_COMPARE(window->activeTab(), source);
        // Closing via Cmd-W removes the active tab, preserving its neighbors.
        window->selectTab(destination);
        QPointer<TabController> closed(destination);
        sendKey(native(destination->view()), @"w", @"w", 13,
                NSEventModifierFlagCommand);
        QTRY_VERIFY(closed.isNull());
        QCOMPARE(window->tabs().size(), 2);
        // Moving the only tab closes its source window; the app stays alive.
        QPointer<MainWindow> oldWindow(second);
        QVERIFY(app.moveTabToNewWindow(transferred));
        QTRY_VERIFY(oldWindow.isNull());
        QCOMPARE(app.windows().size(), 2);
        QCOMPARE(app.openFile(firstPath)->id(), transferredId);
        // Recognize the same inode after a rename.
        const auto renamed = temp.filePath("renamed.pdf");
        QVERIFY(QFile::rename(firstPath, renamed));
        auto *same = app.openFile(renamed);
        QCOMPARE(same->id(), transferredId);
        QCOMPARE(same->document()->path,
                 QFileInfo(renamed).canonicalFilePath());
    }

    void failedOpenAndLifecycle() {
        QTemporaryDir temp;
        const auto path = temp.filePath("later.pdf");
        auto &app = *application_;
        auto *window = app.createWindow();
        activateNativeWindow(window);
        QTRY_VERIFY(window->isActiveWindow());
        auto *failed = app.openFile(path, window);
        QVERIFY(!failed->isLoaded());
        QVERIFY(!failed->error().isEmpty());
        QCOMPARE(app.openFile(path), failed);
        QCOMPARE(window->tabs().size(), 1);
        for (auto *action : window->findChildren<QAction *>())
            if (action->text() == "Duplicate Tab" || action->text() == "Copy" ||
                action->text() == "Zoom in")
                QVERIFY(!action->isEnabled());
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(fixture());
        file.close();
        failed->retry();
        QTRY_VERIFY(failed->isLoaded());
        QTRY_VERIFY(failed->view()->isReady());
        auto revision = failed->view()->revision();
        QVERIFY(QFile::remove(path));
        QCOMPARE(app.openFile(path), failed);
        QCOMPARE(failed->view()->revision(), revision);
        // Invalid opens create a visible error tab and preserve the good view.
        const auto invalidPath = temp.filePath("invalid.pdf");
        QFile invalid(invalidPath);
        QVERIFY(invalid.open(QIODevice::WriteOnly));
        invalid.write("invalid");
        invalid.close();
        auto *invalidTab = app.openFile(invalidPath, window);
        QVERIFY(!invalidTab->isLoaded());
        QCOMPARE(failed->view()->revision(), revision);
        window->closeTab(invalidTab);
        QCOMPARE(window->activeTab(), failed);
        // A close destroys queued callbacks safely. The app retains no PDF
        // bytes.
        std::weak_ptr<DocumentRecord> weak = failed->document();
        QPointer<MainWindow> retired(window);
        window->closeTab(failed);
        QTRY_VERIFY(retired.isNull());
        QVERIFY(weak.expired());
        QVERIFY(app.windows().isEmpty());
        QVERIFY(!qApp->quitOnLastWindowClosed());
        // Cocoa updates its active menu after the window-close notification.
        auto hasNewWindow = [] {
            for (NSMenuItem *root in NSApp.mainMenu.itemArray)
                for (NSMenuItem *item in root.submenu.itemArray)
                    if ([item.title isEqualToString:@"New Window"]) return true;
            return false;
        };
        QTRY_VERIFY(hasNewWindow());
        // Invoke the native menu key equivalent with no key window.
        sendKey(nil, @"n", @"n", 45, NSEventModifierFlagCommand);
        QTRY_COMPARE(app.windows().size(), 1);
        QPointer<MainWindow> emptyWindow(app.windows().first());
        emptyWindow->close();
        QTRY_VERIFY(emptyWindow.isNull());
        // Exercise the actual Dock-reopen delegate bridge while already active.
        [NSApp.delegate applicationShouldHandleReopen:NSApp
                                    hasVisibleWindows:NO];
        QTRY_COMPARE(app.windows().size(), 1);
        QVERIFY(app.windows().first()->tabs().isEmpty());
        app.reopen();
        QCOMPARE(app.windows().size(), 1);
    }

    void appearancePersistence() {
        QTemporaryDir temp;
        const auto path = temp.filePath("session.pdf");
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        const auto bytes = fixture();
        file.write(bytes);
        file.close();
        const auto data = temp.filePath("state");
        auto restart = [&] {
            application_.reset();
            application_ = std::make_unique<ApplicationController>();
            application_->startPersistence(data);
        };
        restart();
        auto *window = application_->windows().first();
        auto *tab = application_->openFile(path, window);
        QTRY_VERIFY(tab->view()->isReady());
        auto documentId = tab->document()->id;
        const auto tabId = tab->id();
        auto windowId = window->id();
        auto *hints = qApp->styleHints();
        auto originalScheme = hints->colorScheme();
        // Exercise Qt's platform appearance notification and inspect the actual
        // PDFKit page drawing, rather than only the stored mode.
        hints->setColorScheme(Qt::ColorScheme::Light);
        QTRY_COMPARE(hints->colorScheme(), Qt::ColorScheme::Light);
        tab->setAppearance(AppearanceMode::FollowSystem);
        QTRY_VERIFY(!pageIsInverted(native(tab->view())));
        tab->navigate({{1, {0, .3}}, ZoomState{ZoomMode::Manual, 1.4}});
        QTRY_COMPARE(tab->captureState().anchor.page, 1);
        const auto before = tab->captureState();
        hints->setColorScheme(Qt::ColorScheme::Dark);
        QTRY_COMPARE(hints->colorScheme(), Qt::ColorScheme::Dark);
        QTRY_VERIFY(pageIsInverted(native(tab->view())));
        QCOMPARE(native(tab->view()).contentFilters.count, NSUInteger(0));
        auto *scroll = scrollSurface(native(tab->view()));
        auto appearance =
            [scroll.effectiveAppearance bestMatchFromAppearancesWithNames:@[
                NSAppearanceNameAqua, NSAppearanceNameDarkAqua
            ]];
        QVERIFY([appearance isEqualToString:NSAppearanceNameDarkAqua]);
        QCOMPARE(tab->captureState().appearance, AppearanceMode::FollowSystem);
        QCOMPARE(tab->captureState().anchor.page, before.anchor.page);
        QVERIFY(
            QLineF(tab->captureState().anchor.position, before.anchor.position)
                .length() < .02);
        QVERIFY(std::abs(tab->captureState().zoom.factor - before.zoom.factor) <
                .01);
        auto *duplicate = application_->duplicateTab(tab);
        QTRY_VERIFY(duplicate->view()->isReady());
        duplicate->setAppearance(AppearanceMode::Normal);
        QTRY_VERIFY(!pageIsInverted(native(duplicate->view())));
        hints->setColorScheme(Qt::ColorScheme::Light);
        QTRY_COMPARE(hints->colorScheme(), Qt::ColorScheme::Light);
        duplicate->setAppearance(AppearanceMode::Inverted);
        QTRY_VERIFY(pageIsInverted(native(duplicate->view())));
        duplicate->navigate({{3, {0, .2}}, ZoomState{ZoomMode::FitPage, 1}});
        QTRY_COMPARE(duplicate->captureState().anchor.page, 3);
        duplicate->focusOutlineSearch();
        auto *search = duplicate->findChild<QLineEdit *>();
        search->setText("Second");
        duplicate->toggleSidebar();
        const auto duplicateId = duplicate->id();
        auto *second = application_->createWindow();
        QVERIFY(application_->transferTab(duplicate, second));
        duplicate = second->activeTab();
        QTRY_VERIFY(duplicate->view()->isReady());
        second->resize(930, 710);
        QVERIFY(application_->checkpoint());
        restart();
        QCOMPARE(application_->windows().size(), 2);
        window = application_->windows()[0];
        second = application_->windows()[1];
        QCOMPARE(window->id(), windowId);
        QCOMPARE(window->tabs().size(), 1);
        tab = window->activeTab();
        duplicate = second->activeTab();
        QCOMPARE(tab->id(), tabId);
        QCOMPARE(tab->document()->id, documentId);
        QCOMPARE(duplicate->id(), duplicateId);
        QCOMPARE(duplicate->document(), tab->document());
        QTRY_VERIFY(duplicate->view()->isReady());
        QCOMPARE(tab->captureState().appearance, AppearanceMode::FollowSystem);
        QCOMPARE(duplicate->captureState().appearance,
                 AppearanceMode::Inverted);
        QTRY_COMPARE(duplicate->captureState().anchor.page, 3);
        QCOMPARE(duplicate->captureState().zoom.mode, ZoomMode::FitPage);
        QCOMPARE(duplicate->captureReading().sidebar["filter"].toString(),
                 QString("Second"));
        QVERIFY(!duplicate->sidebarVisible());
        QCOMPARE(second->size(), QSize(930, 710));
        QVERIFY(!duplicate->canBack()); // History is session-memory only.
        // The most recently active view wins even if an older duplicate closes
        // last.
        second->selectTab(duplicate);
        window->closeTab(tab);
        second->closeTab(duplicate);
        QVERIFY(application_->checkpoint());
        auto *reopened = application_->openFile(path);
        QTRY_VERIFY(reopened->view()->isReady());
        QTRY_COMPARE(reopened->captureState().anchor.page, 3);
        QCOMPARE(reopened->captureState().appearance, AppearanceMode::Inverted);
        QCOMPARE(reopened->document()->id, documentId);
        // Quit checkpoint happens before teardown; a later empty snapshot
        // cannot replace it.
        application_->prepareQuit();
        for (auto *w : application_->windows())
            w->close();
        QCoreApplication::sendPostedEvents(nullptr, QEvent::DeferredDelete);
        QVERIFY(!application_->checkpoint());
        QVERIFY(QFile::rename(path, temp.filePath("moved.pdf")));
        restart();
        QCOMPARE(application_->windows().size(), 1);
        auto *missing = application_->windows().first()->activeTab();
        QVERIFY(missing && !missing->isLoaded());
        QCOMPARE(missing->captureState().anchor.page, 3);
        auto *missingCopy =
            new TabController(missing->document(), application_->registry());
        missingCopy->restoreReading(missing->captureReading());
        application_->windows().first()->insertTab(missingCopy);
        QVERIFY(application_->registry().relocate(missing->document(),
                                                  temp.filePath("moved.pdf")));
        QVERIFY(missing->isLoaded());
        QVERIFY(missingCopy->isLoaded());
        QTRY_VERIFY(missing->view()->isReady());
        QTRY_COMPARE(missing->captureState().anchor.page, 3);
        QCOMPARE(missing->captureState().appearance, AppearanceMode::Inverted);
        QCOMPARE(missing->captureReading().sidebar["filter"].toString(),
                 QString("Second"));
        QFile unchanged(temp.filePath("moved.pdf"));
        QVERIFY(unchanged.open(QIODevice::ReadOnly));
        QCOMPARE(unchanged.readAll(), bytes);
        hints->setColorScheme(originalScheme);
    }

    void restorationRecovery() {
        QTemporaryDir temp;
        const auto path = temp.filePath("visible.pdf");
        QFile pdf(path);
        QVERIFY(pdf.open(QIODevice::WriteOnly));
        pdf.write(fixture());
        pdf.close();
        const auto otherPath = temp.filePath("inactive.pdf");
        QFile other(otherPath);
        QVERIFY(other.open(QIODevice::WriteOnly));
        other.write(fixture());
        other.close();
        const auto missingPath = temp.filePath("missing.pdf");
        SessionState seed;
        SavedDocument visible{QUuid::createUuid(), path, 0, 0, {}, 8};
        SavedDocument inactive{QUuid::createUuid(), otherPath, 0, 0, {}, 4};
        SavedDocument missing{QUuid::createUuid(), missingPath, 0, 0, {}, 2};
        SavedTab a{QUuid::createUuid(), visible.id, {}, 5};
        SavedTab b{
            QUuid::createUuid(),
            inactive.id,
            {{{1, {0, .3}}, {ZoomMode::Manual, 1.8}, AppearanceMode::Normal},
             {}},
            4};
        SavedTab c{
            QUuid::createUuid(),
            visible.id,
            {{{2, {}}, {ZoomMode::FitWidth, 1}, AppearanceMode::Inverted}, {}},
            8};
        SavedTab d{
            QUuid::createUuid(),
            missing.id,
            {{{1, {}}, {ZoomMode::Manual, 1.5}, AppearanceMode::Normal}, {}},
            2};
        seed.documents = {visible, inactive, missing};
        seed.windows = {{QUuid::createUuid(),
                         {100000, 100000, 900, 700},
                         false,
                         c.id,
                         {a, b, c, d}}};
        const auto data = temp.filePath("state");
        StateStore store(data);
        QString error;
        QVERIFY(store.write(seed, error));
        application_.reset();
        application_ = std::make_unique<ApplicationController>();
        application_->startPersistence(data);
        auto *window = application_->windows().first();
        auto tabs = window->tabs();
        QCOMPARE(tabs.size(), 4);
        QCOMPARE(tabs[0]->id(), a.id);
        QCOMPARE(tabs[1]->id(), b.id);
        QCOMPARE(tabs[2]->id(), c.id);
        QCOMPARE(tabs[3]->id(), d.id);
        QCOMPARE(window->activeTab(), tabs[2]);
        QVERIFY(!tabs[1]->view());
        QVERIFY(!tabs[1]->document()->loadAttempted);
        QVERIFY(!tabs[3]->view());
        QVERIFY(!tabs[3]->document()->loadAttempted);
        QVERIFY(QGuiApplication::primaryScreen()->availableGeometry().contains(
            window->geometry().center()));
        QTRY_VERIFY(tabs[2]->view()->isReady());
        QTRY_COMPARE(tabs[2]->captureState().anchor.page, 2);
        // Finder/CLI opens use the same identity and choose the latest
        // duplicate.
        QCOMPARE(application_->openFile(path), tabs[2]);
        window->selectTab(tabs[1]);
        QTRY_VERIFY(tabs[1]->isLoaded());
        QTRY_VERIFY(tabs[1]->view()->isReady());
        QTRY_COMPARE(tabs[1]->captureState().anchor.page, 1);
        window->selectTab(tabs[3]);
        QVERIFY(!tabs[3]->isLoaded());
        QVERIFY(tabs[3]->document()->loadAttempted);
        QCOMPARE(tabs[3]->captureState().anchor.page, 1);
        QFile recover(missingPath);
        QVERIFY(recover.open(QIODevice::WriteOnly));
        recover.write(fixture());
        recover.close();
        tabs[3]->retry();
        QTRY_VERIFY(tabs[3]->isLoaded());
        QTRY_VERIFY(tabs[3]->view()->isReady());
        QTRY_COMPARE(tabs[3]->captureState().anchor.page, 1);
        // A checkpoint must retain a requested jump even before PDFKit applies
        // its queued update (for example when the user immediately quits).
        tabs[3]->navigate({{2, {0, .2}}, ZoomState{ZoomMode::Manual, 1.2}});
        QVERIFY(application_->checkpoint());
        auto pending = store.read(error);
        QCOMPARE(pending.windows[0].tabs[3].reading.view.anchor.page, 2);
        QTRY_COMPARE(tabs[3]->captureState().anchor.page, 2);
        // The debounce writes an orderly checkpoint without explicit flushing.
        tabs[3]->setAppearance(AppearanceMode::Inverted);
        QTRY_VERIFY([&] {
            auto saved = store.read(error);
            return !saved.windows.isEmpty() &&
                   saved.windows[0].tabs[3].reading.view.appearance ==
                       AppearanceMode::Inverted;
        }());
        // A new process can start safely from invalid or future state, and
        // neither the debounce nor shutdown overwrites the original bytes.
        application_.reset();
        const QByteArray unreadable = "{\"schema\":999}";
        QFile bad(store.path());
        QVERIFY(bad.open(QIODevice::WriteOnly | QIODevice::Truncate));
        bad.write(unreadable);
        bad.close();
        application_ = std::make_unique<ApplicationController>();
        application_->startPersistence(data);
        QCOMPARE(application_->windows().size(), 1);
        QVERIFY(application_->windows().first()->tabs().isEmpty());
        QVERIFY(!application_->persistenceWarning().isEmpty());
        application_->prepareQuit();
        QVERIFY(bad.open(QIODevice::ReadOnly));
        QCOMPARE(bad.readAll(), unreadable);
    }

    void foundation() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        QString path = temp.filePath("fixture.pdf");
        const QByteArray original = fixture();
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        QCOMPARE(file.write(original), original.size());
        file.close();
        QString error;
        auto revision = preparePdfDocument(path, 7, error);
        QVERIFY2(revision, qPrintable(error));
        QCOMPARE(revision->revision(), 7);
        QCOMPARE(revision->pageCount(), 4);
        QCOMPARE(revision->pageLabels(),
                 QVector<QString>({"i", "ii", "20", "21"}));
        QCOMPARE(revision->outline().size(), 1);
        QCOMPARE(revision->outline()[0].destination->anchor.page, 3);
        QCOMPARE(revision->outline()[0].destination->zoom->factor, 1.5);

        QWidget first, second;
        first.resize(620, 500);
        second.resize(720, 550);
        auto *tabs = new QTabWidget(&first);
        auto *layout = new QVBoxLayout(&first);
        layout->addWidget(tabs);
        auto a = createPdfView(), b = createPdfView();
        tabs->addTab(a.get(), "Source");
        auto *other = new QVBoxLayout(&second);
        other->addWidget(b.get());
        QVERIFY(a->attachRevision(revision, error));
        QVERIFY(b->attachRevision(revision, error));
        QSignalSpy changes(a.get(), &PdfView::stateChanged);
        QSignalSpy ready(a.get(), &PdfView::readyForRestore);
        first.show();
        second.show();
        QTRY_VERIFY(a->isReady());
        QTRY_VERIFY(b->isReady());
        QCOMPARE(ready.count(), 1);
        QVERIFY(changes.count() > 0);
        PDFView *na = native(a.get());
        PDFView *nb = native(b.get());
        QVERIFY(na);
        QVERIFY(nb);
        QVERIFY(na.document != nb.document);
        QCOMPARE(na.displayMode, kPDFDisplaySinglePageContinuous);
        QCOMPARE(na.displayBox, kPDFDisplayBoxCropBox);
        QCOMPARE([na.document pageAtIndex:0].annotations.lastObject.isReadOnly,
                 YES);

        ViewState target{{1, {0.1, 0.35}},
                         {ZoomMode::Manual, 1.5},
                         AppearanceMode::Inverted};
        a->restoreState(target);
        QTRY_COMPARE(a->captureState().anchor.page, 1);
        QTRY_VERIFY(std::abs(na.scaleFactor - 1.5) < .01);
        QTRY_VERIFY(std::abs(a->captureState().anchor.position.y() - 0.35) <
                    0.02);
        QCOMPARE(a->captureState().appearance, AppearanceMode::Inverted);
        QCOMPARE(b->captureState().anchor.page, 0);
        QVERIFY(std::abs(b->scaleFactor() - 1.5) > 0.1);
        auto captured = a->captureState();
        a->setInverted(true);
        a->setInverted(false);
        na = native(a.get());
        QCOMPARE(a->captureState().anchor.position, captured.anchor.position);
        QCOMPARE(a->scaleFactor(), captured.zoom.factor);
        a->restoreState({{2, {0.2, 0.15}},
                         {ZoomMode::Manual, 2.0},
                         AppearanceMode::Normal});
        QTRY_COMPARE(a->captureState().anchor.page, 2);
        QTRY_VERIFY(std::abs(na.scaleFactor - 2.0) < .01);
        QTRY_VERIFY(std::abs(a->captureState().anchor.position.y() - 0.15) <
                    0.02);
        captured = a->captureState();
        a->restoreState(captured);
        QTest::qWait(30);
        QVERIFY((a->captureState().anchor.position - captured.anchor.position)
                    .manhattanLength() < 0.02);

        a->fitWidth();
        QTRY_COMPARE(a->captureState().zoom.mode, ZoomMode::FitWidth);
        const double oldScale = a->scaleFactor();
        first.resize(920, 500);
        QTRY_VERIFY(a->scaleFactor() > oldScale + 0.1);
        // Stop at many intermediate widths, in both directions. A settled fit
        // must not leave the document wider than its final native viewport.
        for (int width : {919, 817, 816, 703, 702, 581, 582, 704, 818, 920}) {
            first.resize(width, 500);
            QTest::qWait(30);
            auto *scroll = [na.documentView enclosingScrollView];
            QTRY_VERIFY(na.documentView.frame.size.width <=
                        scroll.contentView.bounds.size.width + 1);
            QCOMPARE(a->captureState().zoom.mode, ZoomMode::FitWidth);
        }
        const auto beforeFit = changes.count();
        a->setZoom({ZoomMode::FitPage, 1});
        QTRY_COMPARE(a->captureState().zoom.mode, ZoomMode::FitPage);
        // captureState includes queued intent for immediate checkpoints. Wait
        // for the native update before simulating a subsequent native gesture.
        QTRY_VERIFY(changes.count() > beforeFit);
        // A native gesture's scale notification must enter Manual mode.
        na.scaleFactor = 1.25;
        QTRY_COMPARE(a->captureState().zoom.mode, ZoomMode::Manual);
        QCOMPARE(a->scaleFactor(), 1.25);

        first.activateWindow();
        first.raise();
        activateNativeWindow(&first);
        QTRY_VERIFY(first.isActiveWindow());
        a->restoreState(
            {{0, {.1, .2}}, {ZoomMode::Manual, 2}, AppearanceMode::Normal});
        auto *clip = scrollSurface(na).contentView;
        QTRY_VERIFY(std::abs(na.scaleFactor - 2) < .01);
        QTRY_VERIFY(std::abs(a->captureState().anchor.position.y() - .2) < .01);
        // Native cursor/selection assertions require the demand handoff, not
        // just the logical anchor or the scale applied behind previews.
        QTRY_VERIFY(previewSurface(na).hidden);
        const NSRect beforePan = clip.bounds;
        const NSPoint panStart =
            [clip convertPoint:NSMakePoint(NSMidX(beforePan), NSMidY(beforePan))
                        toView:nil];
        const NSPoint panEnd = NSMakePoint(panStart.x - 50, panStart.y + 65);
        auto mouseEvent = [&](NSEventType type, NSPoint point) {
            const double time = NSProcessInfo.processInfo.systemUptime;
            return [NSEvent mouseEventWithType:type
                                      location:point
                                 modifierFlags:0
                                     timestamp:time
                                  windowNumber:na.window.windowNumber
                                       context:nil
                                   eventNumber:1
                                    clickCount:1
                                      pressure:1];
        };
        auto sendMouse = [&](NSEventType type, NSPoint point) {
            [na.window sendEvent:mouseEvent(type, point)];
        };
        // NSWindow routes synthetic mouseMoved through its active tracking
        // view. Put the physical pointer inside the pane first, regardless of
        // where the person running the suite left it, and restore it on exit.
        const QPoint savedCursor = QCursor::pos();
        auto restoreCursor = qScopeGuard([&] { QCursor::setPos(savedCursor); });
        const NSPoint screenPoint = [na.window convertPointToScreen:panStart];
        QCursor::setPos(
            qRound(screenPoint.x),
            qRound(NSMaxY(NSScreen.screens.firstObject.frame) - screenPoint.y));
        QTest::qWait(50);
        [NSCursor.arrowCursor set];
        sendMouse(NSEventTypeMouseMoved, panStart);
        // Browse hovers with an open hand and grabs only while panning.
        QVERIFY2(NSCursor.currentCursor == NSCursor.openHandCursor,
                 "hovering the page must not show a grabbing hand");
        sendMouse(NSEventTypeLeftMouseDown, panStart);
        QVERIFY2(NSCursor.currentCursor == NSCursor.closedHandCursor,
                 "a pan press must grab the page");
        sendMouse(NSEventTypeLeftMouseDragged, panEnd);
        const NSPoint afterDrag = clip.bounds.origin;
        QCOMPARE(qRound((afterDrag.x - beforePan.origin.x)), 50);
        QCOMPARE(qRound(std::abs(afterDrag.y - beforePan.origin.y)), 65);
        sendMouse(NSEventTypeLeftMouseUp, panEnd);
        QVERIFY2(NSCursor.currentCursor == NSCursor.openHandCursor,
                 "releasing a pan must reopen the hand");
        QVERIFY(NSEqualPoints(clip.bounds.origin, afterDrag));
        QVERIFY(!na.currentSelection.string.length);
        // PreviewIdle keeps previews visible after a Browse pan. The next
        // press must pan immediately instead of being consumed by a demand
        // sync (which used to leave the cursor needing a second click).
        QTest::qWait(180);
        QVERIFY(!previewSurface(na).hidden);
        const NSPoint afterFirstPan = clip.bounds.origin;
        auto sendAppMouse = [&](NSEventType type, NSPoint point) {
            [NSApp sendEvent:mouseEvent(type, point)];
        };
        sendAppMouse(NSEventTypeMouseMoved, panStart);
        sendAppMouse(NSEventTypeLeftMouseDown, panStart);
        sendAppMouse(NSEventTypeLeftMouseDragged, panEnd);
        const NSPoint afterSecondPan = clip.bounds.origin;
        QCOMPARE(qRound(afterSecondPan.x - afterFirstPan.x), 50);
        QCOMPARE(qRound(std::abs(afterSecondPan.y - afterFirstPan.y)), 65);
        sendAppMouse(NSEventTypeLeftMouseUp, panEnd);
        QVERIFY(!previewSurface(na).hidden);

        a->restoreState(
            {{0, {}}, {ZoomMode::Manual, 1}, AppearanceMode::Normal});
        QTRY_VERIFY(std::abs(na.scaleFactor - 1) < .01);
        QTRY_COMPARE(a->captureState().anchor.page, 0);
        QTRY_VERIFY(previewSurface(na).hidden);
        a->setPointerTool(PointerTool::SelectText);
        PDFPage *firstPage = [na.document pageAtIndex:0];
        const NSRect firstLetter = [firstPage characterBoundsAtIndex:0];
        const NSRect lastLetter = [firstPage characterBoundsAtIndex:6];
        auto textPoint = [&](NSPoint point) {
            return [na convertPoint:[na convertPoint:point fromPage:firstPage]
                             toView:nil];
        };
        const NSPoint selectStart = textPoint(
            NSMakePoint(NSMinX(firstLetter) + 1, NSMidY(firstLetter)));
        const NSPoint selectEnd =
            textPoint(NSMakePoint(NSMaxX(lastLetter) - 1, NSMidY(lastLetter)));
        sendMouse(NSEventTypeMouseMoved, selectStart);
        QVERIFY(NSCursor.currentCursor == NSCursor.IBeamCursor);
        const NSPoint beforeSelect = clip.bounds.origin;
        // PDFKit tracks the selection inside mouseDown's event loop.
        [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseDragged, selectEnd)
                 atStart:NO];
        [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseUp, selectEnd)
                 atStart:NO];
        sendMouse(NSEventTypeLeftMouseDown, selectStart);
        QTRY_VERIFY([na.currentSelection.string containsString:@"Adapter"]);
        QVERIFY(NSEqualPoints(clip.bounds.origin, beforeSelect));
        a->setPointerTool(PointerTool::Browse);

        QSignalSpy links(a.get(), &PdfView::navigationRequested);
        Destination clicked;
        Qt::KeyboardModifiers flags;
        connect(a.get(), &PdfView::navigationRequested, this,
                [&](Destination d, Qt::KeyboardModifiers f) {
                    clicked = d;
                    flags = f;
                });
        clickLink(na, NSEventModifierFlagCommand);
        QCOMPARE(links.count(), 1);
        QCOMPARE(clicked.anchor.page, 3);
        QVERIFY(flags.testFlag(Qt::ControlModifier));
        QCOMPARE(a->captureState().anchor.page, 0);
        // Plain click also emits intent; navigation belongs to shared code.
        clickLink(na, 0);
        QCOMPARE(links.count(), 2);
        QCOMPARE(a->captureState().anchor.page, 0);
        clickLink(na, 0, NSMakePoint(400, 625));
        QCOMPARE(links.count(), 2); // External-file action is consumed.
        QCOMPARE(a->captureState().anchor.page, 0);
        QVERIFY(a->navigate(clicked));
        QTRY_COMPARE(a->captureState().anchor.page, 3);
        QVERIFY(!a->navigate({{99, {}}, std::nullopt}));

        // Native text selection, responder focus, and Copy without
        // rasterization.
        a->setPointerTool(PointerTool::SelectText);
        a->focusDocument();
        na.currentSelection =
            [[na.document pageAtIndex:3] selectionForRange:NSMakeRange(0, 7)];
        [[NSPasteboard generalPasteboard] clearContents];
        QVERIFY([NSApp sendAction:@selector(copy:) to:nil from:nil]);
        QCOMPARE(QString::fromNSString([[NSPasteboard generalPasteboard]
                     stringForType:NSPasteboardTypeString]),
                 QString("Adapter"));

        // Transfer conservatively: destroy the foreign host and recreate in
        // another tab/window from value state, never reparent a live NSView.
        captured = a->captureState();
        tabs->removeTab(0);
        a.reset();
        a = createPdfView();
        other->removeWidget(b.get());
        b->hide();
        other->addWidget(a.get());
        QVERIFY(a->attachRevision(revision, error));
        a->restoreState(captured);
        a->show();
        QTRY_VERIFY(a->isReady());
        QTRY_COMPARE(a->captureState().anchor.page, captured.anchor.page);
        QTRY_VERIFY(std::abs(a->captureState().anchor.position.y() -
                             captured.anchor.position.y()) < 0.02);
        QCOMPARE(a->scaleFactor(), captured.zoom.factor);
        QVERIFY(file.open(QIODevice::ReadOnly));
        QCOMPARE(
            QCryptographicHash::hash(file.readAll(),
                                     QCryptographicHash::Sha256),
            QCryptographicHash::hash(original, QCryptographicHash::Sha256));
        file.close();
        auto hidden = createPdfView();
        tabs->addTab(hidden.get(), "Deferred");
        // Keep another tab selected while the new native view is prepared.
        auto *placeholder = new QWidget;
        tabs->insertTab(0, placeholder, "Placeholder");
        tabs->setCurrentIndex(0);
        QVERIFY(hidden->attachRevision(revision, error));
        hidden->restoreState(target);
        QTest::qWait(20);
        QVERIFY(!hidden->isReady());
        tabs->setCurrentWidget(hidden.get());
        QTRY_VERIFY(hidden->isReady());
        QTRY_COMPARE(hidden->captureState().anchor.page, target.anchor.page);
        tabs->removeTab(tabs->indexOf(hidden.get()));
        hidden.reset();
        // Backing bytes survive source replacement, failure leaves view intact.
        QVERIFY(file.open(QIODevice::WriteOnly | QIODevice::Truncate));
        file.write("invalid");
        file.close();
        QVERIFY(!preparePdfDocument(path, 8, error));
        QVERIFY(!a->attachRevision({}, error));
        QCOMPARE(a->pageCount(), 4);
        QCOMPARE(revision->bytes(), original);
        a->restoreState(captured);
        a.reset(); // queued callbacks must not touch the destroyed view.
        QTest::qWait(30);
    }
};
QTEST_MAIN(AdapterTest)
#include "adapter_test.moc"
