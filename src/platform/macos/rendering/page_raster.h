#pragma once

#include <utility>

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurface.h>

// Bitmap layout shared by every raster the adapter creates.
static constexpr auto pageBitmapFormat =
    static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst) |
    kCGBitmapByteOrder32Little;

// A whole page cannot spend more than this on one raster. Rasters that would
// exceed it are rendered as a crop of the reading area instead, so text stays
// at device resolution however far the reader zooms in.
static constexpr double rasterMaxSide = 4094.0;
static constexpr double rasterMaxPixels = 8 * 1024 * 1024;
// Sharp crops are tiles, so scrolling renders only the newly exposed strips
// and a late tile repairs a small patch instead of the whole viewport.
static constexpr double tilePixels = 1024;
// Bounds the memory one page can claim while the viewport is very large.
static constexpr int tileBudgetPerPage = 24;

bool rasterOverBudget(double width, double height);

// Fits `size` at `scale` into the raster budget. `scale` is lowered when the
// bitmap would exceed it, so callers learn the density they actually got.
std::pair<size_t, size_t> pageBitmapSize(NSSize size, double &scale);

// PDFKit's tile transforms can differ from the requested scale by a few
// floating-point units. Glyphs on pixel boundaries then snap differently from
// the worker's tiles. Use the same device grid for both drawing paths.
void alignPageRasterTransform(CGContextRef context);

// PDFKit's paper and tile layers independently cover a fractional last pixel,
// leaving white paper visible beside inverted content. Clip the composed page
// to the same whole-pixel extent used by the preview, without moving its text.
// Match native paper fills to the raster appearance as well.
void alignNativePageEdges(CALayer *root, double density, bool inverted);

void paintPageBitmap(CGContextRef context, size_t width, size_t height,
                     double scale, void (^draw)(CGContextRef));

// Draws into a newly allocated bitmap that fits the raster budget. Retained.
CGImageRef drawPageImage(NSSize size, double &scale, CGColorSpaceRef space,
                         void (^draw)(CGContextRef)) CF_RETURNS_RETAINED;

// Draws into a shared IOSurface so the compositor can reuse the pixels. Styles
// the surface with the destination color profile. Falls back to nil.
id drawScrollPageSurface(NSSize size, double &scale, NSColorSpace *space,
                         void (^draw)(CGContextRef));

void invertBitmap(CGContextRef context);
