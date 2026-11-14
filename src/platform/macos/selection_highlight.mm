#include "selection_highlight.h"

#import <QuartzCore/QuartzCore.h>

namespace {
NSString *const multiplyBlend = @"multiplyBlendMode";
NSString *const screenBlend = @"screenBlendMode";
} // namespace

NSColor *selectionHighlightColor(NSAppearance *appearance, BOOL inverted) {
    // The semantic color is dynamic. Resolve it in the appearance of the
    // surface the highlight lands on, not in the window's: inverted pages are
    // dark whatever the UI scheme is.
    NSAppearance *surface =
        inverted ? [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua]
                 : appearance;
    if (!surface) surface = NSAppearance.currentDrawingAppearance;
    __block NSColor *resolved = nil;

    [surface performAsCurrentDrawingAppearance:^{
      NSColor *color = NSColor.selectedTextBackgroundColor;
      // A plain RGB color composites predictably; a catalog color would resolve
      // again inside every layer transaction.
      NSColor *rgb = [color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];

      resolved = rgb ? rgb : color;
    }];

    return resolved;
}

NSString *selectionHighlightBlend(BOOL inverted) {
    return inverted ? screenBlend : multiplyBlend;
}

NSDictionary<NSNumber *, NSMutableArray<NSValue *> *> *
selectionHighlightRects(PDFView *view) {
    NSMutableDictionary<NSNumber *, NSMutableArray<NSValue *> *> *rects =
        [NSMutableDictionary new];
    PDFDocument *document = view.document;
    PDFSelection *selection = view.currentSelection;

    if (!document || !selection) return rects;

    for (PDFSelection *line in selection.selectionsByLine) {
        for (PDFPage *page in line.pages) {
            const NSUInteger index = [document indexForPage:page];
            const NSRect paper =
                [view convertRect:[page boundsForBox:view.displayBox]
                         fromPage:page];

            if (index == NSNotFound || NSIsEmptyRect(paper)) continue;
            const NSRect selected = NSIntersectionRect(
                paper, [view convertRect:[line boundsForPage:page]
                                fromPage:page]);

            if (NSIsEmptyRect(selected)) continue;
            NSMutableArray<NSValue *> *lines = rects[@(index)];

            if (!lines) rects[@(index)] = lines = [NSMutableArray new];
            [lines addObject:[NSValue valueWithRect:selected]];
        }
    }

    return rects;
}

@implementation SelectionHighlightOverlay {
    NSMutableArray<CALayer *> *_layers;
}
- (instancetype)init {
    if ((self = [super init])) _layers = [NSMutableArray new];

    return self;
}
- (void)removeAll {
    for (CALayer *layer in _layers)
        [layer removeFromSuperlayer];
    [_layers removeAllObjects];
}
// Highlights are rebuilt from the selection on every change instead of being
// tracked: PDFKit hands out new selection objects while the reader drags.
- (void)updateInView:(PDFView *)view
            inverted:(BOOL)inverted
          appearance:(NSAppearance *)appearance {
    NSAssert(NSThread.isMainThread, @"Main thread required");

    NSView *documentView = view.documentView;
    NSDictionary<NSNumber *, NSMutableArray<NSValue *> *> *rects =
        inverted && documentView ? selectionHighlightRects(view) : nil;
    NSColor *color =
        rects.count ? selectionHighlightColor(appearance, inverted) : nil;
    NSMutableArray<NSValue *> *frames = [NSMutableArray new];

    for (NSNumber *index in rects) {
        for (NSValue *rect in rects[index]) {
            // PDFKit keeps its page layers in document view space. Placing the
            // highlight there makes it follow the page through scrolling,
            // zooming and handoffs without any tracking of its own.
            [frames
                addObject:[NSValue valueWithRect:[documentView
                                                     convertRect:rect.rectValue
                                                        fromView:view]]];
        }
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    while (_layers.count > frames.count) {
        [_layers.lastObject removeFromSuperlayer];
        [_layers removeLastObject];
    }

    while (_layers.count < frames.count) {
        CALayer *layer = [CALayer layer];
        // PDFKit's page layers sit below zero, so any positive value stays on
        // top of the page, including its own (blend-neutral) selection layers.
        layer.zPosition = 1;
        [documentView.layer addSublayer:layer];
        [_layers addObject:layer];
    }

    for (NSUInteger i = 0; i < frames.count; ++i) {
        CALayer *layer = _layers[i];

        // An appearance switch replaces the view holding the page layers.
        if (layer.superlayer != documentView.layer)
            [documentView.layer addSublayer:layer];
        layer.frame = frames[i].rectValue;
        layer.backgroundColor = color.CGColor;
        layer.compositingFilter = selectionHighlightBlend(inverted);
    }
    [CATransaction commit];
}
@end
