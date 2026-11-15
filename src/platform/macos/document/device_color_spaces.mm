#include "device_color_spaces.h"

#include <QMap>
#include <QSet>
#include <QVector>

#include <CoreGraphics/CoreGraphics.h>
#include <zlib.h>

#include <algorithm>
#include <cstring>
#include <optional>

namespace {

constexpr int kMaxNesting = 24;
// Appending a rewritten object duplicates its stream. A document full of large
// device-RGB images would otherwise double in memory, and leaving it alone only
// preserves today's cosmetic difference.
constexpr qint64 kMaxAppendedBytes = 128LL * 1024 * 1024;

bool isWhitespace(char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' ||
           c == '\0';
}

bool isNumberToken(const QByteArray &token) {
    if (token.isEmpty()) return false;
    int index = 0;
    if (token.at(0) == '+' || token.at(0) == '-') index = 1;
    bool digit = false;
    bool point = false;
    for (; index < token.size(); ++index) {
        const char c = token.at(index);
        if (c >= '0' && c <= '9') {
            digit = true;
        } else if (c == '.' && !point) {
            point = true;
        } else {
            return false;
        }
    }
    return digit;
}

bool isDelimiter(char c) {
    return isWhitespace(c) || c == '(' || c == ')' || c == '<' || c == '>' ||
           c == '[' || c == ']' || c == '{' || c == '}' || c == '/' || c == '%';
}

struct Span {
    int start = -1;
    int end = -1;

    bool isValid() const { return start >= 0 && end >= start; }
};

class Scanner {
  public:
    explicit Scanner(const QByteArray &data, int position = 0)
        : data_(data), position_(position) {}

    int position() const { return position_; }
    void setPosition(int position) { position_ = position; }
    bool atEnd() const { return position_ >= data_.size(); }
    char peek() const { return atEnd() ? '\0' : data_.at(position_); }

    void skipSpace() {
        while (!atEnd()) {
            const char c = data_.at(position_);
            if (isWhitespace(c)) {
                ++position_;
            } else if (c == '%') {
                while (!atEnd() && data_.at(position_) != '\n' &&
                       data_.at(position_) != '\r')
                    ++position_;
            } else {
                break;
            }
        }
    }

    bool startsWith(const char *literal) const {
        const int length = int(std::strlen(literal));
        return position_ + length <= data_.size() &&
               std::memcmp(data_.constData() + position_, literal, length) == 0;
    }

    bool consume(const char *literal) {
        skipSpace();
        if (!startsWith(literal)) return false;
        position_ += int(std::strlen(literal));
        return true;
    }

    // A name without its leading slash. Reads nothing when the current
    // position is not a name, so callers must check.
    QByteArray name() {
        skipSpace();
        if (atEnd() || data_.at(position_) != '/') return {};
        ++position_;
        const int start = position_;
        while (!atEnd() && !isDelimiter(data_.at(position_)))
            ++position_;
        return data_.mid(start, position_ - start);
    }

    // A name, number, reference component, or keyword. Strings, arrays and
    // dictionaries are not tokens.
    QByteArray token() {
        skipSpace();
        const int start = position_;
        while (!atEnd() && !isDelimiter(data_.at(position_)))
            ++position_;
        return data_.mid(start, position_ - start);
    }

    bool skipValue(int depth) {
        if (depth > kMaxNesting) return false;
        skipSpace();
        if (atEnd()) return false;
        const char c = data_.at(position_);
        if (c == '/') {
            name();
            return true;
        }
        if (c == '(') {
            ++position_;
            int level = 1;
            while (!atEnd() && level > 0) {
                const char inner = data_.at(position_++);
                if (inner == '\\') {
                    if (!atEnd()) ++position_;
                } else if (inner == '(') {
                    ++level;
                } else if (inner == ')') {
                    --level;
                }
            }
            return level == 0;
        }
        if (c == '<') {
            if (position_ + 1 < data_.size() &&
                data_.at(position_ + 1) == '<') {
                position_ += 2;
                while (true) {
                    skipSpace();
                    if (atEnd()) return false;
                    if (startsWith(">>")) {
                        position_ += 2;
                        return true;
                    }
                    if (name().isNull()) return false;
                    if (!skipValue(depth + 1)) return false;
                }
            }
            const int close = data_.indexOf('>', position_);
            if (close < 0) return false;
            position_ = close + 1;
            return true;
        }
        if (isNumberToken(QByteArray(1, c)) || c == '+' || c == '-' ||
            c == '.') {
            // An indirect reference is three tokens, "n g R", not one.
            const int afterFirst = position_ + 0;
            const QByteArray first = token();
            if (!isNumberToken(first)) return true;
            const int save = position_;
            skipSpace();
            const QByteArray second = token();
            if (isNumberToken(second)) {
                skipSpace();
                const int beforeR = position_;
                if (token() == "R") return true;
                position_ = beforeR;
            }
            position_ = save;
            if (position_ == afterFirst) return false;
            return true;
        }
        if (c == '[') {
            ++position_;
            while (true) {
                skipSpace();
                if (atEnd()) return false;
                if (data_.at(position_) == ']') {
                    ++position_;
                    return true;
                }
                const int before = position_;
                if (!skipValue(depth + 1)) return false;
                if (position_ == before) return false; // would not terminate
            }
        }
        token();
        return true;
    }

    // Parses a dictionary and records the span of every value it holds.
    bool parseDict(QMap<QByteArray, Span> *entries) {
        skipSpace();
        if (!startsWith("<<")) return false;
        position_ += 2;
        while (true) {
            skipSpace();
            if (atEnd()) return false;
            if (startsWith(">>")) {
                position_ += 2;
                return true;
            }
            const QByteArray key = name();
            if (key.isEmpty()) return false;
            skipSpace();
            const int valueStart = position_;
            if (!skipValue(1)) return false;
            if (position_ == valueStart) return false; // would not terminate
            entries->insert(key, Span{valueStart, position_});
        }
    }

  private:
    const QByteArray &data_;
    int position_;
};

std::optional<QByteArray> inflateData(const QByteArray &input) {
    if (input.isEmpty()) return std::nullopt;
    z_stream stream = {};
    if (inflateInit(&stream) != Z_OK) return std::nullopt;
    QByteArray output(256 * 1024, '\0');
    stream.next_in =
        reinterpret_cast<Bytef *>(const_cast<char *>(input.constData()));
    stream.avail_in = uInt(input.size());
    int status = Z_OK;
    qint64 used = 0;
    while (status == Z_OK) {
        if (used == output.size()) {
            if (output.size() >= 256 * 1024 * 1024) {
                inflateEnd(&stream);
                return std::nullopt;
            }
            output.resize(output.size() * 2);
        }
        stream.next_out = reinterpret_cast<Bytef *>(output.data() + used);
        stream.avail_out = uInt(output.size() - used);
        status = inflate(&stream, Z_SYNC_FLUSH);
        used = qint64(output.size()) - qint64(stream.avail_out);
    }
    inflateEnd(&stream);
    if (status != Z_STREAM_END) return std::nullopt;
    output.truncate(int(used));
    return output;
}

// PNG predictors, the only ones cross-reference streams use in practice.
std::optional<QByteArray> applyPredictor(const QByteArray &input, int predictor,
                                         int colors, int bitsPerComponent,
                                         int columns) {
    if (predictor < 10) return input; // TIFF predictor: unused for xref data.
    if (predictor > 15 || bitsPerComponent != 8 || colors < 1 || colors > 4 ||
        columns < 1)
        return std::nullopt;
    const int rowLength = colors * columns;
    const qint64 rowCount = input.size() / (rowLength + 1);
    if (rowCount <= 0) return std::nullopt;
    QByteArray output(int(rowCount * rowLength), '\0');
    QByteArray previous(rowLength, '\0');
    for (qint64 row = 0; row < rowCount; ++row) {
        const int base = int(row * (rowLength + 1));
        const int filter = quint8(input.at(base));
        QByteArray current = input.mid(base + 1, rowLength);
        if (current.size() != rowLength) return std::nullopt;
        for (int i = 0; i < rowLength; ++i) {
            const int left = i >= colors ? quint8(current.at(i - colors)) : 0;
            const int up = quint8(previous.at(i));
            const int upperLeft =
                i >= colors ? quint8(previous.at(i - colors)) : 0;
            int value = quint8(current.at(i));
            switch (filter) {
            case 0:
                break;
            case 1:
                value += left;
                break;
            case 2:
                value += up;
                break;
            case 3:
                value += (up + left) / 2;
                break;
            case 4: {
                const int estimate = left + up - upperLeft;
                const int toLeft = std::abs(estimate - left);
                const int toUp = std::abs(estimate - up);
                const int toUpperLeft = std::abs(estimate - upperLeft);
                value += toLeft <= toUp && toLeft <= toUpperLeft
                             ? left
                             : (toUp <= toUpperLeft ? up : upperLeft);
                break;
            }
            default:
                return std::nullopt;
            }
            current[i] = char(quint8(value));
        }
        output.replace(int(row * rowLength), rowLength, current);
        previous = current;
    }
    return output;
}

struct XrefEntry {
    int offset = 0;
    int generation = 0;
};

struct Trailer {
    QByteArray root;
    QByteArray info;
    QByteArray id;
    int size = 0;
    int startxref = 0;
    bool tableSection = false;
    bool encrypted = false;
};

QByteArray spanText(const QByteArray &data, const Span &span) {
    return span.isValid() ? data.mid(span.start, span.end - span.start)
                          : QByteArray();
}

QByteArray profileData() {
    static const QByteArray data = [] {
        QByteArray result;
        // Device spaces have no profile of their own: CGColorSpaceCopyICCData
        // returns null for them. Measured on the reference display, converting
        // through kCGColorSpaceSRGB gives exactly the same result as letting
        // Core Graphics resolve DeviceRGB, so that is the profile to declare.
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!space) return result;
        if (CFDataRef profile = CGColorSpaceCopyICCData(space)) {
            result = QByteArray(
                reinterpret_cast<const char *>(CFDataGetBytePtr(profile)),
                int(CFDataGetLength(profile)));
            CFRelease(profile);
        }
        CGColorSpaceRelease(space);
        return result;
    }();
    return data;
}

// Reads one cross-reference section, table or stream. Entries already known
// from a newer section win.
bool readXrefSection(const QByteArray &bytes, int offset,
                     QMap<int, XrefEntry> *entries,
                     QMap<QByteArray, Span> *dict, int *previous, int *hybrid,
                     bool *isTable) {
    *previous = 0;
    *hybrid = 0;
    Scanner scanner(bytes, offset);
    scanner.skipSpace();
    if (scanner.startsWith("xref")) {
        *isTable = true;
        scanner.setPosition(scanner.position() + 4);
        while (true) {
            scanner.skipSpace();
            const QByteArray first = scanner.token();
            if (first == "trailer") break;
            const QByteArray countText = scanner.token();
            bool okFirst = false;
            bool okCount = false;
            const int base = first.toInt(&okFirst);
            const int count = countText.toInt(&okCount);
            if (!okFirst || !okCount || count < 0 || count > 10000000)
                return false;
            for (int i = 0; i < count; ++i) {
                scanner.skipSpace();
                if (scanner.position() + 20 > bytes.size()) return false;
                const QByteArray field = bytes.mid(scanner.position(), 20);
                scanner.setPosition(scanner.position() + 20);
                const char type = field.at(17);
                if (type == 'f') continue;
                if (type != 'n') return false;
                bool okOffset = false;
                bool okGeneration = false;
                const int entryOffset = field.left(10).toInt(&okOffset);
                const int generation = field.mid(11, 5).toInt(&okGeneration);
                if (!okOffset || !okGeneration) return false;
                if (!entries->contains(base + i))
                    entries->insert(base + i,
                                    XrefEntry{entryOffset, generation});
            }
        }
        if (!scanner.parseDict(dict)) return false;
        *previous = spanText(bytes, dict->value("Prev")).trimmed().toInt();
        *hybrid = spanText(bytes, dict->value("XRefStm")).trimmed().toInt();
        return true;
    }

    if (scanner.token().toInt() < 0) return false;
    scanner.token(); // generation
    if (scanner.token() != "obj") return false;
    if (!scanner.parseDict(dict)) return false;
    if (!dict->contains("W")) return false;

    QVector<int> widths;
    {
        Scanner widthsScanner(bytes, dict->value("W").start);
        if (!widthsScanner.consume("[")) return false;
        while (true) {
            widthsScanner.skipSpace();
            if (widthsScanner.peek() == ']') break;
            widths.append(widthsScanner.token().toInt());
        }
    }
    if (widths.size() != 3) return false;
    if (widths.at(0) < 0 || widths.at(1) < 0 || widths.at(2) < 0) return false;
    const int recordLength = widths.at(0) + widths.at(1) + widths.at(2);
    if (recordLength <= 0 || recordLength > 32) return false;

    QVector<int> indexes;
    if (dict->contains("Index")) {
        Scanner indexScanner(bytes, dict->value("Index").start);
        if (!indexScanner.consume("[")) return false;
        while (true) {
            indexScanner.skipSpace();
            if (indexScanner.peek() == ']') break;
            indexes.append(indexScanner.token().toInt());
        }
    } else {
        indexes << 0 << spanText(bytes, dict->value("Size")).toInt();
    }
    if (indexes.size() < 2 || indexes.size() % 2 != 0) return false;

    const QByteArray lengthText =
        spanText(bytes, dict->value("Length")).trimmed();
    bool okLength = false;
    const int length = lengthText.toInt(&okLength);
    if (!okLength || length <= 0) return false;
    bool compressed = false;
    if (dict->contains("Filter")) {
        const QByteArray filter =
            spanText(bytes, dict->value("Filter")).trimmed();
        if (filter != "/FlateDecode" && filter != "[/FlateDecode]")
            return false;
        compressed = true;
    }
    if (!scanner.consume("stream")) return false;
    int dataStart = scanner.position();
    if (bytes.mid(dataStart, 2) == "\r\n") {
        dataStart += 2;
    } else if (dataStart < bytes.size() &&
               (bytes.at(dataStart) == '\n' || bytes.at(dataStart) == '\r')) {
        dataStart += 1;
    }
    if (dataStart + length > bytes.size()) return false;

    std::optional<QByteArray> table;
    if (compressed)
        table = inflateData(bytes.mid(dataStart, length));
    else
        table = bytes.mid(dataStart, length);
    if (!table) return false;
    if (dict->contains("DecodeParms")) {
        QMap<QByteArray, Span> parms;
        Scanner parmsScanner(bytes, dict->value("DecodeParms").start);
        if (!parmsScanner.parseDict(&parms)) return false;
        const int predictor = spanText(bytes, parms.value("Predictor")).toInt();
        if (predictor >= 10) {
            const int colors = spanText(bytes, parms.value("Colors")).toInt();
            const int bits =
                spanText(bytes, parms.value("BitsPerComponent")).toInt();
            const int columns = spanText(bytes, parms.value("Columns")).toInt();
            auto filtered =
                applyPredictor(*table, predictor, colors > 0 ? colors : 1,
                               bits > 0 ? bits : 8, columns);
            if (!filtered) return false;
            table = filtered;
        }
    }
    if (table->size() % recordLength != 0) return false;

    auto field = [&](int record, int index) -> qint64 {
        const char *start = table->constData() + qint64(record) * recordLength;
        for (int k = 0; k < index; ++k)
            start += widths.at(k);
        qint64 value = 0;
        for (int b = 0; b < widths.at(index); ++b)
            value = (value << 8) | quint8(start[b]);
        return value;
    };

    int record = 0;
    const int recordCount = table->size() / recordLength;
    for (int i = 0; i < indexes.size(); i += 2) {
        const int base = indexes.at(i);
        const int count = indexes.at(i + 1);
        if (base < 0 || count < 0) return false;
        for (int j = 0; j < count; ++j, ++record) {
            if (record >= recordCount) return false;
            const int type = widths.at(0) == 0 ? 1 : int(field(record, 0));
            if (type != 1) continue;
            const int entryOffset = int(field(record, 1));
            const int generation = int(field(record, 2));
            if (entryOffset <= 0 || entryOffset >= bytes.size()) continue;
            if (!entries->contains(base + j))
                entries->insert(base + j, XrefEntry{entryOffset, generation});
        }
    }
    *previous = spanText(bytes, dict->value("Prev")).trimmed().toInt();
    *hybrid = 0;
    return true;
}

bool readXrefChain(const QByteArray &bytes, QMap<int, XrefEntry> *entries,
                   Trailer *trailer) {
    const int startxrefAt = bytes.lastIndexOf("startxref");
    if (startxrefAt < 0) return false;
    Scanner header(bytes, startxrefAt + 9);
    const int startxref = header.token().toInt();
    if (startxref <= 0 || startxref >= bytes.size()) return false;
    trailer->startxref = startxref;

    QSet<int> visited;
    int offset = startxref;
    bool newest = true;
    while (offset > 0 && offset < bytes.size() && !visited.contains(offset)) {
        visited.insert(offset);
        QMap<QByteArray, Span> dict;
        int previous = 0;
        int hybrid = 0;
        bool isTable = false;
        if (!readXrefSection(bytes, offset, entries, &dict, &previous, &hybrid,
                             &isTable))
            return false;
        if (newest) {
            trailer->root = spanText(bytes, dict.value("Root"));
            trailer->info = spanText(bytes, dict.value("Info"));
            trailer->id = spanText(bytes, dict.value("ID"));
            trailer->size = spanText(bytes, dict.value("Size")).toInt();
            trailer->encrypted = dict.contains("Encrypt");
            trailer->tableSection = isTable;
            newest = false;
        } else if (dict.contains("Encrypt")) {
            trailer->encrypted = true;
        }
        if (hybrid > 0 && hybrid < bytes.size() && !visited.contains(hybrid)) {
            visited.insert(hybrid);
            QMap<QByteArray, Span> hybridDict;
            int hybridPrevious = 0;
            int hybridHybrid = 0;
            bool hybridIsTable = false;
            if (!readXrefSection(bytes, hybrid, entries, &hybridDict,
                                 &hybridPrevious, &hybridHybrid,
                                 &hybridIsTable))
                return false;
            if (hybridDict.contains("Encrypt")) trailer->encrypted = true;
        }
        offset = previous;
    }
    return !trailer->root.isEmpty() && !trailer->encrypted;
}

// Returns the span to replace when the color space is a device space that has
// an unambiguous ICC equivalent, or an invalid span otherwise.
Span deviceRedGreenBlue(const QByteArray &bytes, const Span &colorSpace) {
    if (!colorSpace.isValid() || colorSpace.start >= bytes.size()) return {};
    const char first = bytes.at(colorSpace.start);
    if (first == '/') {
        Scanner scanner(bytes, colorSpace.start);
        const int start = scanner.position();
        if (scanner.name() != "DeviceRGB") return {};
        return Span{start, scanner.position()};
    }
    if (first != '[') return {};
    Scanner scanner(bytes, colorSpace.start + 1);
    if (scanner.name() != "Indexed") return {};
    scanner.skipSpace();
    const int baseStart = scanner.position();
    if (scanner.name() != "DeviceRGB") return {}; // an array base is explicit
    return Span{baseStart, scanner.position()};
}

struct Fix {
    int objectNumber = 0;
    int generation = 0;
    int objectStart = 0;
    int objectEnd = 0;
    Span colorSpace;
};

} // namespace

QByteArray promoteImageColorSpaces(const QByteArray &bytes) {
    if (bytes.size() < 64) return bytes;
    if (bytes.left(1024).indexOf("%PDF-") < 0) return bytes;
    const QByteArray profile = profileData();
    if (profile.isEmpty()) return bytes;

    QMap<int, XrefEntry> entries;
    Trailer trailer;
    if (!readXrefChain(bytes, &entries, &trailer)) return bytes;

    QVector<int> offsets;
    offsets.reserve(entries.size());
    for (auto it = entries.constBegin(); it != entries.constEnd(); ++it)
        offsets.append(it.value().offset);
    std::sort(offsets.begin(), offsets.end());
    offsets.erase(std::unique(offsets.begin(), offsets.end()), offsets.end());

    QVector<Fix> fixes;
    qint64 appended = 0;
    for (auto it = entries.constBegin(); it != entries.constEnd(); ++it) {
        const int objectNumber = it.key();
        const XrefEntry entry = it.value();
        if (entry.offset <= 0 || entry.offset + 8 >= bytes.size()) continue;
        Scanner scanner(bytes, entry.offset);
        bool okNumber = false;
        bool okGeneration = false;
        const int declaredNumber = scanner.token().toInt(&okNumber);
        const int declaredGeneration = scanner.token().toInt(&okGeneration);
        if (!okNumber || !okGeneration || declaredNumber != objectNumber ||
            declaredGeneration != entry.generation)
            continue;
        if (scanner.token() != "obj") continue;
        QMap<QByteArray, Span> dict;
        if (!scanner.parseDict(&dict)) continue;
        if (spanText(bytes, dict.value("Subtype")).trimmed() != "/Image")
            continue;
        if (dict.contains("ImageMask")) continue;
        if (!dict.contains("ColorSpace")) continue;
        const Span colorSpace =
            deviceRedGreenBlue(bytes, dict.value("ColorSpace"));
        if (!colorSpace.isValid()) continue;

        const auto next =
            std::upper_bound(offsets.begin(), offsets.end(), entry.offset);
        const int limit = next == offsets.end() ? bytes.size() : *next;
        const int endobj = bytes.lastIndexOf("endobj", limit - 1);
        if (endobj < entry.offset || endobj + 6 > limit) continue;
        const int objectEnd = endobj + 6;
        if (colorSpace.end > objectEnd) continue;
        appended += objectEnd - entry.offset;
        if (appended > kMaxAppendedBytes) return bytes;
        fixes.append(Fix{objectNumber, entry.generation, entry.offset,
                         objectEnd, colorSpace});
    }
    if (fixes.isEmpty()) return bytes;

    const int profileNumber =
        qMax(trailer.size, fixes.last().objectNumber + 1) + 1;

    struct Added {
        int number = 0;
        int generation = 0;
        int offset = 0;
    };
    QVector<Added> added_objects;

    QByteArray added;
    for (const Fix &fix : fixes) {
        if (!added.isEmpty() && !added.endsWith('\n')) added.append('\n');
        // Objects are copied verbatim so /Length, filters and everything else
        // stay exactly as the producer wrote them; only one value changes.
        QByteArray body =
            bytes.mid(fix.objectStart, fix.objectEnd - fix.objectStart);
        const int localStart = fix.colorSpace.start - fix.objectStart;
        body.replace(localStart, fix.colorSpace.end - fix.colorSpace.start,
                     "[/ICCBased " + QByteArray::number(profileNumber) +
                         " 0 R]");
        added_objects.append(Added{fix.objectNumber, fix.generation,
                                   int(bytes.size() + added.size())});
        added += body;
        if (!added.endsWith('\n')) added.append('\n');
    }

    added_objects.append(
        Added{profileNumber, 0, int(bytes.size() + added.size())});
    added += QByteArray::number(profileNumber) +
             " 0 obj\n<< /N 3 /Alternate /DeviceRGB /Length " +
             QByteArray::number(profile.size()) + " >>\nstream\n";
    added += profile;
    added += "\nendstream\nendobj\n";

    // The update repeats the style of the section it extends: Core Graphics
    // opens a table appended to a table and a stream appended to a stream, but
    // rejects the mismatched pair, so both forms are needed here.
    const int xrefOffset = bytes.size() + added.size();
    if (trailer.tableSection) {
        added += "xref\n";
        for (const Added &object : added_objects) {
            added +=
                QByteArray::number(object.number) + " 1\n" +
                QByteArray::number(object.offset).rightJustified(10, '0') +
                " " +
                QByteArray::number(object.generation).rightJustified(5, '0') +
                " n \n";
        }
        added += "trailer\n<< /Size " + QByteArray::number(profileNumber + 1) +
                 " /Prev " + QByteArray::number(trailer.startxref) + " /Root " +
                 trailer.root;
        if (!trailer.info.isEmpty()) added += " /Info " + trailer.info;
        if (!trailer.id.isEmpty()) added += " /ID " + trailer.id;
        added +=
            " >>\nstartxref\n" + QByteArray::number(xrefOffset) + "\n%%EOF\n";
    } else {
        const int xrefNumber = profileNumber + 1;
        const qint64 total = bytes.size() + added.size() + 4096;
        const int offsetWidth = total < 0xFFFFFFFFLL ? 4 : 8;
        QByteArray table;
        for (const Added &object : added_objects) {
            table.append(char(1)); // type 1: an object at a file offset
            for (int b = offsetWidth - 1; b >= 0; --b)
                table.append(char((qint64(object.offset) >> (8 * b)) & 0xFF));
            table.append(char(object.generation >> 8));
            table.append(char(object.generation & 0xFF));
        }
        uLongf compressedSize = compressBound(uLong(table.size()));
        QByteArray compressed(int(compressedSize), '\0');
        if (compress2(reinterpret_cast<Bytef *>(compressed.data()),
                      &compressedSize,
                      reinterpret_cast<const Bytef *>(table.constData()),
                      uLong(table.size()), Z_DEFAULT_COMPRESSION) != Z_OK)
            return bytes;
        compressed.truncate(int(compressedSize));

        QByteArray index;
        for (const Added &object : added_objects) {
            if (!index.isEmpty()) index.append(' ');
            index.append(QByteArray::number(object.number));
            index.append(" 1");
        }
        added += QByteArray::number(xrefNumber) +
                 " 0 obj\n<< /Type /XRef /W [1 " +
                 QByteArray::number(offsetWidth) + " 2] /Index [" + index +
                 "] /Size " + QByteArray::number(xrefNumber + 1) + " /Root " +
                 trailer.root;
        if (!trailer.info.isEmpty()) added += " /Info " + trailer.info;
        if (!trailer.id.isEmpty()) added += " /ID " + trailer.id;
        added += " /Prev " + QByteArray::number(trailer.startxref) +
                 " /Filter /FlateDecode /Length " +
                 QByteArray::number(compressed.size()) + " >>\nstream\n";
        added += compressed;
        added += "\nendstream\nendobj\nstartxref\n" +
                 QByteArray::number(xrefOffset) + "\n%%EOF\n";
    }

    QByteArray output = bytes;
    output += added;
    return output;
}
