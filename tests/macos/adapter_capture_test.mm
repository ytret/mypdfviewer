#include "adapter_fixture.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <memory>
#include <utility>

#import <QuartzCore/QuartzCore.h>

namespace adapter_test {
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

std::shared_ptr<CapturedFrames>
captureHandoff(PDFView *pdf, double density, double duration,
               void (^action)(void), NSRect &sourceRect, QString &error,
               int captureRate) {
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
              scheduledTimerWithTimeInterval:.1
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
    // The stream only records the window's own content, so the capture can
    // start as soon as the stream itself is running.
    NSTimer *warmup = [NSTimer scheduledTimerWithTimeInterval:.05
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

HandoffRun runHandoff(PDFView *pdf, PdfReadinessProbe *probe, NSUInteger page,
                      double pageFraction, const QString &name,
                      QString &error) {
    HandoffRun run;
    run.name = name;
    // The probe writes a clip origin the way a demand sync does. A queued
    // navigation, sync, or handoff would measure the target page at that new
    // origin and stall PDFKit while it corrects the native surface.
    if (!waitForNativeSettled(pdf)) {
        error = QStringLiteral("The adapter did not settle before the %1 "
                               "probe")
                    .arg(name);
        return run;
    }
    __block double actionTime = 0;
    __block double fireLimit = 0;
    __block QList<NSUInteger> pageNumbers;
    __block NSMutableArray<NSValue *> *viewRects = [NSMutableArray array];
    __block NSMutableDictionary<NSString *, NSNumber *> *fires =
        [NSMutableDictionary dictionary];
    __block NSTimer *poller = nil;
    NSRect sourceRect = NSZeroRect;
    auto captured = captureHandoff(
        pdf, pdf.window.backingScaleFactor, .3,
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
    QVector<double> frameShares;
    QVector<long long> frameStatuses;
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
            frameShares.append(worst);
            frameStatuses.append(captured->statuses.size() > index
                                     ? captured->statuses[index]
                                     : -1);
            frameDrawn.append(drawn);
            if (drawn) run.worstShare = std::min(run.worstShare, worst);
        }
    }
    run.framesCaptured = int(captured->frames.size());
    run.framesAfterAction = frameTimes.size();
    for (int index = 0; index < frameTimes.size(); ++index)
        run.frames +=
            QStringLiteral("%1 %2ms share=%3 status=%4 drawn=%5 | ")
                .arg(index)
                .arg((frameTimes[index] - actionTime) * 1000, 0, 'f', 1)
                .arg(frameShares[index], 0, 'f', 2)
                .arg(frameStatuses[index])
                .arg(frameDrawn[index]);
    for (int index = 0; index < frameTimes.size(); ++index) {
        if (!frameDrawn[index]) continue;
        run.convergence = frameTimes[index] - actionTime;
        break;
    }
    // The probe observes a page as drawable when PDFKit sets the tile's
    // contents, which happens before the enclosing CA transaction commits. A
    // composite already in flight when that commit lands still shows the
    // previous surface, so the first presented frame after a fire can lag the
    // signal by one presented frame — the same single run-loop turn the
    // handoff spends before it hides the preview. Judge that frame against the
    // cadence the display actually produced rather than its nominal maximum,
    // so a slower presentation rate cannot turn one in-flight composite into a
    // false positive. Only later frames are evidence that the signal fired
    // before the page was drawable.
    double cadence = frameInterval;
    {
        QVector<double> gaps;
        for (int index = 1; index < frameTimes.size(); ++index)
            gaps.append(frameTimes[index] - frameTimes[index - 1]);
        if (!gaps.isEmpty()) {
            std::sort(gaps.begin(), gaps.end());
            cadence = std::max(cadence, gaps[gaps.size() / 2]);
        }
    }
    for (NSString *key in fires) {
        const double fire = [fires[key] doubleValue];
        const QString name = QString::fromNSString(key);
        run.fires[name] = fire - actionTime;
        int falsePositives = 0;
        for (int index = 0; index < frameTimes.size(); ++index) {
            if (frameTimes[index] <= fire + cadence) continue;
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

    QString verdict =
        QStringLiteral("handoff %1 pages=%2 frames=%3/%8 convergence=%4ms "
                       "share=%5 fires[%6] falsePositives[%7]")
            .arg(run.name)
            .arg(run.pages.size())
            .arg(run.framesAfterAction)
            .arg(run.convergence * 1000, 0, 'f', 1)
            .arg(run.worstShare, 0, 'f', 2)
            .arg(fires, falsePositives)
            .arg(run.framesCaptured);
    if (run.convergence < 0)
        verdict += QStringLiteral(" [%1]").arg(run.details);

    // A failing run needs the presented timeline to be diagnosable, and the
    // false positive it reports is often a phase question about one frame.
    bool rejected = run.convergence < 0;
    for (int count : run.falsePositives)
        rejected |= count > 0;
    if (rejected) verdict += QStringLiteral("\nframes: %1").arg(run.frames);

    return verdict;
}

std::shared_ptr<CapturedFrames>
captureScroll(PDFView *pdf, int steps, double density, void (^scroll)(int),
              QString &error, double interval, int captureRate) {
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
          stopTimer = [NSTimer scheduledTimerWithTimeInterval:.3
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
                                         scheduledTimerWithTimeInterval:.15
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
                  [NSTimer scheduledTimerWithTimeInterval:.05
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
    NSTimer *warmup = [NSTimer scheduledTimerWithTimeInterval:.05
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
} // namespace adapter_test
