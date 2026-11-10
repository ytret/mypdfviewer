#include "pdf_view.h"

#include <QFileInfo>
#include <QVBoxLayout>
#include <QWindow>
#include <algorithm>

#import <AppKit/AppKit.h>
#import <CoreImage/CoreImage.h>
#import <PDFKit/PDFKit.h>

// No markup menu. Selection, copying, native links, and scrolling remain
// native.
@interface ReadOnlyPDFView : PDFView
@end

@implementation ReadOnlyPDFView
- (NSMenu *)menuForEvent:(NSEvent *)event {
    (void)event;
    return nil;
}
@end

// Make form widgets read-only as PDFKit loads pages, without eagerly parsing
// every page of a large manual. Only the in-memory document is affected.
@interface ReadOnlyPDFPage : PDFPage
@end

@implementation ReadOnlyPDFPage
- (NSArray<PDFAnnotation *> *)annotations {
    NSArray<PDFAnnotation *> *annotations = [super annotations];
    for (PDFAnnotation *annotation in annotations) {
        if ([annotation.type isEqualToString:PDFAnnotationSubtypeWidget] &&
            !annotation.isReadOnly)
            annotation.readOnly = YES;
    }
    return annotations;
}
@end

@interface DocumentDelegate : NSObject <PDFDocumentDelegate>
@end

@implementation DocumentDelegate
- (Class)classForPage {
    return [ReadOnlyPDFPage class];
}
@end

namespace {
class MacPdfView final : public PdfView {
  public:
    MacPdfView() {
        delegate_ = [DocumentDelegate new];
        view_ =
            [[ReadOnlyPDFView alloc] initWithFrame:NSMakeRect(0, 0, 1000, 800)];
        view_.displayMode = kPDFDisplaySinglePageContinuous;
        view_.displayDirection = kPDFDisplayDirectionVertical;
        view_.displayBox = kPDFDisplayBoxCropBox;
        view_.minScaleFactor = 0.1;
        view_.maxScaleFactor = 10.0;
        view_.autoScales = YES;

        // Host the real NSView: Qt never rasterizes or rescales the PDF output.
        auto *window =
            QWindow::fromWinId(reinterpret_cast<WId>((__bridge void *)view_));
        container_ = QWidget::createWindowContainer(window, this);
        container_->setFocusPolicy(Qt::StrongFocus);
        auto *layout = new QVBoxLayout(this);
        layout->setContentsMargins(0, 0, 0, 0);
        layout->addWidget(container_);
    }

    ~MacPdfView() override {
        // Qt's foreign window must die before ARC releases its native NSView.
        delete container_;
        view_.document = nil;
    }

    bool openFile(const QString &path, QString &error) override {
        if (!QFileInfo(path).isFile() || !QFileInfo(path).isReadable()) {
            error = "The file does not exist or cannot be read.";
            return false;
        }
        NSURL *url = [NSURL fileURLWithPath:path.toNSString()];
        PDFDocument *document = [[PDFDocument alloc] initWithURL:url];
        if (!document) {
            error = "PDFKit could not load this file as a PDF.";
            return false;
        }
        if (document.isLocked) {
            error = "This PDF is password-protected. Password entry is not "
                    "part of this experiment.";
            return false;
        }
        document.delegate = delegate_;
        if (document.pageCount == 0) {
            error = "This PDF contains no pages.";
            return false;
        }
        view_.document = document;
        fitWidth();
        return true;
    }

    int pageCount() const override {
        return static_cast<int>(view_.document.pageCount);
    }
    int currentPage() const override {
        PDFPage *page = view_.currentPage;
        return page ? static_cast<int>([view_.document indexForPage:page]) + 1
                    : 0;
    }
    void goToPage(int page) override {
        if (page >= 1 && page <= pageCount())
            [view_ goToPage:[view_.document pageAtIndex:page - 1]];
    }
    double scaleFactor() const override { return view_.scaleFactor; }
    void setScaleFactor(double factor) override {
        view_.autoScales = NO;
        view_.scaleFactor = std::clamp(factor, 0.1, 10.0);
    }
    void fitWidth() override { view_.autoScales = YES; }
    void setInverted(bool inverted) override {
        if (inverted == inverted_) return;
        inverted_ = inverted;
        if (inverted) {
            wasLayerBacked_ = view_.wantsLayer;
            view_.wantsLayer = YES;
            view_.contentFilters =
                @[ [CIFilter filterWithName:@"CIColorInvert"] ];
        } else {
            view_.contentFilters = @[];
            view_.wantsLayer = wasLayerBacked_;
        }
    }

  private:
    ReadOnlyPDFView *__strong view_;
    DocumentDelegate *__strong delegate_;
    QWidget *container_ = nullptr;
    bool inverted_ = false;
    bool wasLayerBacked_ = false;
};
} // namespace

std::unique_ptr<PdfView> createPdfView() {
    return std::make_unique<MacPdfView>();
}
