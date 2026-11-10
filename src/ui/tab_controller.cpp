#include "navigation/outline_model.h"
#include "pdf_view.h"
#include "tab_controller.h"
#include <QApplication>
#include <QFileInfo>
#include <QKeyEvent>
#include <QLabel>
#include <QLineEdit>
#include <QPushButton>
#include <QScrollBar>
#include <QSplitter>
#include <QStackedLayout>
#include <QTimer>
#include <QTreeView>
#include <QVBoxLayout>

TabController::TabController(DocumentHandle document,
                             DocumentRegistry &registry, TabId id)
    : id_(id), document_(std::move(document)), registry_(registry) {
    auto *outer = new QVBoxLayout(this);
    outer->setContentsMargins(0, 0, 0, 0);
    splitter_ = new QSplitter(this);
    outer->addWidget(splitter_);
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
    tree_ = new QTreeView(sidebar_);
    tree_->setHeaderHidden(true);
    tree_->setEditTriggers(QAbstractItemView::NoEditTriggers);
    tree_->setUniformRowHeights(true);
    tree_->setAccessibleName("Table of contents");
    filter_ = new OutlineFilter(this);
    tree_->setModel(filter_);
    sidebarLayout->addWidget(tree_);
    outlineEmpty_ = new QLabel(sidebar_);
    outlineEmpty_->setWordWrap(true);
    sidebarLayout->addWidget(outlineEmpty_);
    search_->installEventFilter(this);
    tree_->installEventFilter(this);
    connect(search_, &QLineEdit::textChanged, this,
            &TabController::filterOutline);
    connect(tree_, &QTreeView::clicked, this, [this] { activateOutline(); });
    auto *reader = new QWidget(splitter_);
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
    failureLayout->addStretch();
    layout_->addWidget(failure_);
    connect(retry, &QPushButton::clicked, this, &TabController::retry);
    connect(&registry_, &DocumentRegistry::documentChanged, this,
            [this](DocumentRecord *record) {
                if (record == document_.get()) bindDocument();
            });
    bindDocument();
}

void TabController::bindDocument() {
    if (document_->revision) {
        if (!view_) {
            view_ = createPdfView().release();
            layout_->addWidget(view_);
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
                view_->setInverted(state_.appearance ==
                                   AppearanceMode::Inverted);
            }
        }
    }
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
        view_->setInverted(state.appearance == AppearanceMode::Inverted);
    }
}
void TabController::retry() {
    if (!document_->revision)
        registry_.load(document_);
    else
        bindDocument();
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
}
void TabController::toggleSidebar() { sidebar_->setVisible(!sidebarVisible()); }
bool TabController::sidebarVisible() const { return !sidebar_->isHidden(); }
void TabController::activateOutline() {
    auto *model = document_->outline.get();
    auto *node = model
                     ? model->node(filter_->mapToSource(tree_->currentIndex()))
                     : nullptr;
    if (node && node->destination)
        navigate(*node->destination, QApplication::keyboardModifiers());
}
void TabController::filterOutline(const QString &text) {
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
    const bool hasOutline =
        document_->outline && document_->outline->rowCount() > 0;
    outlineEmpty_->setText(hasOutline ? "No matching contents"
                                      : "This PDF has no table of contents");
    outlineEmpty_->setVisible(!filter_->rowCount());
    tree_->setVisible(filter_->rowCount() > 0);
}
void TabController::updateOutline() {
    if (!isLoaded() || filtering_ || !document_->outline) return;
    // Selecting without scrollTo preserves the reader's expansion and scroll.
    tree_->selectionModel()->setCurrentIndex(
        filter_->mapFromSource(
            document_->outline->section(captureState().anchor)),
        QItemSelectionModel::ClearAndSelect | QItemSelectionModel::Rows);
}
bool TabController::eventFilter(QObject *watched, QEvent *event) {
    if (event->type() == QEvent::KeyPress) {
        auto *key = static_cast<QKeyEvent *>(event);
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
