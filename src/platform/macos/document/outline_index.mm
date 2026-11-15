#include "outline_index.h"

#include <cstring>

namespace {
QByteArray destinationName(CGPDFObjectRef object) {
    const char *name = nullptr;
    if (CGPDFObjectGetValue(object, kCGPDFObjectTypeName, &name))
        return QByteArray(name);

    CGPDFStringRef string = nullptr;
    if (CGPDFObjectGetValue(object, kCGPDFObjectTypeString, &string))
        return QByteArray(
            reinterpret_cast<const char *>(CGPDFStringGetBytePtr(string)),
            CGPDFStringGetLength(string));
    return {};
}
// Search only the relevant branches of the destination name tree. Large
// manuals can have hundreds of thousands of names unrelated to the outline.
CGPDFObjectRef findName(CGPDFDictionaryRef node, const QByteArray &key,
                        int &budget, int depth = 0) {
    if (!node || depth > 128 || --budget < 0) return nullptr;

    CGPDFArrayRef limits = nullptr, names = nullptr, kids = nullptr;
    CGPDFObjectRef lower = nullptr, upper = nullptr;
    if (CGPDFDictionaryGetArray(node, "Limits", &limits) &&
        CGPDFArrayGetObject(limits, 0, &lower) &&
        CGPDFArrayGetObject(limits, 1, &upper) &&
        (key < destinationName(lower) || key > destinationName(upper)))
        return nullptr;

    if (CGPDFDictionaryGetArray(node, "Names", &names)) {
        size_t low = 0, high = CGPDFArrayGetCount(names) / 2;
        while (low < high) {
            const size_t middle = low + (high - low) / 2;
            CGPDFObjectRef candidate = nullptr;
            if (!CGPDFArrayGetObject(names, middle * 2, &candidate))
                return nullptr;

            const auto name = destinationName(candidate);
            if (name < key)
                low = middle + 1;
            else if (name > key)
                high = middle;
            else {
                CGPDFObjectRef result = nullptr;
                CGPDFArrayGetObject(names, middle * 2 + 1, &result);
                return result;
            }
        }
    }

    if (CGPDFDictionaryGetArray(node, "Kids", &kids))
        for (size_t i = 0; i < CGPDFArrayGetCount(kids); ++i) {
            CGPDFDictionaryRef child = nullptr;
            if (CGPDFArrayGetDictionary(kids, i, &child))
                if (auto result = findName(child, key, budget, depth + 1))
                    return result;
        }

    return nullptr;
}
} // namespace

OutlinePageIndex::OutlinePageIndex(CGPDFDocumentRef document) {
    CGPDFDictionaryRef catalog = CGPDFDocumentGetCatalog(document);
    CGPDFDictionaryRef pages = nullptr;
    int number = 0;
    if (!CGPDFDictionaryGetDictionary(catalog, "Pages", &pages) ||
        !readPages(pages, number) ||
        number != int(CGPDFDocumentGetNumberOfPages(document)))
        pages_.clear();

    visited_.clear();
    CGPDFDictionaryRef names = nullptr;
    if (CGPDFDictionaryGetDictionary(catalog, "Names", &names))
        CGPDFDictionaryGetDictionary(names, "Dests", &names_);
    CGPDFDictionaryGetDictionary(catalog, "Dests", &legacyNames_);
}

bool OutlinePageIndex::readPages(CGPDFDictionaryRef node, int &number,
                                 int depth) {
    if (depth > 128 || !visited_.insert(node).second) return false;

    const char *type = nullptr;
    if (!CGPDFDictionaryGetName(node, "Type", &type)) return false;
    if (std::strcmp(type, "Page") == 0) {
        pages_.insert(node, number++);
        return true;
    }

    CGPDFArrayRef kids = nullptr;
    if (std::strcmp(type, "Pages") != 0 ||
        !CGPDFDictionaryGetArray(node, "Kids", &kids))
        return false;

    for (size_t i = 0; i < CGPDFArrayGetCount(kids); ++i) {
        CGPDFDictionaryRef child = nullptr;
        if (!CGPDFArrayGetDictionary(kids, i, &child) ||
            !readPages(child, number, depth + 1))
            return false;
    }

    return true;
}

int OutlinePageIndex::page(CGPDFDictionaryRef outline) const {
    if (!outline) return -1;

    CGPDFObjectRef destination = nullptr;
    CGPDFDictionaryGetObject(outline, "Dest", &destination);
    CGPDFDictionaryRef action = nullptr;
    const char *kind = nullptr;
    if (CGPDFDictionaryGetDictionary(outline, "A", &action) &&
        CGPDFDictionaryGetName(action, "S", &kind) &&
        std::strcmp(kind, "GoTo") == 0)
        CGPDFDictionaryGetObject(action, "D", &destination);

    // Named destinations may contain a dictionary wrapping the array.
    // Bound indirection so malformed cycles use the PDFKit fallback.
    for (int depth = 0; destination && depth < 8; ++depth) {
        CGPDFArrayRef array = nullptr;
        CGPDFDictionaryRef dictionary = nullptr;
        if (CGPDFObjectGetValue(destination, kCGPDFObjectTypeArray, &array)) {
            if (CGPDFArrayGetDictionary(array, 0, &dictionary))
                return pages_.value(dictionary, -1);
            return -1;
        }

        if (CGPDFObjectGetValue(destination, kCGPDFObjectTypeDictionary,
                                &dictionary)) {
            if (!CGPDFDictionaryGetObject(dictionary, "D", &destination))
                return -1;
        } else {
            const auto type = CGPDFObjectGetType(destination);
            if (type != kCGPDFObjectTypeName && type != kCGPDFObjectTypeString)
                return -1;
            const auto name = destinationName(destination);
            int budget = 4096;
            destination = findName(names_, name, budget);
            CGPDFObjectRef legacy = nullptr;
            if (legacyNames_ && !name.contains('\0'))
                CGPDFDictionaryGetObject(legacyNames_, name.constData(),
                                         &legacy);
            // Let PDFKit choose if both naming schemes define this key.
            if (destination && legacy && destination != legacy) return -1;
            if (!destination) destination = legacy;
        }
    }

    return -1;
}
