#include "page_raster.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <utility>

#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

// PDFKit updates paper colors again when tiles/selection effects arrive.
// Keep only the paper fill in sync; raster contents already carry inversion.
@interface PagePaperAppearance : NSObject
- (instancetype)initWithLayer:(CALayer *)layer;
- (void)setInverted:(BOOL)inverted;
@end
@implementation PagePaperAppearance {
    __weak CALayer *_layer;
    NSColor *_color;
}
- (instancetype)initWithLayer:(CALayer *)layer {
    if ((self = [super init])) {
        _layer = layer;
        [layer addObserver:self
                forKeyPath:@"backgroundColor"
                   options:0
                   context:nullptr];
    }
    return self;
}
- (void)dealloc {
    [_layer removeObserver:self forKeyPath:@"backgroundColor"];
}
- (void)apply {
    CALayer *layer = _layer;
    if (_color && layer &&
        (!layer.backgroundColor ||
         !CGColorEqualToColor(layer.backgroundColor, _color.CGColor))) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.backgroundColor = _color.CGColor;
        [CATransaction commit];
    }
}
- (void)setInverted:(BOOL)inverted {
    _color = inverted ? NSColor.blackColor : NSColor.whiteColor;
    [self apply];
}
- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context {
    (void)keyPath;
    (void)object;
    (void)change;
    (void)context;
    [self apply];
}
@end

bool rasterOverBudget(double width, double height) {
    return width > rasterMaxSide || height > rasterMaxSide ||
           width * height > rasterMaxPixels - 16384;
}

std::pair<size_t, size_t> pageBitmapSize(NSSize size, double &scale) {
    const double w = size.width, h = size.height;

    if (!std::isfinite(w) || !std::isfinite(h) || w <= 0 || h <= 0 ||
        !std::isfinite(scale) || scale <= 0)
        return {};
    scale = std::min({scale, rasterMaxSide / w, rasterMaxSide / h,
                      std::sqrt((rasterMaxPixels - 16384) / (w * h))});
    // Avoid adding a pixel when multiplication only exceeds an integer by
    // floating-point roundoff (for example 600 * 2.7).
    return {static_cast<size_t>(std::ceil(w * scale - 1e-7)),
            static_cast<size_t>(std::ceil(h * scale - 1e-7))};
}

void alignPageRasterTransform(CGContextRef context) {
    const auto original = CGContextGetCTM(context);
    auto aligned = original;
    const auto scale = [](double value) {
        return std::round(value * 1e9) / 1e9;
    };

    aligned.a = scale(original.a);
    aligned.b = scale(original.b);
    aligned.c = scale(original.c);
    aligned.d = scale(original.d);
    aligned.tx = std::round(original.tx);
    aligned.ty = std::round(original.ty);

    CGContextConcatCTM(context, CGAffineTransformInvert(original));
    CGContextConcatCTM(context, aligned);
}

// PDFKit's paper and tile layers independently cover a fractional last pixel,
// leaving white paper visible beside inverted content. Clip the composed page
// to the same whole-pixel extent used by the preview, without moving its text.
void alignNativePageEdges(CALayer *root, double density, bool inverted) {
    if (!root || !std::isfinite(density) || density <= 0) return;
    if ([NSStringFromClass(root.class) isEqualToString:@"PDFPageLayer"]) {
        // PDFKit's paper fills are independent of drawPage:toContext:.
        // Tile rounding can expose a sliver of that paper, and newly created
        // tiles can leave larger patches uncovered during a handoff.
        for (CALayer *child in root.sublayers) {
            if (!child.backgroundColor ||
                std::abs(NSWidth(child.bounds) - NSWidth(root.bounds)) > .01 ||
                std::abs(NSHeight(child.bounds) - NSHeight(root.bounds)) > .01)
                continue;
            static char appearanceKey;
            PagePaperAppearance *appearance =
                objc_getAssociatedObject(child, &appearanceKey);
            if (!appearance) {
                appearance = [[PagePaperAppearance alloc] initWithLayer:child];
                objc_setAssociatedObject(child, &appearanceKey, appearance,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            [appearance setInverted:inverted];
        }
        CGRect bounds = root.bounds;
        bounds.size.width = std::round(bounds.size.width * density) / density;
        bounds.size.height = std::round(bounds.size.height * density) / density;

        CALayer *mask = root.mask ? root.mask : [CALayer layer];
        mask.frame = bounds;
        mask.backgroundColor = NSColor.blackColor.CGColor;
        root.mask = mask;
        return;
    }

    for (CALayer *child in root.sublayers)
        alignNativePageEdges(child, density, inverted);
}

void paintPageBitmap(CGContextRef context, size_t width, size_t height,
                     double scale, void (^draw)(CGContextRef)) {
    CGContextSetRGBFillColor(context, 1, 1, 1, 1);
    CGContextFillRect(context, CGRectMake(0, 0, width, height));
    CGContextScaleCTM(context, scale, scale);
    draw(context);
}

CGImageRef drawPageImage(NSSize size, double &scale, CGColorSpaceRef space,
                         void (^draw)(CGContextRef)) CF_RETURNS_RETAINED {
    const auto [width, height] = pageBitmapSize(size, scale);

    if (!width || !height) return nullptr;
    const bool fallback = !space;

    if (fallback) space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(
        nullptr, width, height, 8, width * 4, space, pageBitmapFormat);

    if (fallback) CGColorSpaceRelease(space);
    if (!context) return nullptr;
    paintPageBitmap(context, width, height, scale, draw);
    CGImageRef pixels = CGBitmapContextCreateImage(context);
    CGContextRelease(context);

    return pixels;
}

id drawScrollPageSurface(NSSize size, double &scale, NSColorSpace *space,
                         void (^draw)(CGContextRef)) {
    const auto [width, height] = pageBitmapSize(size, scale);
    NSData *profile = space.ICCProfileData;

    if (!width || !height || !profile) return nil;
    constexpr std::uint32_t bgra = 0x42475241;
    NSDictionary *properties = @{
        (__bridge NSString *)kIOSurfaceWidth : @(width),
        (__bridge NSString *)kIOSurfaceHeight : @(height),
        (__bridge NSString *)kIOSurfaceBytesPerElement : @4,
        (__bridge NSString *)kIOSurfaceBytesPerRow :
            @(IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4)),
        (__bridge NSString *)kIOSurfacePixelFormat : @(bgra)
    };
    IOSurfaceRef surface =
        IOSurfaceCreate((__bridge CFDictionaryRef)properties);

    if (!surface) return nil;
    id retained = CFBridgingRelease(surface);

    if (IOSurfaceLock(surface, 0, nullptr) != kIOReturnSuccess) return nil;
    CGContextRef context = CGBitmapContextCreate(
        IOSurfaceGetBaseAddress(surface), width, height, 8,
        IOSurfaceGetBytesPerRow(surface), space.CGColorSpace, pageBitmapFormat);

    if (context) {
        paintPageBitmap(context, width, height, scale, draw);
        CGContextRelease(context);
    }
    const auto status = IOSurfaceUnlock(surface, 0, nullptr);

    if (!context || status != kIOReturnSuccess) return nil;
    IOSurfaceSetValue(surface, CFSTR("IOSurfaceColorSpace"),
                      (__bridge CFDataRef)profile);

    return retained;
}

void invertBitmap(CGContextRef context) {
    // The bitmap is opaque. A shared surface can have padding after each row.
    // Invert the color bytes in place and keep glyph coverage and alpha.
    auto *pixels =
        static_cast<std::uint32_t *>(CGBitmapContextGetData(context));
    const auto width = CGBitmapContextGetWidth(context);
    const auto height = CGBitmapContextGetHeight(context);
    const auto stride =
        CGBitmapContextGetBytesPerRow(context) / sizeof(*pixels);

    for (size_t y = 0; y < height; ++y) {
        auto *row = pixels + y * stride;

        for (size_t x = 0; x < width; ++x)
            row[x] ^= 0x00ffffff;
    }
}
