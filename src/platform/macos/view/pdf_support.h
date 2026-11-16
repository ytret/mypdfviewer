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

// Page-key virtual codes. Function/caps/numpad flags are ignored by the
// modifier mapping above. Keys outside the page whitelist stay unmapped so
// typing and editing chords are left to AppKit and PDFKit.
inline Qt::Key documentKeyForEvent(NSEvent *event) {
    switch (event.keyCode) {
    case 123:
        return Qt::Key_Left;
    case 124:
        return Qt::Key_Right;
    case 125:
        return Qt::Key_Down;
    case 126:
        return Qt::Key_Up;
    case 116:
        return Qt::Key_PageUp;
    case 121:
        return Qt::Key_PageDown;
    case 115:
        return Qt::Key_Home;
    case 119:
        return Qt::Key_End;
    case 49:
        return Qt::Key_Space;
    case 122:
        return Qt::Key_F1;
    case 120:
        return Qt::Key_F2;
    case 99:
        return Qt::Key_F3;
    case 118:
        return Qt::Key_F4;
    case 96:
        return Qt::Key_F5;
    case 97:
        return Qt::Key_F6;
    case 98:
        return Qt::Key_F7;
    case 100:
        return Qt::Key_F8;
    case 101:
        return Qt::Key_F9;
    case 109:
        return Qt::Key_F10;
    case 103:
        return Qt::Key_F11;
    case 111:
        return Qt::Key_F12;
    default:
        return Qt::Key_unknown;
    }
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
