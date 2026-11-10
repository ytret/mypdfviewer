#include "pdf_view.h"
#include "tab_controller.h"
#include <QFileInfo>
#include <QLabel>
#include <QPushButton>
#include <QStackedLayout>
#include <QVBoxLayout>

TabController::TabController(DocumentHandle document,
                             DocumentRegistry &registry, TabId id)
    : id_(id), document_(std::move(document)), registry_(registry) {
    layout_ = new QStackedLayout(this);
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
            connect(view_, &PdfView::stateChanged, this,
                    &TabController::changed);
            connect(view_, &PdfView::navigationRequested, this,
                    [this](Destination destination,
                           Qt::KeyboardModifiers modifiers) {
                        if (modifiers.testFlag(Qt::ControlModifier))
                            emit destinationTabRequested(destination);
                        else
                            view_->navigate(destination);
                    });
        }
        if (view_->revision() != document_->revision) {
            if (view_->revision()) state_ = view_->captureState();
            if (view_->attachRevision(document_->revision, attachError_)) {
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
