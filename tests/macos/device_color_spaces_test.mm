// Tests for the in-memory image color space rewrite.
//
// The rewrite exists so that PDFKit's tile renderer and the app's preview
// rasters resolve a device-RGB image the same way; the measurements behind it
// are in docs/architecture/macos/color-management.md. These tests pin the parts
// a document may vary: where the cross-reference lives, encryption, object
// streams, and malformed files, where the rewrite must leave the bytes alone.
#include "platform/macos/document/device_color_spaces.h"

#include <QTest>

#import <CoreGraphics/CoreGraphics.h>
#import <PDFKit/PDFKit.h>

namespace {

constexpr int kImageW = 8;
constexpr int kImageH = 8;

// A PDF whose single page paints one image with the requested color space
// declaration. `useXrefStream` writes a cross-reference stream and packs the
// catalog and page tree into an object stream, the layout modern producers and
// this repository's ARM manual use.
QByteArray fixture(const QByteArray &colorSpace, bool useXrefStream = false,
                   bool encrypted = false,
                   const QByteArray &profile = QByteArray()) {
    QByteArray image;
    for (int i = 0; i < kImageW * kImageH; ++i) {
        if (colorSpace.startsWith("/DeviceCMYK"))
            image += QByteArray("\xE0\x10\x80\x00", 4);
        else
            image += QByteArray("\x00\x91\xBD", 3);
    }
    const QByteArray content = "q 100 0 0 100 10 10 cm /Im0 Do Q";

    QList<QByteArray> objects;
    objects << "<< /Type /Catalog /Pages 2 0 R >>"
            << "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"
            << "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 120 120] "
               "/Resources << /XObject << /Im0 5 0 R >> >> /Contents 4 0 R >>"
            << "<< /Length " + QByteArray::number(content.size()) +
                   " >>\nstream\n" + content + "\nendstream"
            << "<< /Type /XObject /Subtype /Image /Width " +
                   QByteArray::number(kImageW) + " /Height " +
                   QByteArray::number(kImageH) + " /ColorSpace " + colorSpace +
                   " /BitsPerComponent 8 /Length " +
                   QByteArray::number(image.size()) + " >>\nstream\n" + image +
                   "\nendstream";
    if (!profile.isEmpty())
        objects << "<< /N 3 /Alternate /DeviceRGB /Length " +
                       QByteArray::number(profile.size()) + " >>\nstream\n" +
                       profile + "\nendstream";

    QByteArray bytes = "%PDF-1.7\n%\xE2\xE3\xCF\xD3\n";
    QList<int> offsets;
    QByteArray packed;
    if (!useXrefStream) {
        for (int i = 0; i < objects.size(); ++i) {
            offsets << bytes.size();
            bytes += QByteArray::number(i + 1) + " 0 obj\n" + objects.at(i) +
                     "\nendobj\n";
        }
        const int xref = bytes.size();
        bytes += "xref\n0 " + QByteArray::number(objects.size() + 1) +
                 "\n0000000000 65535 f \n";
        for (int offset : offsets)
            bytes += QByteArray::number(offset).rightJustified(10, '0') +
                     " 00000 n \n";
        bytes += "trailer\n<< /Size " + QByteArray::number(objects.size() + 1) +
                 " /Root 1 0 R";
        if (encrypted) bytes += " /Encrypt << /Filter /Standard >>";
        bytes += " >>\nstartxref\n" + QByteArray::number(xref) + "\n%%EOF\n";
        return bytes;
    }

    // Objects 1-3 live in object stream 6; objects 4 and 5 stay streams.
    const QByteArray header =
        "1 0 2 " + QByteArray::number(objects.at(0).size()) + " 3 " +
        QByteArray::number(objects.at(0).size() + objects.at(1).size());
    packed = header + "\n" + objects.at(0) + objects.at(1) + objects.at(2);
    for (int i = 3; i < objects.size(); ++i) {
        offsets << bytes.size();
        bytes += QByteArray::number(i + 1) + " 0 obj\n" + objects.at(i) +
                 "\nendobj\n";
    }
    const int objectStreamOffset = bytes.size();
    bytes += "6 0 obj\n<< /Type /ObjStm /N 3 /First " +
             QByteArray::number(header.size() + 1) + " /Length " +
             QByteArray::number(packed.size()) + " >>\nstream\n" + packed +
             "\nendstream\nendobj\n";

    const int xrefOffset = bytes.size();
    // /W [1 4 2]; entries 0 (free), 1-3 (in object stream 6), 4-5 (offsets),
    // 6 (the object stream itself).
    QByteArray table;
    auto entry = [&](int type, qint64 field, int generation) {
        table += char(type);
        for (int b = 3; b >= 0; --b)
            table += char((field >> (8 * b)) & 0xFF);
        table += char(generation >> 8);
        table += char(generation & 0xFF);
    };
    entry(0, 0, 65535);
    for (int i = 0; i < 3; ++i)
        entry(2, 6, i); // object stream 6, index i
    entry(1, offsets.at(0), 0);
    entry(1, offsets.at(1), 0);
    entry(1, objectStreamOffset, 0);
    entry(1, xrefOffset, 0); // a stream's table covers every /Size entry
    bytes += "7 0 obj\n<< /Type /XRef /Size 8 /W [1 4 2] /Root 1 0 R" +
             QByteArray(encrypted ? " /Encrypt << /Filter /Standard >>" : "") +
             " /Length " + QByteArray::number(table.size()) + " >>\nstream\n" +
             table + "\nendstream\nendobj\n";
    bytes += "startxref\n" + QByteArray::number(xrefOffset) + "\n%%EOF\n";
    return bytes;
}

// The profile the rewrite declares, so an already-profiled fixture is valid.
QByteArray profileData() {
    QByteArray result;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (CFDataRef profile = CGColorSpaceCopyICCData(space)) {
        result = QByteArray(
            reinterpret_cast<const char *>(CFDataGetBytePtr(profile)),
            int(CFDataGetLength(profile)));
        CFRelease(profile);
    }
    CGColorSpaceRelease(space);
    return result;
}

int pageCount(const QByteArray &bytes) {
    @autoreleasepool {
        PDFDocument *document = [[PDFDocument alloc]
            initWithData:[NSData dataWithBytes:bytes.data()
                                        length:bytes.size()]];
        return document ? int(document.pageCount) : -1;
    }
}

// The value of /ColorSpace at or after `from`, bracket aware, so arrays read
// whole instead of stopping at the first nested name.
QByteArray colorSpaceValue(const QByteArray &bytes, int from) {
    const int at = bytes.indexOf("/ColorSpace", from);
    if (at < 0) return {};
    int position = at + 11;
    while (position < bytes.size() && bytes.at(position) == ' ')
        ++position;
    if (bytes.at(position) == '[') {
        int depth = 0;
        for (int i = position; i < bytes.size(); ++i) {
            if (bytes.at(i) == '[') ++depth;
            if (bytes.at(i) == ']' && --depth == 0)
                return bytes.mid(position, i - position + 1);
        }
        return {};
    }
    int end = position;
    while (end < bytes.size() && bytes.at(end) != '/' && bytes.at(end) != '>' &&
           bytes.at(end) != '\n')
        ++end;
    return bytes.mid(position, end - position).trimmed();
}

// The rewrite appends a revised object rather than editing the original, so the
// reader sees the last declaration in the file.
QByteArray lastDeclaredColorSpace(const QByteArray &bytes) {
    return colorSpaceValue(bytes, bytes.lastIndexOf("/ColorSpace"));
}

} // namespace

class DeviceColorSpacesTest : public QObject {
    Q_OBJECT

  private slots:
    void deviceImagesGainProfile();
    void indexedBaseGainsProfile();
    void explicitProfileIsLeftAlone();
    void rewriteIsIdempotent();
    void xrefStreamFileIsUpdated();
    void fileWithAnUpdateIsExtended();
    void encryptedFileIsLeftAlone();
    void malformedFilesAreLeftAlone();
    void nonDeviceColorsAreLeftAlone();
};

void DeviceColorSpacesTest::deviceImagesGainProfile() {
    const QByteArray original = fixture("/DeviceRGB");
    const QByteArray patched = promoteImageColorSpaces(original);
    QVERIFY(patched != original);
    QVERIFY(patched.contains("/ICCBased"));
    QCOMPARE(pageCount(patched), 1);
    QVERIFY(lastDeclaredColorSpace(patched).startsWith("[/ICCBased"));
}

void DeviceColorSpacesTest::indexedBaseGainsProfile() {
    const QByteArray original =
        fixture("[/Indexed /DeviceRGB 1 <0091BD 3F8FB9>]");
    const QByteArray patched = promoteImageColorSpaces(original);
    QVERIFY(patched != original);
    QVERIFY(lastDeclaredColorSpace(patched).startsWith("[/Indexed [/ICCBased"));
    QCOMPARE(pageCount(patched), 1);
}

void DeviceColorSpacesTest::explicitProfileIsLeftAlone() {
    const QByteArray original =
        fixture("[/ICCBased 6 0 R]", false, false, profileData());
    QCOMPARE(promoteImageColorSpaces(original), original);
}

void DeviceColorSpacesTest::rewriteIsIdempotent() {
    const QByteArray once = promoteImageColorSpaces(fixture("/DeviceRGB"));
    QCOMPARE(promoteImageColorSpaces(once), once);
}

void DeviceColorSpacesTest::xrefStreamFileIsUpdated() {
    const QByteArray original = fixture("/DeviceRGB", true);
    QCOMPARE(pageCount(original), 1);
    const QByteArray patched = promoteImageColorSpaces(original);
    QVERIFY(patched != original);
    QVERIFY(patched.contains("/ICCBased"));
    QCOMPARE(pageCount(patched), 1);
    // The update repeats the section style it extends.
    QVERIFY(patched.contains("/Type /XRef"));
}

// Many files in the wild already end in an incremental update, so the chain
// below the last section has to stay reachable.
void DeviceColorSpacesTest::fileWithAnUpdateIsExtended() {
    QByteArray original = fixture("/DeviceRGB");
    const int startxrefAt = original.lastIndexOf("startxref");
    const int previous =
        original.mid(startxrefAt + 9).trimmed().split('\n').value(0).toInt();
    // A later section adding only an /Info object.
    const int info = original.size();
    original += "6 0 obj\n<< /Title (updated) >>\nendobj\n";
    const int xref = original.size();
    original +=
        "xref\n6 1\n" + QByteArray::number(info).rightJustified(10, '0') +
        " 00000 n \ntrailer\n<< /Size 7 /Prev " + QByteArray::number(previous) +
        " /Root 1 0 R /Info 6 0 R >>\nstartxref\n" + QByteArray::number(xref) +
        "\n%%EOF\n";
    QCOMPARE(pageCount(original), 1);

    const QByteArray patched = promoteImageColorSpaces(original);
    QVERIFY(patched != original);
    QVERIFY(patched.contains("/ICCBased"));
    QVERIFY(patched.contains("/Info 6 0 R"));
    QCOMPARE(pageCount(patched), 1);
}

void DeviceColorSpacesTest::encryptedFileIsLeftAlone() {
    const QByteArray original = fixture("/DeviceRGB", false, true);
    QCOMPARE(promoteImageColorSpaces(original), original);
}

void DeviceColorSpacesTest::malformedFilesAreLeftAlone() {
    const QByteArray original = fixture("/DeviceRGB");
    // A cross-reference offset that points nowhere.
    QByteArray broken = original;
    broken.replace("startxref\n", "startxref\n1");
    QCOMPARE(promoteImageColorSpaces(broken), broken);
    // Truncated after the header.
    QCOMPARE(promoteImageColorSpaces(original.left(200)), original.left(200));
    // Not a PDF at all.
    const QByteArray garbage = "not a pdf at all, just some bytes";
    QCOMPARE(promoteImageColorSpaces(garbage), garbage);
    // Empty input.
    QCOMPARE(promoteImageColorSpaces(QByteArray()), QByteArray());
}

void DeviceColorSpacesTest::nonDeviceColorsAreLeftAlone() {
    const QByteArray cmyk = fixture("/DeviceCMYK");
    QCOMPARE(promoteImageColorSpaces(cmyk), cmyk);
}

QTEST_MAIN(DeviceColorSpacesTest)
#include "device_color_spaces_test.moc"
