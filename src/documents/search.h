#pragma once

#include "documents/pdf_document.h"

#include <QMetaType>
#include <QString>
#include <QVector>

using SearchResultId = quint64;

enum class SearchMode { Literal };

struct SearchRequest {
    QString pattern;
    SearchMode mode = SearchMode::Literal;
    bool matchCase = false;
    PageIndex originPage = 0;
    int maxResults = 1000;
};

struct SearchResult {
    SearchResultId id = 0;
    PageIndex page = 0;
    // Zero-based ordinal of the match within the page, in document order.
    int indexOnPage = 0;
    QString text;
    QString contextBefore;
    QString contextAfter;
};

Q_DECLARE_METATYPE(SearchRequest)
Q_DECLARE_METATYPE(SearchResult)
