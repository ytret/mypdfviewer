#include "documents/file_snapshot.h"
#include "pdf_view.h"

#include <QApplication>
#include <QShowEvent>
#include <QStyleHints>
#include <QThread>
#include <QTimer>
#include <algorithm>
#include <cmath>
#include <utility>

#import <AppKit/AppKit.h>
#import <CoreImage/CoreImage.h>
#import <PDFKit/PDFKit.h>
#import <QuartzCore/QuartzCore.h>

@interface ReadOnlyPDFView : PDFView
@property(nonatomic, copy) void (^linkIntent)
    (PDFDestination *, NSEventModifierFlags);
@property(nonatomic, copy) void (^geometryChanged)(void);
@property(nonatomic, copy) void (^geometryWillChange)(void);
@property(nonatomic, copy) void (^focusIntent)(void);
@property(nonatomic) BOOL consumedLink;
@end

@implementation ReadOnlyPDFView
- (NSMenu *)menuForEvent:(NSEvent *)event {
    (void)event;
    return nil;
}
- (void)setFrameSize:(NSSize)size {
    if (NSEqualSizes(size, self.frame.size)) return;
    if (self.geometryWillChange) self.geometryWillChange();
    [super setFrameSize:size];
    if (self.geometryChanged) self.geometryChanged();
}
- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    if (self.geometryChanged) self.geometryChanged();
}
- (void)mouseDown:(NSEvent *)event {
    if (self.focusIntent) self.focusIntent();
    self.consumedLink = NO;
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    PDFPage *page = [self pageForPoint:point nearest:NO];
    PDFAnnotation *annotation =
        [page annotationAtPoint:[self convertPoint:point toPage:page]];
    if ([annotation.type isEqualToString:@"Link"]) {
        // Consume before PDFKit sees the gesture, including destination-only
        // links. Cmd-click must never first move the source view.
        self.consumedLink = YES;
        PDFDestination *destination = annotation.destination;
        if ([annotation.action isKindOfClass:[PDFActionGoTo class]])
            destination = ((PDFActionGoTo *)annotation.action).destination;
        if (destination && self.linkIntent)
            self.linkIntent(destination, event.modifierFlags);
        else if ([annotation.action isKindOfClass:[PDFActionURL class]])
            [self performAction:annotation.action];
        return;
    }
    [super mouseDown:event];
}
- (void)mouseDragged:(NSEvent *)event {
    if (!self.consumedLink) [super mouseDragged:event];
}
- (void)mouseUp:(NSEvent *)event {
    if (self.consumedLink) {
        self.consumedLink = NO;
        return;
    }
    [super mouseUp:event];
}
- (void)performAction:(PDFAction *)action {
    if ([action isKindOfClass:[PDFActionGoTo class]] && self.linkIntent)
        self.linkIntent(((PDFActionGoTo *)action).destination,
                        NSApp.currentEvent.modifierFlags);
    else if ([action isKindOfClass:[PDFActionURL class]]) {
        NSURL *url = ((PDFActionURL *)action).URL;
        NSString *scheme = url.scheme.lowercaseString;
        if ([scheme isEqualToString:@"https"] ||
            [scheme isEqualToString:@"http"])
            [[NSWorkspace sharedWorkspace] openURL:url];
    }
    // Never execute remote-file, JavaScript, print, or editing actions.
}
// Application history will own Back/Forward; never use PDFKit's stack.
- (void)goBack:(id)sender {
    (void)sender;
}
- (void)goForward:(id)sender {
    (void)sender;
}
@end

@interface ReadOnlyPDFPage : PDFPage
@end
@implementation ReadOnlyPDFPage
- (NSArray<PDFAnnotation *> *)annotations {
    NSArray<PDFAnnotation *> *annotations = [super annotations];
    for (PDFAnnotation *annotation in annotations)
        if ([annotation.type isEqualToString:@"Widget"])
            annotation.readOnly = YES;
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
void assertGuiThread() { Q_ASSERT(QThread::currentThread() == qApp->thread()); }

// Transform PDF coordinates to a rotated, top-left crop-box fraction.
QPointF normalizedPoint(PDFPage *page, NSPoint point) {
    NSRect box = [page boundsForBox:kPDFDisplayBoxCropBox];
    double x = (point.x - NSMinX(box)) / box.size.width;
    double y = (point.y - NSMinY(box)) / box.size.height;
    switch ((page.rotation % 360 + 360) % 360) {
    case 90:
        return {y, x};
    case 180:
        return {1 - x, y};
    case 270:
        return {1 - y, 1 - x};
    default:
        return {x, 1 - y};
    }
}
std::optional<Destination> convertDestination(PDFDocument *document,
                                              PDFDestination *native) {
    if (!native || !native.page) return std::nullopt;
    NSUInteger index = [document indexForPage:native.page];
    if (index == NSNotFound || index >= document.pageCount) return std::nullopt;
    NSPoint point = native.point;
    NSRect box = [native.page boundsForBox:kPDFDisplayBoxCropBox];
    // PDFKit uses kPDFDestinationUnspecifiedValue for omitted coordinates.
    if (!std::isfinite(point.x) || point.x == kPDFDestinationUnspecifiedValue)
        point.x = NSMinX(box);
    if (!std::isfinite(point.y) || point.y == kPDFDestinationUnspecifiedValue)
        point.y = NSMaxY(box);
    Destination result{
        {static_cast<int>(index), normalizedPoint(native.page, point)},
        std::nullopt};
    if (std::isfinite(native.zoom) && native.zoom > 0 &&
        native.zoom != kPDFDestinationUnspecifiedValue)
        result.zoom = ZoomState{ZoomMode::Manual, native.zoom};
    return result;
}
PDFDocument *makeDocument(const QByteArray &bytes, DocumentDelegate *delegate) {
    NSData *data = [NSData dataWithBytes:bytes.constData() length:bytes.size()];
    PDFDocument *document = [[PDFDocument alloc] initWithData:data];
    document.delegate = delegate;
    // PDFKit can create page zero during initWithData, before its delegate
    // exists. Harden that already-cached page explicitly; later pages use
    // ReadOnlyPDFPage lazily through the delegate.
    for (PDFAnnotation *annotation in [document pageAtIndex:0].annotations)
        if ([annotation.type isEqualToString:@"Widget"])
            annotation.readOnly = YES;
    return document;
}
NSClipView *clipView(PDFView *view) {
    return (NSClipView *)[view.documentView enclosingScrollView].contentView;
}
Qt::KeyboardModifiers modifiers(NSEventModifierFlags flags) {
    Qt::KeyboardModifiers result;
    // Qt maps macOS Command to ControlModifier, Control to MetaModifier.
    if (flags & NSEventModifierFlagCommand) result |= Qt::ControlModifier;
    if (flags & NSEventModifierFlagControl) result |= Qt::MetaModifier;
    if (flags & NSEventModifierFlagShift) result |= Qt::ShiftModifier;
    if (flags & NSEventModifierFlagOption) result |= Qt::AltModifier;
    return result;
}

class MacPdfView final : public PdfView {
  public:
    MacPdfView() {
        assertGuiThread();
        delegate_ = [DocumentDelegate new];
        observers_ = [NSMutableArray new];
        view_ =
            [[ReadOnlyPDFView alloc] initWithFrame:NSMakeRect(0, 0, 1000, 800)];
        view_.displayMode = kPDFDisplaySinglePageContinuous;
        view_.displayDirection = kPDFDisplayDirectionVertical;
        view_.displayBox = kPDFDisplayBoxCropBox;
        view_.minScaleFactor = 0.1;
        view_.maxScaleFactor = 10.0;
        view_.autoScales = NO;
        connect(qApp->styleHints(), &QStyleHints::colorSchemeChanged, this,
                [this] { updateChrome(); });
        updateChrome();
        view_.linkIntent =
            ^(PDFDestination *destination, NSEventModifierFlags flags) {
              if (auto target = convertDestination(view_.document, destination))
                  emit navigationRequested(*target, modifiers(flags));
            };
        view_.geometryWillChange = ^{
          // Preserve PDF coordinates before PDFKit changes its viewport/layout.
          // Keep the same intent through subsequent native layout callbacks.
          if (ready_ && !applying_ && !pending_) {
              auto state = captureState();
              // Native scroll origins are rounded to backing pixels. Reuse the
              // unrounded PDF anchor if the reader has not scrolled since our
              // last apply, rather than accumulating that rounding on resize.
              if (appliedAnchor_ && state.anchor.page == appliedAnchor_->page &&
                  state.anchor.position == appliedAnchor_->position)
                  state.anchor = requestedAnchor_;
              pending_ = state;
          }
        };
        view_.geometryChanged = ^{ scheduleUpdate(true); };
        setFocusPolicy(Qt::StrongFocus);
        // Host PDFKit directly in this widget's NSView. A foreign QWindow can
        // become Qt's focus window without owning the reader's native menubar.
        // Keep the real Qt host window responsible for activation and menus.
        NSView *host = (__bridge NSView *)(reinterpret_cast<void *>(winId()));
        view_.frame = host.bounds;
        view_.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [host addSubview:view_];
        view_.focusIntent = ^{ focusDocument(); };
        observe(PDFViewPageChangedNotification, view_, false);
        observe(PDFViewScaleChangedNotification, view_, false);
        observe(PDFViewDocumentChangedNotification, view_, true);
        observe(PDFViewVisiblePagesChangedNotification, view_, false);
    }
    ~MacPdfView() override {
        assertGuiThread();
        view_.linkIntent = nil;
        view_.geometryChanged = nil;
        view_.geometryWillChange = nil;
        view_.focusIntent = nil;
        for (id token in observers_)
            [[NSNotificationCenter defaultCenter] removeObserver:token];
        // Context-bound queued Qt callbacks are cancelled by QObject teardown.
        [view_ removeFromSuperview];
        view_.document = nil;
    }
    bool attachRevision(PdfRevision revision, QString &error) override {
        assertGuiThread();
        if (!revision || revision->pageCount() <= 0) {
            error = "No valid document revision supplied.";
            return false;
        }
        // Independent PDFKit objects avoid selection/form/cache interaction
        // between views. Immutable backing bytes and metadata remain shared.
        PDFDocument *candidate = makeDocument(revision->bytes(), delegate_);
        if (!candidate || candidate.isLocked ||
            candidate.pageCount !=
                static_cast<NSUInteger>(revision->pageCount())) {
            error = "PDFKit could not attach this revision.";
            return false;
        }
        ready_ = false;
        appliedAnchor_.reset();
        revision_ = std::move(revision);
        pending_ = ViewState{};
        view_.document = candidate;
        observeClip();
        scheduleUpdate(true);
        return true;
    }
    PdfRevision revision() const override { return revision_; }
    bool isReady() const override { return ready_; }
    ViewState captureState() const override {
        // A queued navigation/restore is already the tab's intended state.
        // Preserve it if a checkpoint or quit occurs before the native update.
        if (pending_) return *pending_;
        ViewState result;
        result.zoom = zoom_;
        result.zoom.factor = view_.scaleFactor;
        result.appearance = appearance_;
        NSClipView *clip = clipView(view_);
        if (!revision_ || !clip) return result;
        NSView *documentView = view_.documentView;
        NSRect visible = clip.documentVisibleRect;
        NSPoint topLeft = NSMakePoint(NSMinX(visible), documentView.isFlipped
                                                           ? NSMinY(visible)
                                                           : NSMaxY(visible));
        NSPoint inView = [view_ convertPoint:topLeft fromView:documentView];
        // Use the viewport's horizontal center to identify the top page.
        // A wide preceding (rotated) page can otherwise be nearer to the left
        // margin than the page actually occupying the viewport.
        inView.x = NSMidX(view_.bounds);
        // Fit Page can expose the preceding page's edge above PDFKit's page
        // gutter, especially at the end of the document. Ignore that gutter
        // when choosing the page, but retain the true viewport origin below.
        const double inset = std::min(16.0, view_.bounds.size.height / 4);
        inView.y += view_.isFlipped ? inset : -inset;
        PDFPage *page = [view_ pageForPoint:inView nearest:YES];
        if (!page) return result;
        result.anchor.page =
            static_cast<int>([view_.document indexForPage:page]);
        NSRect rect = pageRect(page);
        result.anchor.position = {
            (topLeft.x - NSMinX(rect)) / rect.size.width,
            documentView.isFlipped
                ? (topLeft.y - NSMinY(rect)) / rect.size.height
                : (NSMaxY(rect) - topLeft.y) / rect.size.height};
        return result;
    }
    void restoreState(const ViewState &state) override {
        pending_ = state;
        scheduleUpdate(true);
    }
    bool navigate(const Destination &destination) override {
        if (!revision_ || destination.anchor.page < 0 ||
            destination.anchor.page >= pageCount() ||
            !std::isfinite(destination.anchor.position.x()) ||
            !std::isfinite(destination.anchor.position.y()))
            return false;
        ViewState state = pending_.value_or(captureState());
        state.anchor = destination.anchor;
        if (destination.zoom) state.zoom = *destination.zoom;
        restoreState(state);
        return true;
    }
    void setZoom(ZoomState zoom) override {
        ViewState state = pending_.value_or(captureState());
        state.zoom = zoom;
        restoreState(state);
    }
    void setAppearanceMode(AppearanceMode mode) override {
        appearance_ = mode;
        if (pending_) pending_->appearance = mode;
    }
    void setInverted(bool inverted) override {
        inverted_ = inverted;
        updateDocumentFilter();
    }

    void copySelection() override { [view_ copy:nil]; }
    void focusDocument() override {
        setFocus(Qt::OtherFocusReason);
        [view_.window makeFirstResponder:view_];
    }

    void focusControl(QWidget *control) override {
        control->setFocus(Qt::OtherFocusReason);
        NSView *host = (__bridge NSView *)(reinterpret_cast<void *>(
            control->window()->winId()));
        [host.window makeFirstResponder:host];
    }

  protected:
    void showEvent(QShowEvent *event) override {
        PdfView::showEvent(event);
        scheduleUpdate(true);
    }

  private:
    void updateChrome() {
        // Native chrome follows the UI, independently of the PDF override.
        const bool dark =
            qApp->styleHints()->colorScheme() == Qt::ColorScheme::Dark;
        if (chromeDocument_ == view_.documentView && chromeDark_ == dark)
            return;
        chromeDocument_ = view_.documentView;
        chromeDark_ = dark;
        view_.appearance =
            [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua
                                               : NSAppearanceNameAqua];
        [view_.appearance performAsCurrentDrawingAppearance:^{
          view_.backgroundColor = NSColor.windowBackgroundColor;
          NSScrollView *scroll = [view_.documentView enclosingScrollView];
          scroll.backgroundColor = NSColor.windowBackgroundColor;
          scroll.contentView.backgroundColor = NSColor.windowBackgroundColor;
        }];
    }
    void updateDocumentFilter() {
        NSView *document = view_.documentView;
        const CGFloat scale = std::max(1.0, view_.window.backingScaleFactor);
        if (filteredDocument_ == document && filterInverted_ == inverted_ &&
            (!inverted_ || filterScale_ == scale))
            return;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (filteredDocument_ != document) {
            filteredDocument_.contentFilters = @[];
            if (wasLayerBacked_)
                filteredDocument_.layer.contentsScale = originalContentsScale_;
            filteredDocument_.wantsLayer = wasLayerBacked_;
            filteredDocument_ = document;
            wasLayerBacked_ = document.wantsLayer;
            originalContentsScale_ = document.layer.contentsScale;
        }
        filterInverted_ = inverted_;
        filterScale_ = scale;
        // Filtering the document excludes the native gutters and scrollers.
        // Match the backing display instead of flattening Retina tiles at 1x.
        if (inverted_) {
            document.wantsLayer = YES;
            document.layer.contentsScale = scale;
            // Core Image works in linear light. Encode before inversion and
            // decode afterwards so antialiased edges retain their sRGB weight.
            document.contentFilters = @[
                [CIFilter filterWithName:@"CILinearToSRGBToneCurve"],
                [CIFilter filterWithName:@"CIColorInvert"],
                [CIFilter filterWithName:@"CISRGBToneCurveToLinear"]
            ];
        } else {
            document.contentFilters = @[];
            if (wasLayerBacked_)
                document.layer.contentsScale = originalContentsScale_;
            document.wantsLayer = wasLayerBacked_;
        }
        [CATransaction commit];
    }
    NSRect pageRect(PDFPage *page) const {
        NSRect rect =
            [view_ convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                      fromPage:page];
        return [view_.documentView convertRect:rect fromView:view_];
    }
    void observe(NSString *name, id object, bool geometry) {
        id token = [[NSNotificationCenter defaultCenter]
            addObserverForName:name
                        object:object
                         queue:nil
                    usingBlock:^(NSNotification *) {
                      // A native zoom also changes the clip size as scrollers
                      // appear. Record the gesture before that later geometry
                      // update can reapply the previous fit mode.
                      if ([name isEqualToString:
                                    PDFViewScaleChangedNotification] &&
                          !applying_ && !pending_ && revision_)
                          zoom_ = {ZoomMode::Manual, view_.scaleFactor};
                      scheduleUpdate(geometry);
                    }];
        [observers_ addObject:token];
    }
    void observeClip() {
        NSClipView *clip = clipView(view_);
        if (clip == observedClip_) return;
        if (clipObserver_) {
            [[NSNotificationCenter defaultCenter] removeObserver:clipObserver_];
            [observers_ removeObject:clipObserver_];
            clipObserver_ = nil;
        }
        observedClip_ = clip;
        if (!clip) return;
        clip.postsBoundsChangedNotifications = YES;
        clipObserver_ = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSViewBoundsDidChangeNotification
                        object:clip
                         queue:nil
                    usingBlock:^(NSNotification *) { scheduleUpdate(false); }];
        [observers_ addObject:clipObserver_];
    }
    void scheduleUpdate(bool geometry) {
        if (applying_) return;
        geometryDirty_ |= geometry;
        if (scheduled_) return;
        scheduled_ = true;
        QTimer::singleShot(0, this, [this] {
            scheduled_ = false;
            if (!revision_) return;
            observeClip();
            // Scrolling must not reset appearance and rebuild the filter graph.
            if (geometryDirty_ || filteredDocument_ != view_.documentView) {
                updateChrome();
                updateDocumentFilter();
            }
            NSClipView *clip = clipView(view_);
            if (!isVisible() || !view_.window || !clip ||
                clip.bounds.size.width < 2 || clip.bounds.size.height < 2)
                return;
            const bool first = !ready_;
            ready_ = true;
            // PDFKit can resize its clip view after the outer frame callback.
            // Treat that final viewport change as geometry, not a zoom gesture.
            const NSSize viewport = clip.bounds.size;
            const bool viewportChanged = !NSEqualSizes(viewport, viewportSize_);
            viewportSize_ = viewport;
            const bool geometry =
                std::exchange(geometryDirty_, false) || viewportChanged;
            if (pending_ || geometry) {
                ViewState state = pending_.value_or(captureState());
                pending_.reset();
                apply(state);
                viewportSize_ = clip.bounds.size;
            } else if (!applying_ &&
                       std::abs(view_.scaleFactor - zoom_.factor) > 0.00001) {
                zoom_ = {ZoomMode::Manual, view_.scaleFactor};
            }
            if (first) emit readyForRestore();
            emit stateChanged();
        });
    }
    void apply(ViewState state) {
        applying_ = true;
        state.anchor.page = std::clamp(state.anchor.page, 0, pageCount() - 1);
        if (!std::isfinite(state.anchor.position.x()) ||
            !std::isfinite(state.anchor.position.y()))
            state.anchor.position = {};
        appearance_ = state.appearance;
        zoom_ = state.zoom;
        PDFPage *page = [view_.document pageAtIndex:state.anchor.page];
        [view_ goToPage:page];
        NSClipView *clip = clipView(view_);
        double factor = zoom_.factor;
        if (zoom_.mode == ZoomMode::FitWidth)
            factor = view_.scaleFactorForSizeToFit;
        if (zoom_.mode == ZoomMode::FitPage) {
            NSRect rect = pageRect(page);
            factor = view_.scaleFactor *
                     std::min(clip.bounds.size.width / rect.size.width,
                              clip.bounds.size.height / rect.size.height);
        }
        if (!std::isfinite(factor) || factor <= 0) factor = 1;
        view_.scaleFactor = std::clamp(factor, 0.1, 10.0);
        [view_ layoutDocumentView];
        // PDFKit's proposed fit factor can use the pre-resize viewport,
        // before a vertical scroller takes space. Fit the laid-out document
        // against the final clip width, including page-break margins.
        if (zoom_.mode != ZoomMode::Manual) {
            for (int attempt = 0; attempt < 3; ++attempt) {
                const double available = clip.bounds.size.width;
                const double documentWidth =
                    view_.documentView.frame.size.width;
                if (documentWidth <= available + .5) break;
                const auto margins = view_.pageBreakMargins;
                const double gutter =
                    view_.displaysPageBreaks ? margins.left + margins.right : 0;
                const double corrected = view_.scaleFactor *
                                         std::max(1.0, available - gutter - 1) /
                                         std::max(1.0, documentWidth - gutter);
                view_.scaleFactor = std::clamp(corrected, 0.1, 10.0);
                [view_ layoutDocumentView];
            }
        }
        zoom_.factor = view_.scaleFactor;
        NSRect rect = pageRect(page);
        NSView *doc = view_.documentView;
        NSPoint point = NSMakePoint(
            NSMinX(rect) + state.anchor.position.x() * rect.size.width,
            doc.isFlipped
                ? NSMinY(rect) + state.anchor.position.y() * rect.size.height
                : NSMaxY(rect) - state.anchor.position.y() * rect.size.height -
                      clip.bounds.size.height);
        [clip
            scrollToPoint:[clip
                              constrainBoundsRect:NSMakeRect(
                                                      point.x, point.y,
                                                      clip.bounds.size.width,
                                                      clip.bounds.size.height)]
                              .origin];
        [[doc enclosingScrollView] reflectScrolledClipView:clip];
        applying_ = false;
        requestedAnchor_ = state.anchor;
        appliedAnchor_ = captureState().anchor;
    }
    ReadOnlyPDFView *__strong view_;
    DocumentDelegate *__strong delegate_;
    NSMutableArray *__strong observers_;
    NSClipView *__weak observedClip_;
    NSView *__weak filteredDocument_;
    NSView *__weak chromeDocument_;
    NSSize viewportSize_ = NSZeroSize;
    id __strong clipObserver_;
    PdfRevision revision_;
    std::optional<ViewState> pending_;
    std::optional<Anchor> appliedAnchor_;
    Anchor requestedAnchor_;
    ZoomState zoom_;
    AppearanceMode appearance_ = AppearanceMode::FollowSystem;
    bool ready_ = false, scheduled_ = false, geometryDirty_ = false,
         applying_ = false;
    CGFloat filterScale_ = 0;
    CGFloat originalContentsScale_ = 1;
    bool inverted_ = false, wasLayerBacked_ = false, filterInverted_ = false,
         chromeDark_ = false;
};
} // namespace

PdfRevision preparePdfDocument(const QString &path, RevisionId revision,
                               QString &error) {
    assertGuiThread();
    auto snapshot = readFileSnapshot(path);
    error = snapshot.error;
    if (!error.isEmpty()) return {};
    return preparePdfDocumentBytes(std::move(snapshot.bytes), revision, error);
}

PdfRevision preparePdfDocumentBytes(QByteArray bytes, RevisionId revision,
                                    QString &error) {
    assertGuiThread();
    error.clear();
    DocumentDelegate *delegate = [DocumentDelegate new];
    PDFDocument *document = makeDocument(bytes, delegate);
    if (!document) {
        error = "PDFKit could not load this file as a PDF.";
        return {};
    }
    if (document.isLocked) {
        error = "Password-protected PDFs are unsupported.";
        return {};
    }
    if (!document.pageCount) {
        error = "This PDF contains no pages.";
        return {};
    }
    QVector<QString> labels;
    for (NSUInteger index = 0; index < document.pageCount; ++index)
        labels.append(
            QString::fromNSString(([document pageAtIndex:index].label
                                       ? [document pageAtIndex:index].label
                                       : @"")));
    quint64 id = 0;
    auto extract = [&](auto &&self, PDFOutline *parent,
                       int depth) -> QVector<OutlineNode> {
        QVector<OutlineNode> nodes;
        if (depth > 128) return nodes;
        for (NSUInteger i = 0; i < parent.numberOfChildren; ++i) {
            PDFOutline *child = [parent childAtIndex:i];
            PDFDestination *destination = child.destination;
            if ([child.action isKindOfClass:[PDFActionGoTo class]])
                destination = ((PDFActionGoTo *)child.action).destination;
            nodes.append(
                {++id, QString::fromNSString((child.label ? child.label : @"")),
                 convertDestination(document, destination),
                 self(self, child, depth + 1)});
        }
        return nodes;
    };
    auto outline = extract(extract, document.outlineRoot, 0);
    return std::make_shared<const PdfDocument>(
        revision, std::move(bytes), std::move(labels), std::move(outline));
}

std::unique_ptr<PdfView> createPdfView() {
    return std::make_unique<MacPdfView>();
}
