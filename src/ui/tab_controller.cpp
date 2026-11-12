#include "navigation/outline_model.h"
#include "pdf_view.h"
#include "tab_controller.h"
#include <QApplication>
#include <QCache>
#include <QContextMenuEvent>
#include <QFileDialog>
#include <QFileInfo>
#include <QHBoxLayout>
#include <QHeaderView>
#include <QItemSelectionModel>
#include <QJsonArray>
#include <QJsonDocument>
#include <QKeyEvent>
#include <QLabel>
#include <QLineEdit>
#include <QMenu>
#include <QMouseEvent>
#include <QPainter>
#include <QPixmap>
#include <QPushButton>
#include <QScrollBar>
#include <QSplitter>
#include <QStackedLayout>
#include <QStyleHints>
#include <QStyledItemDelegate>
#include <QTimer>
#include <QTreeView>
#include <QVBoxLayout>
#include <QWheelEvent>
#include <algorithm>
#include <tuple>

namespace {
#ifdef Q_OS_MACOS
struct OutlineLabel {
    QString text;
    QSize size;
    QFont font;
    qint64 palette;
    qreal scale;
    QStyle::State state;
    QStyleOptionViewItem::ViewItemFeatures features;
    Qt::LayoutDirection direction;
    Qt::TextElideMode elide;
    Qt::Alignment alignment;
    bool operator==(const OutlineLabel &) const = default;
};

size_t qHash(const OutlineLabel &label, size_t seed) {
    return qHashMulti(seed, label.text, label.size, label.font, label.palette,
                      label.scale, label.state.toInt(), label.features.toInt(),
                      label.direction, label.elide, label.alignment.toInt());
}
#endif

class OutlineTree final : public QTreeView {
  public:
    using QTreeView::QTreeView;

    void scrollTo(const QModelIndex &index, ScrollHint hint) override {
        // Following a selection should leave collapsed branches closed.
        if (visualRect(index).isEmpty()) return;
        // Qt scrolls both axes when bringing a row into view.
        auto *bar = horizontalScrollBar();
        const int horizontalPosition = bar->value();
        QTreeView::scrollTo(index, hint);
        bar->setValue(horizontalPosition);
    }

  protected:
    void mouseDoubleClickEvent(QMouseEvent *event) override {
        if (event->button() != Qt::LeftButton) {
            event->accept();
            return;
        }

        QTreeView::mouseDoubleClickEvent(event);
    }

    void contextMenuEvent(QContextMenuEvent *event) override {
        const QPersistentModelIndex index =
            event->reason() == QContextMenuEvent::Keyboard
                ? currentIndex()
                : indexAt(event->pos());
        if (!index.isValid()) return;

        auto *menu = new QMenu(this);
        menu->setAttribute(Qt::WA_DeleteOnClose);
        const bool expanded = isExpanded(index);
        auto *section = menu->addAction(expanded ? tr("Collapse section")
                                                 : tr("Expand section"));
        section->setEnabled(model()->hasChildren(index));
        connect(section, &QAction::triggered, this, [this, index, expanded] {
            if (index.isValid()) setExpanded(index, !expanded);
        });
        for (const bool expand : {true, false}) {
            auto *action = menu->addAction(expand ? tr("Expand subsections")
                                                  : tr("Collapse subsections"));
            bool hasSubsections = false;
            for (int row = 0; row < model()->rowCount(index); ++row)
                hasSubsections |=
                    model()->hasChildren(model()->index(row, 0, index));
            action->setEnabled(hasSubsections);
            connect(action, &QAction::triggered, this, [this, index, expand] {
                if (!index.isValid()) return;
                // Expanded subsections hidden under a collapsed section would
                // show no effect, so open the section too. Collapsing leaves
                // the section open to show its now collapsed children.
                if (expand) setExpanded(index, true);
                QList<QModelIndex> pending{index};
                while (!pending.isEmpty()) {
                    const auto parent = pending.takeLast();
                    for (int row = 0; row < model()->rowCount(parent); ++row) {
                        const auto child = model()->index(row, 0, parent);
                        if (!model()->hasChildren(child)) continue;
                        setExpanded(child, expand);
                        pending.append(child);
                    }
                }
            });
        }

        menu->addSeparator();
        connect(menu->addAction(tr("Expand all")), &QAction::triggered, this,
                &QTreeView::expandAll);
        connect(menu->addAction(tr("Collapse all")), &QAction::triggered, this,
                &QTreeView::collapseAll);
        menu->popup(event->globalPos());
        event->accept();
    }

    int sizeHintForColumn(int column) const override {
        // Keep short rows clickable across the full sidebar width. The width
        // also covers every expanded row below the viewport so the horizontal
        // scrollbar reaches the longest title. Measuring the rows is
        // proportional to the whole outline, and the header asks for this hint
        // on every resize event, so remember the measured width instead of
        // rescanning while the sidebar or the window is dragged.
        if (!columnWidthValid_) {
            columnWidthValid_ = true;
            columnWidth_ = QTreeView::sizeHintForColumn(column);
        }
        return std::max(viewport()->width(), columnWidth_);
    }

  public:
    // Call this when rows, their labels or their expansion can have changed.
    void invalidateColumnWidth() {
        columnWidthValid_ = false;
        if (columnWidthRefreshQueued_) return;
        columnWidthRefreshQueued_ = true;
        // Recompute once the pending layout has settled so the horizontal
        // scroll range still covers the rows that just appeared.
        QTimer::singleShot(0, this, [this] {
            columnWidthRefreshQueued_ = false;
            if (!columnWidthValid_ && header()) resizeColumnToContents(0);
        });
    }

  protected:
    void changeEvent(QEvent *event) override {
        QTreeView::changeEvent(event);
        if (event->type() == QEvent::FontChange ||
            event->type() == QEvent::StyleChange) {
            invalidateColumnWidth();
        }
    }

#ifdef Q_OS_MACOS
    void drawBranches(QPainter *painter, const QRect &rect,
                      const QModelIndex &index) const override {
        const auto *nativeStyle = style();
        if (nativeStyle->name() != QStringLiteral("macos") ||
            selectionModel()->isSelected(index) || !rootIsDecorated() ||
            rect.width() < indentation() || rect.isEmpty()) {
            QTreeView::drawBranches(painter, rect, index);
            return;
        }

        // The macOS style draws one disclosure arrow for a branch with
        // children. Caching it avoids a native redraw for every visible
        // branch on every resize.
        if (index.flags().testFlag(Qt::ItemNeverHasChildren) ||
            !model()->hasChildren(index))
            return;

        const bool expanded = isExpanded(index);
        const bool rtl = isRightToLeft();
        const QRect indicator(rtl ? rect.left()
                                  : rect.right() - indentation() + 1,
                              rect.top(), indentation(), rect.height());
        const qreal scale = painter->device()->devicePixelRatioF();
        const auto key = std::make_tuple(nativeStyle, indicator.size(),
                                         palette().cacheKey(), scale, rtl);
        if (key != branchKey_) {
            branchKey_ = key;
            closedArrow_ = {};
            openArrow_ = {};
        }

        auto &arrow = expanded ? openArrow_ : closedArrow_;
        if (arrow.isNull()) {
            arrow = QPixmap(indicator.size() * scale);
            arrow.setDevicePixelRatio(scale);
            arrow.fill(Qt::transparent);
            QPainter raster(&arrow);
            QStyleOption option;
            option.initFrom(this);
            option.rect = QRect(QPoint(), indicator.size());
            option.state.setFlag(QStyle::State_Children);
            option.state.setFlag(QStyle::State_Open, expanded);
            nativeStyle->drawPrimitive(QStyle::PE_IndicatorBranch, &option,
                                       &raster, this);
        }

        painter->drawPixmap(indicator.topLeft(), arrow);
    }

  private:
    mutable int columnWidth_ = 0;
    mutable bool columnWidthValid_ = false;
    bool columnWidthRefreshQueued_ = false;
    using BranchKey = std::tuple<const QStyle *, QSize, qint64, qreal, bool>;
    mutable BranchKey branchKey_{};
    mutable QPixmap closedArrow_;
    mutable QPixmap openArrow_;
#endif
};

#ifdef Q_OS_MACOS
class OutlineScrollBar final : public QScrollBar {
  public:
    using QScrollBar::QScrollBar;

  protected:
    void wheelEvent(QWheelEvent *event) override {
        const auto angle = event->angleDelta();
        // Cocoa marks precise scroll events as synthesized by the system.
        // It also estimates pixel deltas for ordinary mouse wheels.
        if (event->source() != Qt::MouseEventSynthesizedBySystem ||
            qAbs(angle.x()) <= qAbs(angle.y()) ||
            (event->modifiers() & (Qt::ControlModifier | Qt::ShiftModifier))) {
            QScrollBar::wheelEvent(event);
            return;
        }

        const int delta = event->pixelDelta().x();
        const int previous = value();
        setValue(previous + (invertedControls() ? -delta : delta));
        event->setAccepted(value() != previous);
    }
};

class OutlineDelegate final : public QStyledItemDelegate {
  public:
    explicit OutlineDelegate(QTreeView *tree) : QStyledItemDelegate(tree) {}

    void paint(QPainter *painter, const QStyleOptionViewItem &option,
               const QModelIndex &index) const override {
        // A window resize can repaint every outline row even when its label
        // and width are unchanged. Reuse the rasterized labels, keeping native
        // selection, focus and hover painting on the normal delegate path.
        if (option.rect.isEmpty() ||
            (option.state & (QStyle::State_Selected | QStyle::State_HasFocus |
                             QStyle::State_MouseOver))) {
            QStyledItemDelegate::paint(painter, option, index);
            return;
        }

        QStyleOptionViewItem item(option);
        initStyleOption(&item, index);
        constexpr auto titleFeatures =
            QStyleOptionViewItem::HasDisplay |
            QStyleOptionViewItem::IsDecoratedRootColumn;
        if ((item.features & ~titleFeatures) ||
            item.backgroundBrush.style() != Qt::NoBrush) {
            QStyledItemDelegate::paint(painter, option, index);
            return;
        }

        const auto *style = item.widget->style();
        if (style_ != style) {
            labels_.clear();
            style_ = style;
        }

        const qreal scale = painter->device()->devicePixelRatioF();
        const OutlineLabel key{item.text,
                               item.rect.size(),
                               item.font,
                               item.palette.cacheKey(),
                               scale,
                               item.state,
                               item.features,
                               item.direction,
                               item.textElideMode,
                               item.displayAlignment};
        if (const auto *label = labels_.object(key)) {
            painter->drawPixmap(item.rect.topLeft(), *label);
            return;
        }

        const auto pixels = item.rect.size() * scale;
        const auto cost = qsizetype(pixels.width()) * pixels.height() * 4;
        if (cost > labels_.maxCost()) {
            QStyledItemDelegate::paint(painter, option, index);
            return;
        }

        QPixmap label(pixels);
        label.setDevicePixelRatio(scale);
        label.fill(Qt::transparent);
        QPainter raster(&label);
        item.rect.moveTopLeft({0, 0});
        style->drawControl(QStyle::CE_ItemViewItem, &item, &raster,
                           item.widget);
        raster.end();

        painter->drawPixmap(option.rect.topLeft(), label);
        labels_.insert(key, new QPixmap(std::move(label)), cost);
    }

  private:
    mutable const QStyle *style_ = nullptr;
    mutable QCache<OutlineLabel, QPixmap> labels_{8 * 1024 * 1024};
};
#endif
} // namespace

TabController::TabController(DocumentHandle document,
                             DocumentRegistry &registry, TabId id)
    : id_(id), document_(std::move(document)), registry_(registry) {
    auto *outer = new QVBoxLayout(this);
    outer->setContentsMargins(0, 0, 0, 0);

    reloadStatus_ = new QWidget(this);
    reloadStatus_->setSizePolicy(QSizePolicy::Preferred, QSizePolicy::Maximum);
    auto *statusLayout = new QHBoxLayout(reloadStatus_);
    reloadMessage_ = new QLabel(reloadStatus_);
    reloadMessage_->setTextFormat(Qt::PlainText);
    reloadMessage_->setWordWrap(true);
    statusLayout->addWidget(reloadMessage_, 1);
    auto *reloadRetry = new QPushButton("Retry", reloadStatus_);
    auto *reloadLocate = new QPushButton("Locate…", reloadStatus_);
    statusLayout->addWidget(reloadRetry);
    statusLayout->addWidget(reloadLocate);
    connect(reloadRetry, &QPushButton::clicked, this, &TabController::retry);
    connect(reloadLocate, &QPushButton::clicked, this, &TabController::locate);
    outer->addWidget(reloadStatus_);
    reloadStatus_->hide();

    splitter_ = new QSplitter(this);
    outer->addWidget(splitter_, 1);
    sidebar_ = new QWidget(splitter_);
    sidebar_->setMinimumWidth(160);
    auto *sidebarLayout = new QVBoxLayout(sidebar_);
    auto *heading = new QLabel("Contents", sidebar_);
    sidebarLayout->addWidget(heading);

    search_ = new QLineEdit(sidebar_);
    search_->setPlaceholderText("Filter contents");
    search_->setAccessibleName("Search table of contents");
    search_->setClearButtonEnabled(true);
    sidebarLayout->addWidget(search_);

    tree_ = new OutlineTree(sidebar_);
#ifdef Q_OS_MACOS
    tree_->setItemDelegate(new OutlineDelegate(tree_));
    tree_->setHorizontalScrollBar(new OutlineScrollBar(Qt::Horizontal));
#endif
    tree_->setHeaderHidden(true);
    tree_->setHorizontalScrollMode(QAbstractItemView::ScrollPerPixel);
    tree_->setEditTriggers(QAbstractItemView::NoEditTriggers);
    tree_->setUniformRowHeights(true);
    tree_->setAccessibleName("Table of contents");
    filter_ = new OutlineFilter(this);
    tree_->setModel(filter_);
    tree_->header()->setStretchLastSection(false);
    tree_->header()->setSectionResizeMode(QHeaderView::ResizeToContents);
    // Include expanded rows below the viewport in the scroll range.
    tree_->header()->setResizeContentsPrecision(-1);

    auto *outlineArea = new QWidget(sidebar_);
    auto *outlineLayout = new QStackedLayout(outlineArea);
    outlineLayout->setContentsMargins(0, 0, 0, 0);
    outlineLayout->addWidget(tree_);
    sidebarLayout->addWidget(outlineArea, 1);
    outlineEmpty_ = new QLabel(sidebar_);
    outlineEmpty_->setWordWrap(true);
    outlineEmpty_->setAlignment(Qt::AlignLeft | Qt::AlignTop);
    outlineLayout->addWidget(outlineEmpty_);

    search_->installEventFilter(this);
    tree_->installEventFilter(this);
    tree_->viewport()->installEventFilter(this);
    connect(search_, &QLineEdit::textChanged, this,
            &TabController::filterOutline);
    connect(tree_, &QTreeView::clicked, this, [this] { activateOutline(); });

    auto *reader = new QWidget(splitter_);
    splitter_->handle(1)->installEventFilter(this);
    splitter_->setStretchFactor(1, 1);
    splitter_->setSizes({260, 840});

    layout_ = new QStackedLayout(reader);
    layout_->setContentsMargins(0, 0, 0, 0);
    failure_ = new QWidget(this);
    auto *failureLayout = new QVBoxLayout(failure_);
    failureLayout->addStretch();
    error_ = new QLabel(failure_);
    error_->setTextFormat(Qt::PlainText);
    error_->setWordWrap(true);
    error_->setAlignment(Qt::AlignCenter);
    error_->setTextInteractionFlags(Qt::TextSelectableByMouse);
    failureLayout->addWidget(error_);

    auto *retry = new QPushButton("Retry", failure_);
    retry->setMaximumWidth(160);
    failureLayout->addWidget(retry, 0, Qt::AlignHCenter);
    auto *locate = new QPushButton("Locate…", failure_);
    locate->setMaximumWidth(160);
    failureLayout->addWidget(locate, 0, Qt::AlignHCenter);
    connect(locate, &QPushButton::clicked, this, &TabController::locate);

    auto *close = new QPushButton("Close Tab", failure_);
    close->setMaximumWidth(160);
    failureLayout->addWidget(close, 0, Qt::AlignHCenter);
    connect(close, &QPushButton::clicked, this, &TabController::closeRequested);
    failureLayout->addStretch();
    layout_->addWidget(failure_);

    connect(retry, &QPushButton::clicked, this, &TabController::retry);
    connect(&registry_, &DocumentRegistry::documentChanged, this,
            [this](DocumentRecord *record) {
                if (record == document_.get()) bindDocument();
            });

    connect(
        &registry_, &DocumentRegistry::revisionStaging, this,
        [this](DocumentRecord *record, PdfRevision candidate, bool &accepted) {
            if (record != document_.get() || !isLoaded()) return;
            stagedReading_ = captureReading();
            if (!view_->attachRevision(candidate, attachError_))
                accepted = false;
        });

    connect(
        &registry_, &DocumentRegistry::revisionFinished, this,
        [this](DocumentRecord *record, bool committed) {
            if (record != document_.get() || !stagedReading_) return;
            auto reading = *stagedReading_;
            stagedReading_.reset();
            if (!committed) {
                QString rollbackError;
                if (view_->revision() != document_->revision)
                    view_->attachRevision(document_->revision, rollbackError);
            } else {
                history_.prune(document_->revision->pageCount());
                filter_->setSourceModel(document_->outline.get());
                expansion_.clear();
                filterOutline(search_->text());
            }
            attachError_.clear();
            reading.view.anchor.page =
                std::clamp(reading.view.anchor.page, 0, view_->pageCount() - 1);
            restoreReading(reading);
        });

    connect(qApp->styleHints(), &QStyleHints::colorSchemeChanged, this,
            [this] { applyAppearance(); });

    connect(splitter_, &QSplitter::splitterMoved, this, [this] {
        if (splitter_->sizes().value(0) > 0)
            sidebarWidth_ = splitter_->sizes()[0];
        emit changed();
    });

    connect(tree_, &QTreeView::expanded, this, [this] {
        sidebarExpansionDirty_ = true;
        invalidateOutlineWidth();
        emit changed();
    });
    connect(tree_, &QTreeView::collapsed, this, [this] {
        sidebarExpansionDirty_ = true;
        invalidateOutlineWidth();
        emit changed();
    });
    connect(tree_->verticalScrollBar(), &QScrollBar::valueChanged, this,
            [this] { emit changed(); });

    bindDocument();
}

void TabController::bindDocument() {
    if (document_->revision) {
        if (!view_) {
            view_ = createPdfView().release();
            layout_->addWidget(view_);
            connect(view_, &PdfView::filesDropped, this,
                    &TabController::filesDropped);
            connect(view_, &PdfView::stateChanged, this, [this] {
                updateOutline();
                emit changed();
            });
            connect(view_, &PdfView::navigationRequested, this,
                    [this](Destination destination,
                           Qt::KeyboardModifiers modifiers) {
                        navigate(destination, modifiers);
                    });
        }

        if (view_->revision() != document_->revision) {
            if (view_->revision()) state_ = view_->captureState();
            if (view_->attachRevision(document_->revision, attachError_)) {
                filter_->setSourceModel(document_->outline.get());
                filterOutline(search_->text());
                view_->restoreState(state_);
                applyAppearance();
                restoreSidebar();
            }
        }
    }

    reloadStatus_->setVisible(isLoaded() && !document_->error.isEmpty());
    if (isLoaded() && !document_->error.isEmpty())
        reloadMessage_->setText(
            "Could not update this PDF. Keeping the previous version.\n" +
            document_->error);

    if (isLoaded()) {
        layout_->setCurrentWidget(view_);
    } else {
        error_->setText(QString("Cannot open %1\n\n%2\n\n%3")
                            .arg(title(), error(), document_->path));
        layout_->setCurrentWidget(failure_);
    }

    if (!document_->revision) filterOutline(search_->text());
    emit changed();
}

bool TabController::isLoaded() const { return view_ && view_->revision(); }
QString TabController::title() const {
    return QFileInfo(document_->path).fileName();
}
QString TabController::error() const {
    return attachError_.isEmpty() ? document_->error : attachError_;
}
ViewState TabController::captureState() const {
    return isLoaded() ? view_->captureState() : state_;
}
void TabController::restoreState(const ViewState &state) {
    state_ = state;

    if (isLoaded()) {
        view_->restoreState(state);
        view_->setAppearanceMode(state.appearance);
        applyAppearance();
    }

    emit changed();
}
void TabController::retry() {
    if (!attachError_.isEmpty() && document_->error.isEmpty())
        bindDocument();
    else {
        document_->retries = 0;
        registry_.reload(document_);
    }
}
void TabController::focusDocument() {
    if (isLoaded()) view_->focusDocument();
}

bool TabController::navigate(const Destination &destination,
                             Qt::KeyboardModifiers modifiers) {
    if (!isLoaded() || destination.anchor.page < 0 ||
        destination.anchor.page >= view_->pageCount())
        return false;

    if (modifiers.testFlag(Qt::ControlModifier)) {
        emit destinationTabRequested(destination);
        return true;
    }
    const auto departure = captureState();
    if (!view_->navigate(destination)) return false;

    history_.record(departure);
    emit changed();
    return true;
}
bool TabController::enterPage(const QString &input, QString &error) {
    if (!isLoaded()) return false;
    auto page = document_->revision->resolvePage(input, error);
    return page && navigate({{*page, {}}, std::nullopt});
}
void TabController::back() {
    if (!isLoaded()) return;

    const auto current = captureState();
    if (auto state = history_.back(current)) {
        state->appearance = current.appearance;
        restoreState(*state);
    }
    emit changed();
}
void TabController::forward() {
    if (!isLoaded()) return;

    const auto current = captureState();
    if (auto state = history_.forward(current)) {
        state->appearance = current.appearance;
        restoreState(*state);
    }
    emit changed();
}
void TabController::focusOutlineSearch() {
    sidebar_->show();

    if (view_)
        view_->focusControl(search_);
    else
        search_->setFocus();
    search_->selectAll();
    emit changed();
}
void TabController::toggleSidebar() {
    if (sidebarVisible() && splitter_->sizes().value(0) > 0)
        sidebarWidth_ = splitter_->sizes()[0];

    sidebar_->setVisible(!sidebarVisible());
    if (sidebarVisible())
        splitter_->setSizes(
            {sidebarWidth_, std::max(200, width() - sidebarWidth_)});
    emit changed();
}
bool TabController::sidebarVisible() const { return !sidebar_->isHidden(); }
void TabController::activateOutline() {
    auto *model = document_->outline.get();
    auto *node = model
                     ? model->node(filter_->mapToSource(tree_->currentIndex()))
                     : nullptr;

    if (node && node->destination)
        navigate(*node->destination, QApplication::keyboardModifiers());
}
void TabController::invalidateOutlineWidth() {
    static_cast<OutlineTree *>(tree_)->invalidateColumnWidth();
}

void TabController::filterOutline(const QString &text) {
    sidebarExpansionDirty_ = true;
    const bool entering = !filtering_ && !text.isEmpty();
    auto visit = [&](auto &&self, const QModelIndex &parent,
                     auto action) -> void {
        for (int i = 0; i < filter_->rowCount(parent); ++i) {
            auto index = filter_->index(i, 0, parent);
            action(index);
            self(self, index, action);
        }
    };

    if (entering) {
        expansion_.clear();
        visit(visit, {}, [this](const QModelIndex &index) {
            auto *node = document_->outline->node(filter_->mapToSource(index));
            if (tree_->isExpanded(index)) expansion_.insert(node->id);
        });
    }

    filtering_ = !text.isEmpty();
    filter_->setFilterFixedString(text);

    if (filtering_) {
        tree_->expandAll();
        tree_->setCurrentIndex(filter_->index(0, 0));
    } else {
        tree_->collapseAll();
        visit(visit, {}, [this](const QModelIndex &index) {
            auto *node = document_->outline->node(filter_->mapToSource(index));
            if (expansion_.contains(node->id)) tree_->setExpanded(index, true);
        });
        updateOutline();
    }

    invalidateOutlineWidth();
    const bool hasOutline =
        document_->outline && document_->outline->rowCount() > 0;
    outlineEmpty_->setText(hasOutline ? "No matching contents"
                                      : "This PDF has no table of contents");

    auto *outlineLayout =
        qobject_cast<QStackedLayout *>(tree_->parentWidget()->layout());
    outlineLayout->setCurrentWidget(filter_->rowCount() > 0
                                        ? static_cast<QWidget *>(tree_)
                                        : outlineEmpty_);
    emit changed();
}
void TabController::updateOutline() {
    if (!isLoaded() || filtering_ || !document_->outline) return;

    const auto index = filter_->mapFromSource(
        document_->outline->section(captureState().anchor));
    if (!index.isValid()) {
        tree_->selectionModel()->clearCurrentIndex();
        return;
    }

    if (index == tree_->currentIndex()) return;

    // The section matching the reading position is usually nested, and
    // QTreeView cannot scroll to a row inside a collapsed branch. Reveal the
    // branch so the contents panel follows the page instead of silently
    // highlighting an invisible row.
    for (auto parent = index.parent(); parent.isValid();
         parent = parent.parent()) {
        if (!tree_->isExpanded(parent)) tree_->setExpanded(parent, true);
    }
    tree_->selectionModel()->setCurrentIndex(
        index, QItemSelectionModel::ClearAndSelect | QItemSelectionModel::Rows);
    // Setting the current index does not move the tree on its own.
    tree_->scrollTo(index, QAbstractItemView::PositionAtCenter);
}
bool TabController::eventFilter(QObject *watched, QEvent *event) {
    if (watched == tree_->viewport() &&
        (event->type() == QEvent::MouseButtonPress ||
         event->type() == QEvent::MouseButtonRelease ||
         event->type() == QEvent::MouseButtonDblClick)) {
        auto *mouse = static_cast<QMouseEvent *>(event);
        if (mouse->button() == Qt::MiddleButton) {
            const auto index = tree_->indexAt(mouse->position().toPoint());
            if (event->type() == QEvent::MouseButtonPress) {
                middlePressedOutline_ = index;
            } else {
                const bool activate =
                    event->type() == QEvent::MouseButtonRelease &&
                    index.isValid() && index == middlePressedOutline_;
                middlePressedOutline_ = QPersistentModelIndex();
                if (activate && document_->outline) {
                    const auto *node =
                        document_->outline->node(filter_->mapToSource(index));
                    if (node && node->destination)
                        navigate(*node->destination, Qt::ControlModifier);
                }
            }
            return true;
        }
    }

    if (watched == splitter_->handle(1)) {
        if (view_) {
            switch (event->type()) {
            case QEvent::MouseButtonPress:
            case QEvent::MouseButtonDblClick:
                if (static_cast<QMouseEvent *>(event)->button() ==
                    Qt::LeftButton)
                    view_->setPaneResizeActive(splitter_->opaqueResize());
                break;
            case QEvent::MouseButtonRelease:
                if (static_cast<QMouseEvent *>(event)->button() ==
                    Qt::LeftButton)
                    view_->setPaneResizeActive(false);
                break;
            case QEvent::UngrabMouse:
            case QEvent::Hide:
            case QEvent::WindowDeactivate:
                view_->setPaneResizeActive(false);
                break;
            default:
                break;
            }
        }
        return false;
    }

    if (event->type() == QEvent::KeyPress) {
        auto *key = static_cast<QKeyEvent *>(event);
#ifdef Q_OS_MACOS
        // Qt maps the physical macOS Control key to MetaModifier.
        constexpr auto controlModifier = Qt::MetaModifier;
#else
        constexpr auto controlModifier = Qt::ControlModifier;
#endif
        if (watched == search_ && key->key() == Qt::Key_K &&
            key->modifiers() == controlModifier) {
            const int cursor = search_->cursorPosition();
            search_->setSelection(cursor, search_->text().size() - cursor);
            search_->del();
            return true;
        }

        if (key->key() == Qt::Key_Escape) {
            search_->clear();
            return true;
        }

        if (key->key() == Qt::Key_Return || key->key() == Qt::Key_Enter) {
            activateOutline();
            return true;
        }

        if (watched == search_ &&
            (key->key() == Qt::Key_Down || key->key() == Qt::Key_Up)) {
            if (view_)
                view_->focusControl(tree_);
            else
                tree_->setFocus();
            if (!tree_->currentIndex().isValid())
                tree_->setCurrentIndex(filter_->index(0, 0));
            return true;
        }
    }

    return QWidget::eventFilter(watched, event);
}

void TabController::copyReadingStateFrom(const TabController &source,
                                         bool includeHistory) {
    if (includeHistory) history_ = source.history_;
    sidebarWidth_ = source.sidebarWidth_;
    splitter_->setSizes(source.splitter_->sizes());
    sidebar_->setVisible(source.sidebarVisible());
    expansion_ = source.expansion_;

    QSet<quint64> visibleExpansion;
    auto collect = [&](auto &&self, const QModelIndex &parent) -> void {
        for (int i = 0; i < source.filter_->rowCount(parent); ++i) {
            auto index = source.filter_->index(i, 0, parent);
            auto *node = source.document_->outline->node(
                source.filter_->mapToSource(index));
            if (source.tree_->isExpanded(index))
                visibleExpansion.insert(node->id);
            self(self, index);
        }
    };
    collect(collect, {});

    if (!source.filtering_) expansion_ = visibleExpansion;
    filtering_ = source.filtering_;
    search_->setText(source.search_->text());

    if (search_->text().isEmpty()) filterOutline({});
    tree_->collapseAll();
    auto expand = [&](auto &&self, const QModelIndex &parent) -> void {
        for (int i = 0; i < filter_->rowCount(parent); ++i) {
            auto index = filter_->index(i, 0, parent);
            auto *node = document_->outline->node(filter_->mapToSource(index));
            if (visibleExpansion.contains(node->id))
                tree_->setExpanded(index, true);
            self(self, index);
        }
    };
    expand(expand, {});

    auto selection = source.filter_->mapToSource(source.tree_->currentIndex());
    tree_->setCurrentIndex(filter_->mapFromSource(selection));
    const int scroll = source.tree_->verticalScrollBar()->value();
    QTimer::singleShot(0, this, [this, scroll] {
        tree_->verticalScrollBar()->setValue(scroll);
    });
}

void TabController::setAppearance(AppearanceMode mode) {
    state_.appearance = mode;
    if (view_) view_->setAppearanceMode(mode);

    applyAppearance();
    emit changed();
}
void TabController::applyAppearance() {
    if (!isLoaded()) return;

    const auto mode = captureState().appearance;
    view_->setInverted(
        mode == AppearanceMode::Inverted ||
        (mode == AppearanceMode::FollowSystem &&
         qApp->styleHints()->colorScheme() == Qt::ColorScheme::Dark));
}
void TabController::locate() {
    const auto path = QFileDialog::getOpenFileName(
        this, "Locate PDF", document_->path, "PDF files (*.pdf)");

    if (!path.isEmpty()) registry_.relocate(document_, path);
}
namespace {
QString outlinePath(QModelIndex index) {
    QJsonArray path;
    while (index.isValid()) {
        path.prepend(QJsonObject{{"row", index.row()},
                                 {"title", index.data().toString()}});
        index = index.parent();
    }
    return QString::fromUtf8(
        QJsonDocument(path).toJson(QJsonDocument::Compact));
}

QModelIndex findOutlinePath(QAbstractItemModel *model, const QString &text) {
    QModelIndex parent;
    if (!model) return {};

    auto json = QJsonDocument::fromJson(text.toUtf8());
    if (!json.isArray() || json.array().isEmpty()) return {};

    for (auto component : json.array()) {
        auto c = component.toObject();
        int row = c["row"].toInt(-1);
        auto next = model->index(row, 0, parent);
        if (!next.isValid() ||
            next.data().toString() != c["title"].toString()) {
            next = {};
            for (int i = 0; i < model->rowCount(parent); ++i) {
                auto candidate = model->index(i, 0, parent);
                if (candidate.data().toString() == c["title"].toString()) {
                    next = candidate;
                    break;
                }
            }
        }
        if (!next.isValid()) return {};

        parent = next;
    }
    return parent;
}
} // namespace

ReadingState TabController::captureReading() const {
    ReadingState result{captureState(), savedSidebar_};
    // Keep pending sidebar state intact until a missing document is recovered.
    if (!document_->outline) return result;
    if (sidebarExpansionDirty_) {
        expandedPaths_ = {};
        baselinePaths_ = {};
        auto visit = [&](auto &&self, QModelIndex parent) -> void {
            for (int i = 0; i < document_->outline->rowCount(parent); ++i) {
                auto index = document_->outline->index(i, 0, parent);
                const bool expanded =
                    tree_->isExpanded(filter_->mapFromSource(index));
                const bool baseline =
                    filtering_ &&
                    expansion_.contains(document_->outline->node(index)->id);
                if (expanded || baseline) {
                    const auto path = outlinePath(index);
                    if (expanded) expandedPaths_.append(path);
                    if (baseline) baselinePaths_.append(path);
                }
                self(self, index);
            }
        };
        visit(visit, {});
        sidebarExpansionDirty_ = false;
    }

    result.sidebar = {
        {"visible", sidebarVisible()},
        {"width", splitter_->sizes().value(0) > 0 ? splitter_->sizes()[0]
                                                  : sidebarWidth_},
        {"filter", search_->text()},
        {"expanded", expandedPaths_},
        {"baseline", filtering_ ? baselinePaths_ : expandedPaths_},
        {"selection", outlinePath(filter_->mapToSource(tree_->currentIndex()))},
        {"scroll", tree_->verticalScrollBar()->value()}};
    return result;
}
void TabController::restoreReading(const ReadingState &state) {
    restoreState(state.view);

    savedSidebar_ = state.sidebar;
    restoreSidebar();
}
void TabController::restoreSidebar() {
    if (savedSidebar_.isEmpty()) return;

    sidebarExpansionDirty_ = true;
    const auto s = savedSidebar_;
    sidebar_->setVisible(s["visible"].toBool(true));
    int width = sidebarWidth_ = std::clamp(s["width"].toInt(260), 160, 2000);
    splitter_->setSizes({width, std::max(200, this->width() - width)});

    if (!document_->outline) return;

    expansion_.clear();
    for (auto p : s["baseline"].toArray()) {
        auto index = findOutlinePath(document_->outline.get(), p.toString());
        if (auto *node = document_->outline->node(index))
            expansion_.insert(node->id);
    }

    filtering_ = !s["filter"].toString().isEmpty();
    search_->setText(s["filter"].toString());
    if (!filtering_) filterOutline({});

    tree_->collapseAll();
    for (auto p : s["expanded"].toArray()) {
        auto index = findOutlinePath(document_->outline.get(), p.toString());
        if (index.isValid())
            tree_->setExpanded(filter_->mapFromSource(index), true);
    }

    auto selected =
        findOutlinePath(document_->outline.get(), s["selection"].toString());
    if (selected.isValid())
        tree_->setCurrentIndex(filter_->mapFromSource(selected));

    QTimer::singleShot(0, this, [this, s] {
        tree_->verticalScrollBar()->setValue(std::max(0, s["scroll"].toInt()));
    });
    savedSidebar_ = {};
}
