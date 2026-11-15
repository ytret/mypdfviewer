#pragma once

#include <QStringList>

#import <AppKit/AppKit.h>

// The only native scroll surface. Page hits pass through while its scrollers
// remain interactive; the input router forwards wheel/key events here.
@interface ScrollDocument : NSView
@end

@interface OverlayScrollView : NSScrollView
@property(nonatomic) BOOL suppressMomentum;
@property(nonatomic, copy) void (^inputBegan)(void);
@property(nonatomic, copy) BOOL (^acceptWheel)(void);
- (void)stopMomentum;
@end

// Window container that carries the PDF pane and receives file drops for the
// Qt reader window.
@interface PdfPaneHost : NSView
@property(nonatomic, copy) void (^fileDrop)(const QStringList &paths);
@end
