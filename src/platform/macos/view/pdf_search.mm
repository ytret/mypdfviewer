#include "pdf_search.h"

#include <QElapsedTimer>
#include <QTimer>

#include <algorithm>

namespace {
// Stay well below a frame so typing, scrolling, and painting keep running
// while a rare term is scanned across a large manual. A single page can still
// take longer than this budget; cancellation is checked between pages.
constexpr qint64 scanBudgetMs = 6;
} // namespace

@implementation PdfTextSearch {
    PDFDocument *_document;
    SearchRequest _request;
    QTimer *_timer;
    QVector<SearchResult> _pending;
    NSMutableArray<PDFSelection *> *_pendingSelections;
    int _origin;
    int _scanned;
    SearchResultId _nextId;
    int _found;
    bool _capped;
    bool _truncated;
    bool _cancelled;
    bool _completed;
}

- (instancetype)initWithDocument:(PDFDocument *)document
                         request:(SearchRequest)request {
    if ((self = [super init])) {
        _document = document;
        _request = std::move(request);
        // Zero means "no result" to the shell.
        _nextId = 1;
        _pendingSelections = [NSMutableArray new];
        _timer = new QTimer;
        _timer->setSingleShot(true);
        _timer->setInterval(0);
        __weak PdfTextSearch *weakSelf = self;
        QObject::connect(_timer, &QTimer::timeout, _timer,
                         [weakSelf] { [weakSelf step]; });
    }

    return self;
}

- (void)dealloc {
    [self cancel];
    delete _timer;
}

- (void)start {
    if (_cancelled || _completed) return;
    if (!_document || _document.pageCount == 0 || _request.pattern.isEmpty() ||
        _request.maxResults <= 0) {
        [self finish:false];

        return;
    }
    _origin =
        std::clamp(int(_request.originPage), 0, int(_document.pageCount) - 1);
    _timer->start();
}

- (void)cancel {
    if (_cancelled || _completed) return;
    _cancelled = true;
    if (_timer) _timer->stop();
    self.resultsAdded = nil;
    self.finished = nil;
    [_pendingSelections removeAllObjects];
    _pending.clear();
}

- (void)step {
    if (_cancelled || _completed) return;

    QElapsedTimer budget;
    budget.start();
    const int pageCount = int(_document.pageCount);

    while (!_cancelled && !_truncated && _scanned < pageCount &&
           budget.elapsed() < scanBudgetMs) {
        const int pageIndex = (_origin + _scanned) % pageCount;
        ++_scanned;
        [self scanPage:pageIndex];
        if (!_pending.isEmpty()) [self post];
    }

    if (_cancelled) return;
    if (_truncated || _scanned >= pageCount) {
        [self finish:_truncated];

        return;
    }
    _timer->start();
}

- (void)scanPage:(int)pageIndex {
    PDFPage *page = [_document pageAtIndex:pageIndex];
    NSString *nativeText = page.string;
    if (nativeText.length == 0) return;

    const QString text = QString::fromNSString(nativeText);
    const Qt::CaseSensitivity sensitivity =
        _request.matchCase ? Qt::CaseSensitive : Qt::CaseInsensitive;
    const int maximum = std::max(1, _request.maxResults);
    int from = 0;
    int ordinal = 0;

    while (!_cancelled) {
        const qsizetype start =
            text.indexOf(_request.pattern, from, sensitivity);
        if (start < 0) return;
        if (_capped) {
            // The cap is exact: one additional match anywhere after the last
            // stored result makes the search report 1000+.
            _truncated = true;

            return;
        }

        PDFSelection *selection = [page
            selectionForRange:NSMakeRange(NSUInteger(start),
                                          NSUInteger(_request.pattern.size()))];
        NSString *selected = selection.string;
        if (!selection || selected.length == 0 ||
            QString::fromNSString(selected).compare(_request.pattern,
                                                    sensitivity) != 0) {
            // PDFKit index spaces occasionally disagree with page.string.
            // Skip a malformed occurrence rather than paint a wrong range.
            from = int(start) + 1;

            continue;
        }

        const QString matched = QString::fromNSString(selected);
        const int matchedSize = int(std::max<qsizetype>(1, matched.size()));
        const int contextStart = std::max(0, int(start) - 64);
        SearchResult result;
        result.id = _nextId++;
        result.page = pageIndex;
        result.indexOnPage = ordinal++;
        result.text = matched;
        result.contextBefore =
            text.mid(contextStart, int(start) - contextStart);
        result.contextAfter = text.mid(int(start) + matchedSize, 64);
        _pending.append(std::move(result));
        [_pendingSelections addObject:selection];
        ++_found;
        if (_found >= maximum) _capped = true;
        from = int(start) + matchedSize;
    }
}

- (void)post {
    if (_cancelled || _completed) return;

    auto results = std::move(_pending);
    NSArray<PDFSelection *> *selections = [_pendingSelections copy];
    [_pendingSelections removeAllObjects];
    _pending = {};
    if (self.resultsAdded) self.resultsAdded(std::move(results), selections);
}

- (void)finish:(BOOL)truncated {
    if (_cancelled || _completed) return;
    _timer->stop();
    // Flush before marking complete; post() ignores completed searches. A
    // results callback may cancel or replace the driver, in which case the
    // terminal callback has already been dropped.
    [self post];
    _completed = true;
    auto callback = self.finished;
    self.resultsAdded = nil;
    self.finished = nil;
    if (callback) callback(truncated);
}
@end
