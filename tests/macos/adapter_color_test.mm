// Page color probes: how PDFKit's native tiles and the app's preview rasters
// resolve the same page color.
//
// The measured tables, the reason the two surfaces can disagree, and the fix
// this probe exists to verify are in
// docs/architecture/macos/color-management.md. Both slots need a wide-gamut
// display with a display profile the page colors convert into; on an sRGB
// display the conversion is close to the identity and there is nothing to see,
// so they skip.
//
// imageColorSurfaces paints one page with one content kind per horizontal
// band. Every band paints the same cyan and differs only in the declared color
// space, how many image pixels cover a device pixel, and whether the image sits
// in an XObject or in a Form. Each band is measured three ways: on the
// presented tiles, in the pixels the app wrote into its preview surface, and on
// screen with that surface showing. Its assertions hold the invariant previews
// depend on: content that declares an explicit profile must look the same on
// both surfaces.
//
// documentColorSurfaces compares the two surfaces on a real document page. It
// needs MYPDFVIEWER_TEST_PDF and only reports measurements.
#include "adapter_fixture.h"
#include "adapter_test.h"

#include <algorithm>
#include <cstdio>
#include <limits>
#include <string>
#include <vector>

using namespace adapter_test;

namespace {

constexpr int kBandH = 50;
constexpr int kBands = 12;
constexpr QRgb kCyan = qRgb(0, 145, 189);
constexpr double kPageW = 300, kPageH = kBandH * kBands; // 300 x 600

enum BandKind { DeclaresProfile, DeclaresDevice };

// Bands are grouped by what they declare. A device-declared image is one PDFKit
// may draw without color matching at or below one image pixel per device pixel,
// while the raster converts it. See the doc before changing this table.
struct Band {
    const char *name;
    BandKind kind;
};
const Band kBandsByIndex[kBands] = {
    {"vector DeviceRGB", DeclaresProfile},
    {"DeviceRGB image 1:1", DeclaresDevice},
    {"DeviceRGB image 2x up", DeclaresProfile},
    {"DeviceRGB image 1/2 down", DeclaresDevice},
    {"ICC sRGB image 1:1", DeclaresProfile},
    {"ICC sRGB image 2x up", DeclaresProfile},
    {"ICC sRGB image 1/2 down", DeclaresProfile},
    {"display-profile image 1:1", DeclaresProfile},
    {"Indexed DeviceRGB image 1:1", DeclaresDevice},
    {"Indexed ICC sRGB image 1:1", DeclaresProfile},
    {"Form DeviceRGB image 1:1", DeclaresDevice},
    {"DeviceCMYK image 1:1", DeclaresDevice},
};

void app(NSMutableData *data, NSString *text) {
    [data appendData:[text dataUsingEncoding:NSASCIIStringEncoding]];
}

NSData *iccDataFor(CGColorSpaceRef space) {
    CFDataRef data = CGColorSpaceCopyICCData(space);
    return data ? CFBridgingRelease(data) : nil;
}

NSData *srgbProfile() {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    NSData *data = iccDataFor(space);
    CGColorSpaceRelease(space);
    return data;
}

NSData *displayProfile() {
    CGColorSpaceRef space = CGDisplayCopyColorSpace(CGMainDisplayID());
    NSData *data = iccDataFor(space);
    if (space) CGColorSpaceRelease(space);
    return data;
}

// One cyan pixel per sample, so every band carries the identical color.
NSData *cyanSamples(unsigned width, unsigned height, int components) {
    NSMutableData *data = [NSMutableData data];
    for (unsigned i = 0; i < width * height; ++i) {
        const unsigned char rgb[3] = {0, 145, 189};
        const unsigned char cmyk[4] = {255, 0, 0, 0};
        [data appendBytes:components == 4 ? cmyk : rgb length:components];
    }
    return data;
}

// A single-page PDF whose every band paints the same cyan through a different
// kind of content. The page is 300 x 600 pt; on a 2x display a 600 x 100 pixel
// image covers its band with exactly one image pixel per device pixel.
QByteArray bandedPDF() {
    NSMutableArray<NSData *> *objects = [NSMutableArray array];
    auto add = ^int(NSData *body) {
      [objects addObject:body];
      return (int)objects.count;
    };
    auto addString = ^int(NSString *text) {
      return add([text dataUsingEncoding:NSASCIIStringEncoding]);
    };
    auto addStream = ^int(NSData *data, NSString *extra) {
      NSMutableData *body = [NSMutableData data];
      app(body, [NSString stringWithFormat:@"<< %@ /Length %lu >>\nstream\n",
                                           extra, (unsigned long)data.length]);
      [body appendData:data];
      app(body, @"\nendstream");
      return add(body);
    };
    auto addImage = ^int(unsigned width, unsigned height, NSString *space,
                         int components) {
      NSData *data = cyanSamples(width, height, components);
      NSMutableData *body = [NSMutableData data];
      NSString *head = [NSString
          stringWithFormat:@"/Type /XObject /Subtype /Image /Width %u /Height "
                           @"%u /ColorSpace %@ /BitsPerComponent 8 "
                           @"/Interpolate false",
                           width, height, space];
      app(body, [NSString stringWithFormat:@"<< %@ /Length %lu >>\nstream\n",
                                           head, (unsigned long)data.length]);
      [body appendData:data];
      app(body, @"\nendstream");
      return add(body);
    };

    const int srgbICC = addStream(srgbProfile(), @"/N 3 /Alternate /DeviceRGB");
    const int dispICC =
        addStream(displayProfile(), @"/N 3 /Alternate /DeviceRGB");
    NSString *srgbName =
        [NSString stringWithFormat:@"[/ICCBased %d 0 R]", srgbICC];
    NSString *dispName =
        [NSString stringWithFormat:@"[/ICCBased %d 0 R]", dispICC];

    const int device = addImage(600, 100, @"/DeviceRGB", 3);
    const int deviceUp = addImage(300, 50, @"/DeviceRGB", 3);
    const int deviceDown = addImage(1200, 200, @"/DeviceRGB", 3);
    const int srgb = addImage(600, 100, srgbName, 3);
    const int srgbUp = addImage(300, 50, srgbName, 3);
    const int srgbDown = addImage(1200, 200, srgbName, 3);
    const int displayed = addImage(600, 100, dispName, 3);
    // Indexed images address a palette; 8-bit indices into a 256-entry table
    // that repeats the cyan make the whole band one color again. The first
    // entry declares a device base, the second an explicit profile.
    NSMutableString *palette = [NSMutableString string];
    for (int i = 0; i < 256; ++i)
        [palette appendString:@"0091BD"];
    NSMutableData *indices = [NSMutableData dataWithLength:600 * 100];
    auto addIndexed = ^int(NSString *base) {
      NSString *space =
          [NSString stringWithFormat:@"[/Indexed %@ 255 <%@>]", base, palette];
      NSMutableData *body = [NSMutableData data];
      NSString *head = [NSString
          stringWithFormat:@"/Type /XObject /Subtype /Image /Width 600 /Height "
                           @"100 /ColorSpace %@ /BitsPerComponent 8",
                           space];
      app(body,
          [NSString stringWithFormat:@"<< %@ /Length %lu >>\nstream\n", head,
                                     (unsigned long)indices.length]);
      [body appendData:indices];
      app(body, @"\nendstream");
      return add(body);
    };
    const int indexedDevice = addIndexed(@"/DeviceRGB");
    const int indexedSrgb = addIndexed(srgbName);
    const int cmyk = addImage(600, 100, @"/DeviceCMYK", 4);
    const int formImage = addImage(600, 100, @"/DeviceRGB", 3);

    NSMutableData *formContent = [NSMutableData data];
    app(formContent,
        [NSString stringWithFormat:@"q %.0f 0 0 %d 0 0 cm /ImForm Do Q", kPageW,
                                   kBandH]);
    const int formDevice = addStream(
        formContent,
        [NSString
            stringWithFormat:@"/Type /XObject /Subtype /Form /BBox [0 0 "
                             @"%.0f %d] /Resources << /XObject << /ImForm "
                             @"%d 0 R >> >>",
                             kPageW, kBandH, formImage]);

    NSMutableData *content = [NSMutableData data];
    auto drawBand = ^(int band, NSString *name) {
      app(content,
          [NSString stringWithFormat:
                        @"q 1 0 0 1 0 %d cm %.0f 0 0 %d 0 0 cm /%@ Do Q\n",
                        band * kBandH, kPageW, kBandH, name]);
    };
    // The baseline vector fill reads the same cyan through the `cs`/`sc`
    // operators, so band 0 shows the color as PDFKit fills vectors.
    app(content,
        [NSString
            stringWithFormat:@"q /DeviceRGB cs 0 0.569 0.741 sc 0 0 %.0f %d "
                             @"re f Q\n",
                             kPageW, kBandH]);
    drawBand(1, @"ImDevice");
    drawBand(2, @"ImDeviceUp");
    drawBand(3, @"ImDeviceDown");
    drawBand(4, @"ImSrgb");
    drawBand(5, @"ImSrgbUp");
    drawBand(6, @"ImSrgbDown");
    drawBand(7, @"ImDisplayed");
    drawBand(8, @"ImIndexedDevice");
    drawBand(9, @"ImIndexedSrgb");
    drawBand(10, @"FmDevice");
    drawBand(11, @"ImCmyk");

    const int contents = addStream(content, @"");
    const int resources = addString(
        [NSString stringWithFormat:
                      @"<< /XObject << /ImDevice %d 0 R /ImDeviceUp %d 0 R "
                      @"/ImDeviceDown %d 0 R /ImSrgb %d 0 R /ImSrgbUp %d 0 R "
                      @"/ImSrgbDown %d 0 R /ImDisplayed %d 0 R "
                      @"/ImIndexedDevice %d 0 R /ImIndexedSrgb %d 0 R "
                      @"/ImCmyk %d 0 R /FmDevice %d 0 R >> >>",
                      device, deviceUp, deviceDown, srgb, srgbUp, srgbDown,
                      displayed, indexedDevice, indexedSrgb, cmyk, formDevice]);
    const int pages = addString(@"PLACEHOLDER");
    const int page = addString([NSString
        stringWithFormat:@"<< /Type /Page /Parent %d 0 R /MediaBox [0 0 %.0f "
                         @"%.0f] /Resources %d 0 R /Contents %d 0 R >>",
                         pages, kPageW, kPageH, resources, contents]);
    objects[pages - 1] = [[NSString
        stringWithFormat:@"<< /Type /Pages /Kids [%d 0 R] /Count 1 >>", page]
        dataUsingEncoding:NSASCIIStringEncoding];
    const int catalog = addString([NSString
        stringWithFormat:@"<< /Type /Catalog /Pages %d 0 R >>", pages]);

    NSMutableData *out = [NSMutableData data];
    app(out, @"%PDF-1.7\n");
    std::vector<size_t> offsets(objects.count + 1, 0);
    for (NSUInteger i = 0; i < objects.count; ++i) {
        offsets[i + 1] = out.length;
        app(out,
            [NSString stringWithFormat:@"%lu 0 obj\n", (unsigned long)i + 1]);
        [out appendData:objects[i]];
        app(out, @"\nendobj\n");
    }
    const size_t xref = out.length;
    app(out, [NSString stringWithFormat:@"xref\n0 %lu\n0000000000 65535 f \n",
                                        (unsigned long)objects.count + 1]);
    for (NSUInteger i = 0; i < objects.count; ++i)
        app(out,
            [NSString stringWithFormat:@"%010zu 00000 n \n", offsets[i + 1]]);
    app(out, [NSString stringWithFormat:
                           @"trailer\n<< /Size %lu /Root %d 0 R >>\nstartxref\n"
                           @"%zu\n%%%%EOF\n",
                           (unsigned long)objects.count + 1, catalog, xref]);
    return QByteArray(static_cast<const char *>(out.bytes),
                      static_cast<int>(out.length));
}

// Converts one page color the way Core Graphics resolves page content for this
// display: draw a one-pixel image declaring a device color space into a bitmap
// tagged with the display profile and read the result back.
QRgb convertThroughDisplayProfile(QRgb color, int components) {
    unsigned char samples[4] = {static_cast<unsigned char>(qRed(color)),
                                static_cast<unsigned char>(qGreen(color)),
                                static_cast<unsigned char>(qBlue(color)), 0};
    NSData *data = [NSData dataWithBytes:samples length:(NSUInteger)components];
    CGDataProviderRef provider =
        CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    CGColorSpaceRef source = CGColorSpaceCreateDeviceRGB();
    CGImageRef image =
        CGImageCreate(1, 1, 8, (size_t)components * 8, (size_t)components,
                      source, (CGBitmapInfo)kCGImageAlphaNone, provider,
                      nullptr, false, kCGRenderingIntentDefault);
    CGColorSpaceRef display = CGDisplayCopyColorSpace(CGMainDisplayID());
    CGContextRef context =
        CGBitmapContextCreate(nullptr, 1, 1, 8, 4, display,
                              (CGBitmapInfo)kCGImageAlphaPremultipliedFirst |
                                  kCGBitmapByteOrder32Little);
    CGContextDrawImage(context, CGRectMake(0, 0, 1, 1), image);
    const auto *pixel =
        static_cast<const unsigned char *>(CGBitmapContextGetData(context));
    const QRgb result = qRgb(pixel[2], pixel[1], pixel[0]);
    CGContextRelease(context);
    CGColorSpaceRelease(display);
    CGImageRelease(image);
    CGColorSpaceRelease(source);
    CGDataProviderRelease(provider);
    return result;
}

void settle(int ms) {
    QEventLoop loop;
    QTimer::singleShot(ms, &loop, &QEventLoop::quit);
    loop.exec();
}

bool near(QRgb a, QRgb b, int tolerance) {
    return std::abs(qRed(a) - qRed(b)) <= tolerance &&
           std::abs(qGreen(a) - qGreen(b)) <= tolerance &&
           std::abs(qBlue(a) - qBlue(b)) <= tolerance;
}

QString hex(QRgb color) {
    return QStringLiteral("%1%2%3")
        .arg(qRed(color), 2, 16, QLatin1Char('0'))
        .arg(qGreen(color), 2, 16, QLatin1Char('0'))
        .arg(qBlue(color), 2, 16, QLatin1Char('0'))
        .toUpper();
}

// A page point in the coordinates of a window capture of the settled view.
QPoint capturePoint(PDFView *view, const QImage &capture, PDFPage *page,
                    NSPoint pagePoint) {
    const double scale = capture.width() / NSWidth(view.bounds);
    NSPoint inView = [view convertPoint:pagePoint fromPage:page];
    if (!view.isFlipped) inView.y = NSHeight(view.bounds) - inView.y;
    return QPoint(qRound(inView.x * scale), qRound(inView.y * scale));
}

QPoint capturePointForBand(PDFView *view, const QImage &capture, int band) {
    return capturePoint(view, capture, [view.document pageAtIndex:0],
                        NSMakePoint(kPageW / 2, band *kBandH + kBandH / 2));
}

// Screen pixels of the presented page, one dominant color per band.
QVector<QRgb> sampleCapture(PDFView *view, const QImage &capture) {
    QVector<QRgb> colors;
    for (int band = 0; band < kBands; ++band) {
        const QPoint p = capturePointForBand(view, capture, band);
        colors.append(
            dominantColor(capture, QRect(p.x() - 4, p.y() - 4, 9, 9)));
    }
    return colors;
}

// The pixels the app wrote into its preview surface, before the compositor.
QVector<QRgb> sampleRaster(PDFView *view) {
    QVector<QRgb> colors;
    PreviewHost *host = previewSurface(view);
    for (CALayer *layer in host.layer.sublayers) {
        id contents = layer.contents;
        if (!contents ||
            CFGetTypeID((__bridge CFTypeRef)contents) != IOSurfaceGetTypeID())
            continue;
        IOSurfaceRef surface = (__bridge IOSurfaceRef)contents;
        if (IOSurfaceLock(surface, kIOSurfaceLockReadOnly, nullptr) !=
            kIOReturnSuccess)
            return {};
        auto *base =
            static_cast<unsigned char *>(IOSurfaceGetBaseAddress(surface));
        const size_t rowBytes = IOSurfaceGetBytesPerRow(surface);
        const size_t width = IOSurfaceGetWidth(surface);
        const size_t height = IOSurfaceGetHeight(surface);
        const NSRect page =
            [[view.document pageAtIndex:0] boundsForBox:kPDFDisplayBoxMediaBox];
        for (int band = 0; band < kBands; ++band) {
            const double fx = kPageW / 2 / page.size.width;
            const double fy =
                1.0 - (band * kBandH + kBandH / 2) / page.size.height;
            const auto *p = base + static_cast<size_t>(fy * height) * rowBytes +
                            static_cast<size_t>(fx * width) * 4;
            colors.append(qRgb(p[2], p[1], p[0]));
        }
        IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, nullptr);
        return colors;
    }
    return colors;
}

// The same page drawn through PDFKit's public page drawing instead of the tile
// pipeline, into a bitmap tagged with the display profile, sampled per band the
// way sampleRaster samples the app's own surface.
QVector<QRgb> samplePDFKitDrawing(PDFPage *page, double scale) {
    const NSRect bounds = [page boundsForBox:kPDFDisplayBoxMediaBox];
    const size_t width = size_t(lround(NSWidth(bounds) * scale));
    const size_t height = size_t(lround(NSHeight(bounds) * scale));
    CGColorSpaceRef display = CGDisplayCopyColorSpace(CGMainDisplayID());
    CGContextRef context =
        CGBitmapContextCreate(nullptr, width, height, 8, width * 4, display,
                              (CGBitmapInfo)kCGImageAlphaPremultipliedFirst |
                                  kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(display);
    if (!context) return {};
    CGContextScaleCTM(context, scale, scale);
    CGContextTranslateCTM(context, -bounds.origin.x, -bounds.origin.y);
    [page drawWithBox:kPDFDisplayBoxMediaBox toContext:context];
    auto *base = static_cast<unsigned char *>(CGBitmapContextGetData(context));
    const size_t rowBytes = CGBitmapContextGetBytesPerRow(context);
    QVector<QRgb> colors;
    for (int band = 0; band < kBands; ++band) {
        const double fx = kPageW / 2 / NSWidth(bounds);
        const double fy = 1.0 - (band * kBandH + kBandH / 2) / NSHeight(bounds);
        const auto *p =
            base + size_t(fy * height) * rowBytes + size_t(fx * width) * 4;
        colors.append(qRgb(p[2], p[1], p[0]));
    }
    CGContextRelease(context);
    return colors;
}

} // namespace

void AdapterTest::imageColorSurfaces() {
    // Everything below describes where page colors land on this display. With
    // an sRGB-ish profile the conversions become the identity and the numbers
    // carry no information.
    const QRgb converted = convertThroughDisplayProfile(kCyan, 3);
    if (near(converted, kCyan, 2))
        QSKIP("The display profile does not convert page colors; nothing to "
              "measure");

    QTemporaryDir temp;
    QString path = temp.filePath("bands.pdf");
    const QByteArray bytes = bandedPDF();
    const auto given = qEnvironmentVariable("PROBE_PDF");
    if (given.isEmpty()) {
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        QCOMPARE(file.write(bytes), bytes.size());
    } else {
        path = given;
    }
    const auto dump = qEnvironmentVariable("PROBE_DUMP_PDF");
    if (!dump.isEmpty()) {
        QFile file(dump);
        if (file.open(QIODevice::WriteOnly)) file.write(bytes);
    }

    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY_WITH_TIMEOUT(tab->view()->isReady(), 5000);
    activateNativeWindow(application_->windowFor(tab));

    printf("\npage cyan (0,145,189) resolves to %s on this display\n",
           qPrintable(hex(converted)));
    for (int band = 0; band < kBands; ++band)
        printf("  band %2d: %s\n", band, kBandsByIndex[band].name);

    for (double zoom : {1.0, 1.35}) {
        QVERIFY(
            tab->navigate({{0, QPointF()}, ZoomState{ZoomMode::Manual, zoom}}));
        settle(500);
        for (auto mode : {AppearanceMode::Normal, AppearanceMode::Inverted}) {
            const QString label =
                QStringLiteral("%1 z%2")
                    .arg(mode == AppearanceMode::Normal ? "normal" : "inverted")
                    .arg(zoom);
            tab->setAppearance(mode);
            settle(500);
            auto *pdf = native(tab->view());
            QVERIFY(waitForNativeSettled(pdf));

            const QImage tileCapture = snapshot(pdf);
            const QVector<QRgb> tiles = sampleCapture(pdf, tileCapture);

            // Hold the temporary raster up the way a zoom would, then measure
            // the same bands on the same viewport.
            CGEventRef wheel = CGEventCreateScrollWheelEvent(
                nullptr, kCGScrollEventUnitPixel, 1, 0);
            [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:wheel]];
            CFRelease(wheel);
            settle(400);
            const QVector<QRgb> raster = sampleRaster(pdf);
            QVERIFY2(raster.size() == kBands, "the preview raster must be up");
            const QImage rasterCapture = snapshot(pdf);
            const QVector<QRgb> onScreen = sampleCapture(pdf, rasterCapture);

            const auto out = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
            if (!out.isEmpty()) {
                QDir().mkpath(out);
                const QString stem = QString(label).replace(' ', '-');
                tileCapture.save(
                    QStringLiteral("%1/tiles-%2.png").arg(out, stem));
                rasterCapture.save(
                    QStringLiteral("%1/raster-screen-%2.png").arg(out, stem));
            }

            printf("\n%s: tiles on screen / raster pixels / raster on screen\n",
                   qPrintable(label));
            for (int band = 0; band < kBands; ++band)
                printf(
                    "  %2d %-28s %s %s %s%s\n", band, kBandsByIndex[band].name,
                    qPrintable(hex(tiles[band])), qPrintable(hex(raster[band])),
                    qPrintable(hex(onScreen[band])),
                    kBandsByIndex[band].kind == DeclaresDevice ? "   (device)"
                                                               : "");

            // PDFKit's public page drawing is not a way to reproduce the tile
            // path: at the same image density it resolves like the raster. Only
            // Normal mode is compared, because the inverted surface is the
            // complement of the drawn bitmap rather than a different drawing.
            const QVector<QRgb> PDFKitDrawn =
                samplePDFKitDrawing([pdf.document pageAtIndex:0], 2.0);
            QVERIFY2(PDFKitDrawn.size() == kBands,
                     "PDFKit's own page drawing must render every band");
            for (int band = 0; band < kBands && mode == AppearanceMode::Normal;
                 ++band)
                QVERIFY2(
                    near(PDFKitDrawn[band], raster[band], 2),
                    qPrintable(
                        QStringLiteral("%1 band %2 (%3): PDFKit draws %4, "
                                       "the app's raster holds %5")
                            .arg(label, QString::number(band),
                                 kBandsByIndex[band].name,
                                 hex(PDFKitDrawn[band]), hex(raster[band]))));

            // Every band now agrees between the two surfaces, including the
            // device-declared ones: the revision's bytes declare a profile for
            // those images before PDFKit sees them (see the doc), so the tiles
            // convert them like the raster does. A regression here means the
            // rewrite stopped running or stopped covering a shape of image.
            for (int band = 0; band < kBands; ++band) {
                QVERIFY2(
                    near(tiles[band], onScreen[band], 3),
                    qPrintable(
                        QStringLiteral("%1 band %2 (%3) differs between the "
                                       "tiles %4 and the raster %5")
                            .arg(label, QString::number(band),
                                 kBandsByIndex[band].name, hex(tiles[band]),
                                 hex(onScreen[band]))));
            }

            // Leave the raster the way the next iteration expects it.
            [pdf accessibilityHitTest:NSZeroPoint];
            settle(400);
        }
    }
}

void AdapterTest::documentColorSurfaces() {
    const auto path = qEnvironmentVariable("MYPDFVIEWER_TEST_PDF");
    if (path.isEmpty()) QSKIP("Set MYPDFVIEWER_TEST_PDF to a document");
    const int page = qEnvironmentVariableIntValue("PROBE_PAGE");
    const double zoom = qEnvironmentVariableIsSet("PROBE_ZOOM")
                            ? qEnvironmentVariable("PROBE_ZOOM").toDouble()
                            : 1.0;
    auto *tab = application_->openFile(path);
    QVERIFY(tab);
    QTRY_VERIFY_WITH_TIMEOUT(tab->view()->isReady(), 20000);
    activateNativeWindow(application_->windowFor(tab));
    QVERIFY(
        tab->navigate({{page, QPointF()}, ZoomState{ZoomMode::Manual, zoom}}));
    settle(1200);
    tab->setAppearance(AppearanceMode::Normal);
    settle(600);
    auto *pdf = native(tab->view());
    QVERIFY(waitForNativeSettled(pdf, 5000));
    QVERIFY(previewSurface(pdf).hidden);
    const QImage tiles = snapshot(pdf);

    CGEventRef wheel =
        CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitPixel, 1, 0);
    [scrollSurface(pdf) scrollWheel:[NSEvent eventWithCGEvent:wheel]];
    CFRelease(wheel);
    settle(400);
    QVERIFY2(!previewSurface(pdf).hidden, "the temporary raster must be up");
    const QImage raster = snapshot(pdf);

    const auto out = qEnvironmentVariable("MYPDFVIEWER_CAPTURE_DIR");
    if (!out.isEmpty()) {
        QDir().mkpath(out);
        tiles.save(QStringLiteral("%1/diff-tiles-%2.png").arg(out).arg(page));
        raster.save(QStringLiteral("%1/diff-raster-%2.png").arg(out).arg(page));
    }

    // Only the page under test is compared: neighbouring pages sit at their own
    // whole-pixel handoff offsets, and a one-pixel shift there reads as a color
    // difference on every glyph edge.
    PDFPage *docPage = [pdf.document pageAtIndex:page];
    const NSRect pageBounds = [docPage boundsForBox:kPDFDisplayBoxMediaBox];
    const QPoint topLeft =
        capturePoint(pdf, tiles, docPage,
                     NSMakePoint(NSMinX(pageBounds), NSMaxY(pageBounds)));
    const QPoint bottomRight =
        capturePoint(pdf, tiles, docPage,
                     NSMakePoint(NSMaxX(pageBounds), NSMinY(pageBounds)));
    QRect pageArea = QRect(topLeft, bottomRight).normalized();
    pageArea &= tiles.rect().adjusted(4, 4, -4, -4);
    printf("page area %d,%d %dx%d\n", pageArea.x(), pageArea.y(),
           pageArea.width(), pageArea.height());

    // Both captures show the same viewport, so equal coordinates hold equal
    // page content once the whole-pixel handoff offset is registered.
    QPoint offset;
    double bestError = std::numeric_limits<double>::infinity();
    for (int dy = -2; dy <= 2; ++dy)
        for (int dx = -2; dx <= 2; ++dx) {
            double error = 0;
            int counted = 0;
            for (int y = pageArea.top(); y <= pageArea.bottom(); y += 7)
                for (int x = pageArea.left(); x <= pageArea.right(); x += 7) {
                    const QRgb a = tiles.pixel(x, y);
                    const QRgb b = raster.pixel(x + dx, y + dy);
                    error += std::abs(qRed(a) - qRed(b)) +
                             std::abs(qGreen(a) - qGreen(b)) +
                             std::abs(qBlue(a) - qBlue(b));
                    ++counted;
                }
            error /= counted;
            if (error < bestError) {
                bestError = error;
                offset = QPoint(dx, dy);
            }
        }

    int worst = 0, over8 = 0, total = 0;
    int over32 = 0, over64 = 0;
    qint64 sumDiff = 0;
    QPoint worstAt;
    QRgb worstTile = 0, worstRaster = 0;
    QRect affected, strong;
    for (int y = pageArea.top(); y <= pageArea.bottom(); ++y)
        for (int x = pageArea.left(); x <= pageArea.right(); ++x) {
            const QRgb a = tiles.pixel(x, y);
            const QRgb b = raster.pixel(x + offset.x(), y + offset.y());
            // The window background around the page is not page content.
            if (qRed(a) == 0x32 && qGreen(a) == 0x32 && qBlue(a) == 0x32)
                continue;
            ++total;
            const int diff = std::max({std::abs(qRed(a) - qRed(b)),
                                       std::abs(qGreen(a) - qGreen(b)),
                                       std::abs(qBlue(a) - qBlue(b))});
            if (diff > 8) {
                ++over8;
                affected |= QRect(x, y, 1, 1);
            }
            if (diff > 32) {
                ++over32;
                strong |= QRect(x, y, 1, 1);
            }
            if (diff > 64) ++over64;
            sumDiff += diff;
            if (diff > worst) {
                worst = diff;
                worstAt = QPoint(x, y);
                worstTile = a;
                worstRaster = b;
            }
        }
    printf("page %d zoom %.3f: offset %d,%d; mean channel difference %.2f over "
           "%d page pixels, %d over 8 levels (%.1f%%), worst %d at (%d,%d) "
           "tiles %s raster %s\n",
           page, zoom, offset.x(), offset.y(),
           total ? double(sumDiff) / total : 0.0, total, over8,
           total ? 100.0 * over8 / total : 0.0, worst, worstAt.x(), worstAt.y(),
           qPrintable(hex(worstTile)), qPrintable(hex(worstRaster)));
    printf("  over 32 levels: %d (%.1f%%), over 64: %d (%.1f%%)\n", over32,
           total ? 100.0 * over32 / total : 0.0, over64,
           total ? 100.0 * over64 / total : 0.0);
    if (!affected.isEmpty())
        printf("  differing region %d,%d %dx%d\n", affected.x(), affected.y(),
               affected.width(), affected.height());
    if (!strong.isEmpty())
        printf("  large differences within %d,%d %dx%d\n", strong.x(),
               strong.y(), strong.width(), strong.height());
}
