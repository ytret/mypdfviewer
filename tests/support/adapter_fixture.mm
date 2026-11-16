#include "adapter_fixture.h"

#include <QLineF>
#include <cmath>

@implementation FileDropPayload
- (NSDragOperation)draggingSourceOperationMask {
    return NSDragOperationCopy | NSDragOperationMove;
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
            NSNumber *status =
                [attachments.firstObject objectForKey:SCStreamFrameInfoStatus];
            captured->statuses.push_back(status ? status.longLongValue : -1);
        }
    }
    CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
}
@end

namespace adapter_test {
ScopedConnection vetoRevisionStaging(ApplicationController &application,
                                     QObject *context) {
    return ScopedConnection(QObject::connect(
        &application.registry(), &DocumentRegistry::revisionStaging, context,
        [](DocumentRecord *, PdfRevision, bool &accepted) {
            accepted = false;
        }));
}

QByteArray fixture(bool withOutline, int pages, const QByteArray &extra,
                   const QByteArray &font, const QList<int> &rotations,
                   QSizeF pageSize, const QByteArray &pageLabels) {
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

    if (!pageLabels.isNull())
        objects[0].replace(
            " /PageLabels << /Nums [0 << /S /r >> 2 << /S /D /St 20 >>] >>",
            pageLabels.isEmpty() ? QByteArray{} : " /PageLabels " + pageLabels);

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

void compareRevisionMetadata(PdfRevision revision, PDFDocument *document) {
    QCOMPARE(revision->pageCount(), int(document.pageCount));

    for (int i = 0; i < revision->pageCount(); ++i) {
        NSString *label = [document pageAtIndex:i].label;
        QCOMPARE(revision->pageLabels().at(i),
                 QString::fromNSString(label ? label : @""));
    }

    auto compare = [&](auto &&self, const QVector<OutlineNode> &nodes,
                       PDFOutline *parent) -> void {
        QCOMPARE(nodes.size(), qsizetype(parent.numberOfChildren));
        for (int i = 0; i < nodes.size(); ++i) {
            const auto &node = nodes[i];
            PDFOutline *child = [parent childAtIndex:i];
            QCOMPARE(node.title,
                     QString::fromNSString(child.label ? child.label : @""));
            PDFDestination *target = child.destination;
            if ([child.action isKindOfClass:[PDFActionGoTo class]])
                target = ((PDFActionGoTo *)child.action).destination;
            PDFPage *page = target.page;
            const auto index = page ? [document indexForPage:page] : NSNotFound;
            QCOMPARE(node.destination.has_value(),
                     index != NSNotFound && index < document.pageCount);
            if (node.destination) {
                QCOMPARE(node.destination->anchor.page, int(index));
                const NSRect box = [page boundsForBox:kPDFDisplayBoxCropBox];
                auto point = target.point;
                if (!std::isfinite(point.x) ||
                    point.x == kPDFDestinationUnspecifiedValue)
                    point.x = NSMinX(box);
                if (!std::isfinite(point.y) ||
                    point.y == kPDFDestinationUnspecifiedValue)
                    point.y = NSMaxY(box);
                const double x = (point.x - NSMinX(box)) / NSWidth(box);
                const double y = (point.y - NSMinY(box)) / NSHeight(box);
                QPointF expected;
                switch ((page.rotation % 360 + 360) % 360) {
                case 90:
                    expected = {y, x};
                    break;
                case 180:
                    expected = {1 - x, y};
                    break;
                case 270:
                    expected = {1 - y, 1 - x};
                    break;
                default:
                    expected = {x, 1 - y};
                    break;
                }
                QVERIFY(QLineF(node.destination->anchor.position, expected)
                            .length() < 1e-9);
                const bool zoom =
                    std::isfinite(target.zoom) && target.zoom > 0 &&
                    target.zoom != kPDFDestinationUnspecifiedValue;
                QCOMPARE(node.destination->zoom.has_value(), zoom);
                if (zoom) {
                    QCOMPARE(node.destination->zoom->mode, ZoomMode::Manual);
                    QCOMPARE(node.destination->zoom->factor, target.zoom);
                }
            }
            self(self, node.children, child);
        }
    };
    compare(compare, revision->outline(), document.outlineRoot);
}

int whitePaperBand(const QImage &frame, double left, double right) {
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

double colorShare(const QImage &image, const QRect &region, QRgb target,
                  int tolerance) {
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

NSRect pageDocumentRect(PDFView *pdf, PDFPage *page) {
    const NSRect rect =
        [pdf convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                fromPage:page];
    return [pdf.documentView convertRect:rect fromView:pdf];
}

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

double byRound(double value) { return std::round(value * 100) / 100; }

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

bool previewHidden(PDFView *pdf) {
    PreviewHost *surface = previewSurface(pdf);

    return !surface || surface.hidden;
}

bool waitForPreviewHidden(PDFView *pdf, int timeout) {
    return waitFor([pdf] { return previewHidden(pdf); }, timeout);
}

bool nativeSettled(PDFView *pdf) {
    auto *view = (ReadOnlyPDFView *)pdf;

    return previewHidden(pdf) && (!view.nativeSettled || view.nativeSettled());
}

bool waitForNativeSettled(PDFView *pdf, int timeout) {
    return waitFor([pdf] { return nativeSettled(pdf); }, timeout);
}

bool previewIdle(PDFView *pdf) {
    auto *view = (ReadOnlyPDFView *)pdf;

    return view.previewsIdle && view.previewsIdle();
}

bool waitForPreviewIdle(PDFView *pdf, int timeout) {
    return waitFor([pdf] { return previewIdle(pdf); }, timeout);
}

bool previewRasterReady(PDFView *pdf) {
    PreviewHost *surface = previewSurface(pdf);

    if (!surface) return false;

    for (CALayer *layer in surface.layer.sublayers)
        // Page rasters, not the sharp crops drawn above them.
        if (layer.contents && ![layer.name hasPrefix:@"T:"]) return true;

    return false;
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
    auto request = [&] {
        [NSApp activateIgnoringOtherApps:YES];
        [host.window makeKeyAndOrderFront:nil];
        window->activateWindow();
    };
    auto active = [&] {
        return NSApp.isActive && host.window.isKeyWindow &&
               window->isActiveWindow();
    };
    // An unbundled test process can still be registering its regular
    // activation policy when the first request is sent, so retry from the
    // native loop; keep the real native/Qt activation assertions.
    request();

    if (!active()) {
        // Native activation is asynchronous and QtTest's manual event pumping
        // can leave it pending; let the real AppKit loop deliver its
        // notifications. An already-active window must not pay a poll step,
        // and a pending activation should not wait a full frame per attempt.
        QEventLoop activation;
        QTimer poll;
        QObject::connect(&poll, &QTimer::timeout, &activation, [&] {
            if (active())
                activation.quit();
            else
                request();
        });
        poll.start(10);
        QTimer::singleShot(2000, &activation, &QEventLoop::quit);
        activation.exec();
    }

    if (!active())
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
               NSPoint pagePoint) {
    // The press is hit-tested against PDFKit's own layout, so wait until that
    // layout is the visible one: a composed zoom jump publishes its frame
    // before PDFKit has laid the document out at the new scale.
    QTRY_VERIFY_WITH_TIMEOUT(nativeSettled(view), 1500);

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
} // namespace adapter_test
