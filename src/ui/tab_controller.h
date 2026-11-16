#pragma once

#include "documents/document_registry.h"
#include "documents/search.h"
#include "input/document_keys.h"
#include "navigation/navigation_history.h"
#include "state/app_settings.h"
#include "state/state_store.h"
#include <QJsonArray>
#include <QPersistentModelIndex>
#include <QSet>
#include <QTimer>
#include <QWidget>

class PdfView;
class FindBar;
class SearchSession;
class QLabel;
class QSplitter;
class QTreeView;
class QLineEdit;
class OutlineFilter;
class QStackedLayout;
class QCheckBox;
class QVBoxLayout;
class QShortcut;
using TabId = QUuid;

class TabController final : public QWidget {
    Q_OBJECT
  public:
    TabController(DocumentHandle document, DocumentRegistry &registry,
                  TabId id = QUuid::createUuid(),
                  bool highlightCurrentSection = true,
                  const QVector<DocumentKeyBinding> &documentKeys =
                      defaultDocumentBindings());
    const TabId &id() const { return id_; }
    DocumentHandle document() const { return document_; }
    PdfView *view() const { return view_; }
    bool isLoaded() const;
    QString title() const;
    QString error() const;
    ViewState captureState() const;
    void restoreState(const ViewState &state);
    void retry();
    void locate();
    void setAppearance(AppearanceMode mode);
    void applyAppearance();
    ReadingState captureReading() const;
    void initializeReading(const AppSettings &settings);
    void restoreReading(const ReadingState &state);
    void focusDocument();
    bool navigate(const Destination &destination,
                  Qt::KeyboardModifiers modifiers = {});
    bool enterPage(const QString &input, QString &error);
    void back();
    void forward();
    bool canBack() const { return history_.canBack(); }
    bool canForward() const { return history_.canForward(); }
    void focusOutlineSearch();
    void setDocumentKeyBindings(const QVector<DocumentKeyBinding> &keys);
    bool supportsTextSearch() const;
    bool findVisible() const;
    void showFind();
    void closeFind();
    void findNext();
    void findPrevious();
    bool canFindNext() const;
    bool canFindPrevious() const;
    void toggleSidebar();
    bool sidebarVisible() const;
    bool outlineFollowsReading() const;
    void setOutlineFollowsReading(bool follow);
    bool highlightsCurrentSection() const { return highlightCurrentSection_; }
    void setHighlightCurrentSection(bool highlight);
    void copyReadingStateFrom(const TabController &source, bool includeHistory);
    quint64 lastActive = 0;

  signals:
    void changed();
    void closeRequested();
    void filesDropped(const QStringList &paths);
    void destinationTabRequested(Destination destination);

  protected:
    bool eventFilter(QObject *watched, QEvent *event) override;
    void showEvent(QShowEvent *event) override;

  private:
    void bindDocument();
    void ensureFindBar();
    void resetFindState();
    void startFindSearch();
    void updateFindUi();
    void showSearchResult(SearchResultId id, bool reveal);
    void updateOutline(bool force = false);
    void activateOutline();
    void flushOutlineFilter();
    void filterOutline(const QString &text);
    QSplitter *splitter_;
    QVBoxLayout *readerLayout_ = nullptr;
    FindBar *findBar_ = nullptr;
    SearchSession *findSession_ = nullptr;
    QTimer findTimer_;
    bool findRestartPending_ = false;
    bool findRevealed_ = false;
    int findOriginPage_ = 0;
    QShortcut *findEscape_ = nullptr;
    QWidget *sidebar_;
    QLineEdit *search_;
    QTreeView *tree_;
    QCheckBox *followReading_;
    void invalidateOutlineWidth();
    QPersistentModelIndex middlePressedOutline_;
    // The section last handled while tracking the reading position. The
    // selection cannot track it when highlighting is off but following is on.
    QPersistentModelIndex outlineTarget_;
    QLabel *outlineEmpty_;
    OutlineFilter *filter_;
    // User keystrokes debounce the expensive proxy rebuild. Programmatic text
    // changes (restoring a tab, Escape) still apply synchronously.
    QTimer filterTimer_;
    bool filterEditPending_ = false;
    NavigationHistory history_;
    QSet<quint64> expansion_;
    bool filtering_ = false;
    int sidebarWidth_ = 260;
    TabId id_;
    DocumentHandle document_;
    DocumentRegistry &registry_;
    bool highlightCurrentSection_ = true;
    PdfView *view_ = nullptr;
    QVector<DocumentKeyBinding> documentKeys_;
    QStackedLayout *layout_;
    QWidget *failure_;
    QLabel *error_;
    QWidget *reloadStatus_;
    QLabel *reloadMessage_;
    std::optional<ReadingState> stagedReading_;
    ViewState state_;
    QString attachError_;
    QJsonObject savedSidebar_;
    // Expansion changes independently of the reading position. Checkpoints
    // must not walk a large outline each time scrolling pauses.
    mutable bool sidebarExpansionDirty_ = true;
    bool outlineChangeQueued_ = false;
    mutable QJsonArray expandedPaths_, baselinePaths_;
    void restoreSidebar();
};
