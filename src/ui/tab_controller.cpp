#include "find_bar.h"
#include "navigation/outline_model.h"
#include "navigation/search_session.h"
#include "outline_tree.h"
#include "pdf_file_dialog.h"
#include "pdf_view.h"
#include "tab_controller.h"
#include <QApplication>
#include <QCheckBox>
#include <QFileInfo>
#include <QHBoxLayout>
#include <QHeaderView>
#include <QItemSelectionModel>
#include <QJsonArray>
#include <QJsonDocument>
#include <QKeyEvent>
#include <QLabel>
#include <QLineEdit>
#include <QMouseEvent>
#include <QPushButton>
#include <QScrollBar>
#include <QShortcut>
#include <QShowEvent>
#include <QSplitter>
#include <QStackedLayout>
#include <QStyleHints>
#include <QTimer>
#include <QTreeView>
#include <QVBoxLayout>
#include <algorithm>
#include <tuple>

TabController::TabController(DocumentHandle document,
                             DocumentRegistry &registry, TabId id,
                             bool highlightCurrentSection,
                             const QVector<DocumentKeyBinding> &documentKeys)
    : id_(id), document_(std::move(document)), registry_(registry),
      highlightCurrentSection_(highlightCurrentSection),
      documentKeys_(documentKeys) {
    findSession_ = new SearchSession(this);
    findTimer_.setSingleShot(true);
    findTimer_.setInterval(200);
    connect(&findTimer_, &QTimer::timeout, this,
            &TabController::startFindSearch);
    connect(findSession_, &SearchSession::changed, this, [this] {
        updateFindUi();
        emit changed();
    });
    connect(findSession_, &SearchSession::currentChanged, this,
            &TabController::showSearchResult);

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
    auto *headingLayout = new QHBoxLayout;
    headingLayout->addWidget(heading);
    headingLayout->addStretch();
    followReading_ = new QCheckBox("Follow reading", sidebar_);
    followReading_->setChecked(true);
    followReading_->setToolTip(
        "Automatically reveal and scroll to the current section while reading");
    headingLayout->addWidget(followReading_);
    sidebarLayout->addLayout(headingLayout);

    search_ = new QLineEdit(sidebar_);
    search_->setObjectName("outlineFilter");
    search_->setPlaceholderText("Filter contents");
    search_->setAccessibleName("Search table of contents");
    search_->setClearButtonEnabled(true);
    sidebarLayout->addWidget(search_);

    tree_ = createOutlineTree(sidebar_);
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
    filterTimer_.setSingleShot(true);
    filterTimer_.setInterval(150);
    connect(&filterTimer_, &QTimer::timeout, this,
            [this] { filterOutline(search_->text()); });
    connect(search_, &QLineEdit::textEdited, this, [this] {
        filterEditPending_ = true;
        filterTimer_.start();
    });
    connect(search_, &QLineEdit::textChanged, this,
            [this](const QString &text) {
                // QLineEdit reports a user edit through textEdited immediately
                // before textChanged. The timer already owns that update. Other
                // changes (restoring a tab, the clear button, Escape) are
                // one-off and apply without delay.
                if (filterEditPending_) {
                    filterEditPending_ = false;
                    return;
                }
                filterOutline(text);
            });
    connect(tree_, &QTreeView::clicked, this, [this] { activateOutline(); });
    connect(followReading_, &QCheckBox::toggled, this, [this](bool follow) {
        if (follow) updateOutline(true);
        emit changed();
    });

    auto *reader = new QWidget(splitter_);
    splitter_->handle(1)->installEventFilter(this);
    splitter_->setStretchFactor(1, 1);
    splitter_->setSizes({260, 840});

    readerLayout_ = new QVBoxLayout(reader);
    readerLayout_->setContentsMargins(0, 0, 0, 0);
    readerLayout_->setSpacing(0);
    auto *readerStack = new QWidget(reader);
    readerLayout_->addWidget(readerStack, 1);
    layout_ = new QStackedLayout(readerStack);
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
            else
                resetFindState();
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

#if QT_VERSION >= QT_VERSION_CHECK(6, 5, 0)
    connect(qApp->styleHints(), &QStyleHints::colorSchemeChanged, this,
            [this] { applyAppearance(); });
#else
    qApp->installEventFilter(this);
#endif

    connect(splitter_, &QSplitter::splitterMoved, this, [this] {
        if (splitter_->sizes().value(0) > 0)
            sidebarWidth_ = splitter_->sizes()[0];
        emit changed();
    });

    const auto outlineChanged = [this] {
        sidebarExpansionDirty_ = true;
        invalidateOutlineWidth();
        // Bulk expansion/collapse emits one signal per row. Refreshing the
        // native window controls and document title for every row can cost
        // much more than changing the tree itself. Keep persistence dirty
        // immediately, but notify the window once after the operation settles.
        if (outlineChangeQueued_) return;
        outlineChangeQueued_ = true;
        QTimer::singleShot(0, this, [this] {
            outlineChangeQueued_ = false;
            // Expansion changes which ancestor is visible. Keep the highlight
            // on the deepest visible row once bulk changes settle.
            updateOutline();
            emit changed();
        });
    };
    connect(tree_, &QTreeView::expanded, this, outlineChanged);
    connect(tree_, &QTreeView::collapsed, this, outlineChanged);
    connect(tree_->verticalScrollBar(), &QScrollBar::valueChanged, this,
            [this] { emit changed(); });

    bindDocument();
}

void TabController::bindDocument() {
    if (document_->revision) {
        if (!view_) {
            view_ = createPdfView().release();
            view_->setDocumentKeyBindings(documentKeys_);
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
            connect(view_, &PdfView::searchResultsAdded, findSession_,
                    &SearchSession::addResults);
            connect(view_, &PdfView::searchFinished, findSession_,
                    &SearchSession::finish);
            connect(view_, &PdfView::searchFailed, findSession_,
                    &SearchSession::fail);
            findEscape_ = new QShortcut(QKeySequence(Qt::Key_Escape), view_);
            findEscape_->setContext(Qt::WidgetWithChildrenShortcut);
            findEscape_->setEnabled(false);
            connect(findEscape_, &QShortcut::activated, this, [this] {
                if (findVisible()) closeFind();
            });
        }

        if (view_->revision() != document_->revision) {
            if (view_->revision()) state_ = view_->captureState();
            if (view_->attachRevision(document_->revision, attachError_)) {
                resetFindState();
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

    findSession_->markAutoJumpComplete();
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
        findSession_->markAutoJumpComplete();
        state->appearance = current.appearance;
        restoreState(*state);
    }
    emit changed();
}
void TabController::forward() {
    if (!isLoaded()) return;

    const auto current = captureState();
    if (auto state = history_.forward(current)) {
        findSession_->markAutoJumpComplete();
        state->appearance = current.appearance;
        restoreState(*state);
    }
    emit changed();
}

bool TabController::eventFilter(QObject *watched, QEvent *event) {
#if QT_VERSION < QT_VERSION_CHECK(6, 5, 0)
    if (watched == qApp && event->type() == QEvent::ApplicationPaletteChange)
        applyAppearance();
#endif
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
            flushOutlineFilter();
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

void TabController::setAppearance(AppearanceMode mode) {
    state_.appearance = mode;
    if (view_) view_->setAppearanceMode(mode);

    applyAppearance();
    emit changed();
}
void TabController::applyAppearance() {
    if (!isLoaded()) return;

    const auto mode = captureState().appearance;
#if QT_VERSION >= QT_VERSION_CHECK(6, 5, 0)
    const bool dark =
        qApp->styleHints()->colorScheme() == Qt::ColorScheme::Dark;
#else
    const auto palette = qApp->palette();
    const bool dark = palette.color(QPalette::Window).lightness() <
                      palette.color(QPalette::WindowText).lightness();
#endif
    view_->setInverted(mode == AppearanceMode::Inverted ||
                       (mode == AppearanceMode::FollowSystem && dark));
}
void TabController::locate() {
    const auto path =
        pdf_dialogs::choosePdf(this, "Locate PDF", document_->path);

    if (!path.isEmpty()) registry_.relocate(document_, path);
}
