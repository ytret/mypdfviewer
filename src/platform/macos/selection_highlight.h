#pragma once

#import <AppKit/AppKit.h>
#import <PDFKit/PDFKit.h>

// PDFKit paints a selection highlight with a multiply blend: the paper takes
// the selection color and the glyphs stay dark. Normal paper keeps the light
// selection color even in a dark window; inverted paper is black with light
// glyphs, where multiply paints nothing at all. Screening the dark-surface
// color there keeps the highlight visible and the glyphs light. Both surfaces
// resolve the highlight here so previews and native pages cannot drift apart.
NSColor *selectionHighlightColor(NSAppearance *appearance, BOOL inverted);
NSString *selectionHighlightBlend(BOOL inverted);
// A translucent fill that keeps page text readable on normal and inverted
// paper. The current match is stronger than the other results.
NSColor *searchHighlightColor(BOOL current, NSAppearance *appearance);

// Line rectangles of the view's current selection in view coordinates, grouped
// by page index. PDFView resolves crop boxes and page rotation.
NSDictionary<NSNumber *, NSMutableArray<NSValue *> *> *
selectionHighlightRects(PDFView *view);

// Paints the view's selection over pages that are drawn inverted. PDFKit's own
// highlight is held blend-neutral in that mode, so these layers are the only
// highlight on screen. Rectangles sit beside PDFKit's page layers, which keeps
// them with the page as the view scrolls and zooms.
@interface SelectionHighlightOverlay : NSObject
- (void)updateInView:(PDFView *)view
            inverted:(BOOL)inverted
          appearance:(NSAppearance *)appearance;
- (void)removeAll;
@end

// Paints every full-text search match above PDFKit's page layers. PDFKit's
// highlightedSelections would not cover inverted paper consistently and would
// disappear under the preview surface, so the adapter owns these rectangles.
@interface SearchHighlightOverlay : NSObject
- (void)updateInView:(PDFView *)view
          selections:(NSArray<PDFSelection *> *)selections
             current:(PDFSelection *)current
            inverted:(BOOL)inverted
          appearance:(NSAppearance *)appearance;
// Recolor the existing rectangles without resolving them again. Find Next
// changes only which match is current.
- (void)setCurrent:(PDFSelection *)current
        appearance:(NSAppearance *)appearance;
@end
