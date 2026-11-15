#pragma once

#include <QApplication>
#include <QThread>

#import <AppKit/AppKit.h>
#import <PDFKit/PDFKit.h>

#include <algorithm>
#include <cmath>
#include <optional>

inline void assertGuiThread() {
    Q_ASSERT(QThread::currentThread() == qApp->thread());
}

// PDFKit's huge continuous document coordinates lose a few fractional bits as
// the clip origin moves. That is not a viewport resize.
inline bool sameViewport(NSSize a, NSSize b) {
    return std::abs(a.width - b.width) < .001 &&
           std::abs(a.height - b.height) < .001;
}

inline NSClipView *clipView(PDFView *view) {
    return view.documentView.enclosingScrollView.contentView;
}

inline NSRect pageRect(PDFView *view, PDFPage *page) {
    if (!page) return NSZeroRect;
    const NSRect rect =
        [view convertRect:[page boundsForBox:kPDFDisplayBoxCropBox]
                 fromPage:page];

    return [view.documentView convertRect:rect fromView:view];
}

inline std::optional<NSUInteger> firstPageAtTop(PDFView *view, double top) {
    PDFDocument *document = view.document;
    const bool flipped = view.documentView.isFlipped;
    NSUInteger lower = 0;
    NSUInteger upper = document.pageCount;

    while (lower < upper) {
        const auto middle = lower + (upper - lower) / 2;
        const NSRect rect = pageRect(view, [document pageAtIndex:middle]);

        if (NSIsEmptyRect(rect)) return std::nullopt;
        const bool before = flipped ? NSMaxY(rect) <= top : NSMinY(rect) >= top;

        if (before)
            lower = middle + 1;
        else
            upper = middle;
    }

    return lower;
}

inline Qt::KeyboardModifiers modifiers(NSEventModifierFlags flags) {
    Qt::KeyboardModifiers result;

    // Qt maps macOS Command to ControlModifier, Control to MetaModifier.
    if (flags & NSEventModifierFlagCommand) result |= Qt::ControlModifier;
    if (flags & NSEventModifierFlagControl) result |= Qt::MetaModifier;
    if (flags & NSEventModifierFlagShift) result |= Qt::ShiftModifier;
    if (flags & NSEventModifierFlagOption) result |= Qt::AltModifier;

    return result;
}
