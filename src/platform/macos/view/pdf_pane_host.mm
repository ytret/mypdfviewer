#include "pdf_pane_host.h"

#include <QFileInfo>
#include <QStringList>

#include <algorithm>

// The only native scroll surface. Page hits pass through while its scrollers
// remain interactive; the input router forwards wheel/key events here.
@implementation ScrollDocument
- (BOOL)isFlipped {
    return YES;
}
@end
@implementation OverlayScrollView
- (void)setScrollerStyle:(NSScrollerStyle)style {
    (void)style;
    // AppKit reapplies the user's preferred (possibly legacy) style on attach.
    // Keep the overlay geometry identical to the frozen native viewport.
    [super setScrollerStyle:NSScrollerStyleOverlay];
}
- (NSView *)hitTest:(NSPoint)point {
    NSView *hit = [super hitTest:point];

    if ([hit isKindOfClass:NSScroller.class] ||
        [hit isDescendantOf:self.verticalScroller] ||
        [hit isDescendantOf:self.horizontalScroller])
        return hit;

    return nil;
}
- (void)scrollWheel:(NSEvent *)event {
    if (event.momentumPhase != NSEventPhaseNone && self.suppressMomentum)
        return;

    if (self.acceptWheel && !self.acceptWheel()) return;
    if (event.momentumPhase == NSEventPhaseNone) self.suppressMomentum = NO;
    if (self.inputBegan) self.inputBegan();
    [super scrollWheel:event];
}
- (void)stopMomentum {
    self.suppressMomentum = YES;
    [self.contentView.layer removeAllAnimations];
}
@end

namespace {
QStringList droppedFilePaths(id<NSDraggingInfo> sender) {
    QStringList paths;

    if (!(sender.draggingSourceOperationMask & NSDragOperationCopy))
        return paths;

    auto *pasteboard = sender.draggingPasteboard;
    NSArray<NSURL *> *urls = [pasteboard
        readObjectsForClasses:@[ [NSURL class] ]
                      options:@{
                          NSPasteboardURLReadingFileURLsOnlyKey : @YES
                      }];

    for (NSURL *url in urls) {
        const auto path = QString::fromNSString(url.path);

        if (QFileInfo(path).isFile()) paths.append(path);
    }

    return paths;
}
} // namespace

@implementation PdfPaneHost
- (BOOL)isFlipped {
    // The frozen PDFView must stay attached to the top of the pane. In
    // bottom-origin coordinates a shorter pane pushes its upper edge toward
    // the window chrome before AppKit presents the resized preview.
    return YES;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    return self.fileDrop && !droppedFilePaths(sender).isEmpty()
               ? NSDragOperationCopy
               : NSDragOperationNone;
}
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    return [self draggingEntered:sender];
}
- (BOOL)wantsPeriodicDraggingUpdates {
    return NO;
}
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender {
    return [self draggingEntered:sender] == NSDragOperationCopy;
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    const auto paths = droppedFilePaths(sender);

    if (!self.fileDrop || paths.isEmpty()) return NO;
    self.fileDrop(paths);

    return YES;
}
@end
