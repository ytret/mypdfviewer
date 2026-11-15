#pragma once

#include <QByteArray>

// Rewrites PDF image objects that declare a device color space so that they
// declare the equivalent ICC-based space instead.
//
// PDFKit's tile renderer draws a device-RGB image without color matching when
// the image does not need upscaling, while every other path converts it. The
// two surfaces then show different colors for the same page content. Declaring
// the space removes the ambiguity, so both renderers convert identically. Why
// this is the only lever, and the measurements behind it, are in
// docs/architecture/macos/color-management.md.
//
// Returns the input unchanged when anything about the file is uncertain: no
// readable cross-reference chain, encryption, an unsupported filter, or no
// image that needs rewriting. Callers pass the result on to PDFKit either way.
QByteArray promoteImageColorSpaces(const QByteArray &bytes);
