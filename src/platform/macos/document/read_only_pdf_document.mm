#include "platform/macos/rendering/page_raster.h"
#include "read_only_pdf_document.h"

@implementation ReadOnlyPDFDocument
- (Class)pageClass {
    return [ReadOnlyPDFPage class];
}
@end

@implementation ReadOnlyPDFPage
- (NSImage *)thumbnailOfSize:(NSSize)size forBox:(PDFDisplayBox)box {
    NSImage *image = [super thumbnailOfSize:size forBox:box];

    if (!((ReadOnlyPDFDocument *)self.document).inverted) return image;
    CGImageRef original = [image CGImageForProposedRect:nullptr
                                                context:nil
                                                  hints:nil];

    if (!original) return image;
    const size_t width = CGImageGetWidth(original),
                 height = CGImageGetHeight(original);
    CGContextRef context =
        CGBitmapContextCreate(nullptr, width, height, 8, 0,
                              CGImageGetColorSpace(original), pageBitmapFormat);

    if (!context) return image;
    CGContextSetRGBFillColor(context, 1, 1, 1, 1);
    CGContextFillRect(context, CGRectMake(0, 0, width, height));
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), original);
    invertBitmap(context);
    CGImageRef inverted = CGBitmapContextCreateImage(context);
    NSImage *result = [[NSImage alloc] initWithCGImage:inverted
                                                  size:image.size];
    CGImageRelease(inverted);
    CGContextRelease(context);

    return result;
}
- (NSArray<PDFAnnotation *> *)annotations {
    NSArray<PDFAnnotation *> *annotations = [super annotations];

    for (PDFAnnotation *annotation in annotations)
        if ([annotation.type isEqualToString:@"Widget"])
            annotation.readOnly = YES;

    return annotations;
}
@end

ReadOnlyPDFDocument *makeDocument(const QByteArray &bytes) {
    // QByteArray copies share immutable storage. Let NSData retain that
    // storage rather than copying the entire PDF for each native document.
    const QByteArray backing = bytes;
    NSData *data = [[NSData alloc]
        initWithBytesNoCopy:const_cast<char *>(bytes.constData())
                     length:bytes.size()
                deallocator:^(void *, NSUInteger) { (void)backing; }];

    return [[ReadOnlyPDFDocument alloc] initWithData:data];
}

PDFDocument *makeRasterDocument(PdfRevision revision) {
    // The source bytes are immutable for the lifetime of this NSData.
    const auto &bytes = revision->bytes();
    NSData *data = [[NSData alloc]
        initWithBytesNoCopy:const_cast<char *>(bytes.constData())
                     length:bytes.size()
                deallocator:^(void *, NSUInteger) { (void)revision; }];

    return [[ReadOnlyPDFDocument alloc] initWithData:data];
}
