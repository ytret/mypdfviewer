#include "page_labels.h"

#include <cstring>
#include <limits>
#include <map>

namespace {
using Ranges = std::map<int, CGPDFDictionaryRef>;

bool readRanges(CGPDFDictionaryRef node, int count, Ranges &ranges) {
    CGPDFArrayRef nums = nullptr;

    // PDFKit applies leaf Limits differently from the PDF number-tree
    // rules. Preserve its labels for nested trees through the fallback.
    CGPDFObjectRef kids = nullptr, limits = nullptr;
    if (CGPDFDictionaryGetObject(node, "Kids", &kids) ||
        CGPDFDictionaryGetObject(node, "Limits", &limits) ||
        !CGPDFDictionaryGetArray(node, "Nums", &nums))
        return false;

    const auto size = CGPDFArrayGetCount(nums);
    if (size % 2) return false;

    for (size_t i = 0; i < size; i += 2) {
        CGPDFInteger start = 0;
        CGPDFDictionaryRef range = nullptr;
        if (!CGPDFArrayGetInteger(nums, i, &start) || start < 0 ||
            start >= count ||
            (!ranges.empty() && start <= ranges.rbegin()->first) ||
            !CGPDFArrayGetDictionary(nums, i + 1, &range) ||
            !ranges.emplace(int(start), range).second)
            return false;
    }

    return true;
}

QString roman(int value) {
    QString result;
    const int values[] = {1000, 900, 500, 400, 100, 90, 50, 40, 10, 9, 5, 4, 1};
    const char *digits[] = {"M",  "CM", "D",  "CD", "C",  "XC", "L",
                            "XL", "X",  "IX", "V",  "IV", "I"};

    for (int i = 0; i < 13; ++i)
        while (value >= values[i]) {
            result += QLatin1String(digits[i]);
            value -= values[i];
        }

    return result;
}
} // namespace

std::optional<QVector<QString>> readPageLabels(CGPDFDocumentRef document) {
    if (!document) return {};

    const auto count = CGPDFDocumentGetNumberOfPages(document);
    if (count > size_t(std::numeric_limits<int>::max())) return {};

    CGPDFDictionaryRef tree = nullptr;
    CGPDFObjectRef rawTree = nullptr;
    Ranges ranges;
    if (CGPDFDictionaryGetObject(CGPDFDocumentGetCatalog(document),
                                 "PageLabels", &rawTree) &&
        !CGPDFObjectGetValue(rawTree, kCGPDFObjectTypeDictionary, &tree))
        return {};
    if (tree && (!readRanges(tree, int(count), ranges) || ranges.empty() ||
                 ranges.begin()->first != 0))
        return {};

    QVector<QString> labels;
    labels.reserve(count);
    auto next = ranges.begin();
    int start = 0;
    CGPDFInteger first = 1;
    QString prefix;
    char style = 'D';

    for (int page = 0; page < int(count); ++page) {
        if (next != ranges.end() && next->first == page) {
            start = page;
            first = 1;
            prefix.clear();
            const auto range = next++->second;
            CGPDFStringRef text = nullptr;
            if (CGPDFDictionaryGetString(range, "P", &text)) {
                CFStringRef string = CGPDFStringCopyTextString(text);
                if (!string) return {};
                prefix = QString::fromCFString(string);
                CFRelease(string);
            }

            const char *name = nullptr;
            style = 0;
            if (CGPDFDictionaryGetName(range, "S", &name)) {
                if (std::strlen(name) != 1 || !std::strchr("DRrAa", name[0]))
                    return {};
                style = name[0];
            }

            CGPDFDictionaryGetInteger(range, "St", &first);
            if (first < 1 ||
                first > std::numeric_limits<int>::max() - int(count))
                return {};
        }

        const int number = int(first) + page - start;
        QString suffix;
        switch (style) {
        case 'D':
            suffix = QString::number(number);
            break;
        case 'R':
        case 'r':
            // Bound expansion for untrusted, unusually large start values.
            if (number > 100000) return {};
            suffix = roman(number);
            if (style == 'r') suffix = suffix.toLower();
            break;
        case 'A':
        case 'a':
            if (number > 100000) return {};
            suffix =
                QString((number - 1) / 26 + 1,
                        QChar((style == 'A' ? 'A' : 'a') + (number - 1) % 26));
            break;
        }
        labels.append(prefix + suffix);
    }

    return labels;
}
