#include "selection_highlight.h"

#import <QuartzCore/QuartzCore.h>

namespace {
NSString *const multiplyBlend = @"multiplyBlendMode";
NSString *const screenBlend = @"screenBlendMode";
} // namespace

NSColor *selectionHighlightColor(NSAppearance *appearance, BOOL inverted) {
    // Match the paper, not the window chrome. PDFKit paints its default
    // selection with the light selection color on normal paper even in a dark
    // window; inverted paper is dark whatever the UI scheme is. The preview
    // surface must resolve the same color as the native view.
    NSAppearance *surface =
        [NSAppearance appearanceNamed:inverted ? NSAppearanceNameDarkAqua
                                               : NSAppearanceNameAqua];
    if (!surface)
        surface =
            appearance ? appearance : NSAppearance.currentDrawingAppearance;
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

NSColor *searchHighlightColor(BOOL current, NSAppearance *appearance) {
    // A search highlight is an ordinary translucent fill, not the selection's
    // blend-neutral color. It must read on white paper and on inverted paper.
    if (!appearance) appearance = NSAppearance.currentDrawingAppearance;
    __block NSColor *resolved = nil;

    [appearance performAsCurrentDrawingAppearance:^{
      NSColor *color =
          current ? NSColor.systemOrangeColor : NSColor.findHighlightColor;
      NSColor *rgb = [color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];

      resolved =
          [(rgb ? rgb : color) colorWithAlphaComponent:current ? .60 : .36];
    }];

    return resolved;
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

@implementation SearchHighlightOverlay {
    NSMutableArray<CALayer *> *_layers;
    // Parallel to _layers; the index of the selection each rectangle came
    // from, so a current-match change can recolor without re-resolving it.
    NSMutableArray<NSNumber *> *_owners;
    NSArray<PDFSelection *> *_selections;
}
- (instancetype)init {
    if ((self = [super init])) {
        _layers = [NSMutableArray new];
        _owners = [NSMutableArray new];
    }

    return self;
}
- (void)updateInView:(PDFView *)view
          selections:(NSArray<PDFSelection *> *)selections
             current:(PDFSelection *)current
            inverted:(BOOL)inverted
          appearance:(NSAppearance *)appearance {
    (void)inverted;
    NSAssert(NSThread.isMainThread, @"Main thread required");

    NSMutableArray<NSValue *> *frames = [NSMutableArray new];
    NSMutableArray<NSNumber *> *owners = [NSMutableArray new];
    NSMutableArray<NSColor *> *colors = [NSMutableArray new];
    NSView *documentView = view.documentView;

    if (documentView) {
        NSColor *normalColor = searchHighlightColor(NO, appearance);
        NSColor *currentColor = searchHighlightColor(YES, appearance);

        for (NSUInteger owner = 0; owner < selections.count; ++owner) {
            PDFSelection *highlight = selections[owner];
            NSColor *color = highlight == current ? currentColor : normalColor;

            for (PDFSelection *line in highlight.selectionsByLine) {
                for (PDFPage *page in line.pages) {
                    const NSRect paper =
                        [view convertRect:[page boundsForBox:view.displayBox]
                                 fromPage:page];

                    if (NSIsEmptyRect(paper)) continue;
                    const NSRect selected = NSIntersectionRect(
                        paper, [view convertRect:[line boundsForPage:page]
                                        fromPage:page]);

                    if (NSIsEmptyRect(selected)) continue;
                    [frames addObject:[NSValue
                                          valueWithRect:[documentView
                                                            convertRect:selected
                                                               fromView:view]]];
                    [owners addObject:@(owner)];
                    [colors addObject:color];
                }
            }
        }
    }
    _selections = [selections copy];
    [_owners setArray:owners];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    while (_layers.count > frames.count) {
        [_layers.lastObject removeFromSuperlayer];
        [_layers removeLastObject];
    }

    while (_layers.count < frames.count) {
        CALayer *layer = [CALayer layer];
        // Above PDFKit's page layers and the inverted-selection overlay.
        layer.name = @"SearchHighlight";
        layer.zPosition = 3;
        [documentView.layer addSublayer:layer];
        [_layers addObject:layer];
    }

    for (NSUInteger i = 0; i < frames.count; ++i) {
        CALayer *layer = _layers[i];

        if (layer.superlayer != documentView.layer)
            [documentView.layer addSublayer:layer];
        layer.frame = frames[i].rectValue;
        layer.backgroundColor = colors[i].CGColor;
    }
    [CATransaction commit];
}
- (void)setCurrent:(PDFSelection *)current
        appearance:(NSAppearance *)appearance {
    NSAssert(NSThread.isMainThread, @"Main thread required");
    if (_layers.count != _owners.count || _owners.count > _selections.count)
        return;

    NSColor *normalColor = searchHighlightColor(NO, appearance);
    NSColor *currentColor = searchHighlightColor(YES, appearance);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (NSUInteger i = 0; i < _layers.count; ++i) {
        PDFSelection *owner = _selections[_owners[i].unsignedIntegerValue];
        _layers[i].backgroundColor =
            (owner == current ? currentColor : normalColor).CGColor;
    }
    [CATransaction commit];
}
@end
