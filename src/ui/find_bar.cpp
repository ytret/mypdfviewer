#include "find_bar.h"

#include <QCheckBox>
#include <QEvent>
#include <QHBoxLayout>
#include <QKeyEvent>
#include <QLabel>
#include <QLineEdit>
#include <QPushButton>
#include <QShortcut>

FindBar::FindBar(QWidget *parent)
    : QWidget(parent), query_(new QLineEdit(this)),
      matchCase_(new QCheckBox("Match case", this)),
      previous_(new QPushButton("Previous", this)),
      next_(new QPushButton("Next", this)), status_(new QLabel(this)),
      close_(new QPushButton("Close", this)) {
    setObjectName("findBar");
    auto *layout = new QHBoxLayout(this);
    layout->setContentsMargins(6, 4, 6, 4);
    layout->setSpacing(6);

    query_->setObjectName("findQuery");
    query_->setAccessibleName("Find text");
    query_->setPlaceholderText("Find in document");
    query_->setClearButtonEnabled(true);
    query_->installEventFilter(this);
    layout->addWidget(query_, 1);

    matchCase_->setObjectName("findMatchCase");
    matchCase_->setAccessibleName("Match case");
    layout->addWidget(matchCase_);

    previous_->setObjectName("findPrevious");
    previous_->setAccessibleName("Find previous match");
    layout->addWidget(previous_);
    next_->setObjectName("findNext");
    next_->setAccessibleName("Find next match");
    layout->addWidget(next_);

    status_->setObjectName("findStatus");
    status_->setAccessibleName("Find status");
    status_->setMinimumWidth(150);
    status_->setTextFormat(Qt::PlainText);
    layout->addWidget(status_);

    close_->setObjectName("findClose");
    close_->setAccessibleName("Close find bar");
    layout->addWidget(close_);

    setNavigationEnabled(false, false);

    connect(query_, &QLineEdit::textChanged, this, &FindBar::queryChanged);
    connect(matchCase_, &QCheckBox::toggled, this, &FindBar::matchCaseChanged);
    connect(previous_, &QPushButton::clicked, this,
            &FindBar::previousRequested);
    connect(next_, &QPushButton::clicked, this, &FindBar::nextRequested);
    connect(close_, &QPushButton::clicked, this, &FindBar::closeRequested);

    auto *escape = new QShortcut(QKeySequence(Qt::Key_Escape), this);
    escape->setContext(Qt::WidgetWithChildrenShortcut);
    connect(escape, &QShortcut::activated, this, &FindBar::closeRequested);
}

QString FindBar::query() const { return query_->text(); }

bool FindBar::matchCase() const { return matchCase_->isChecked(); }

QWidget *FindBar::queryWidget() const { return query_; }

void FindBar::focusQuery() {
    query_->setFocus();
    query_->selectAll();
}

void FindBar::setStatus(const QString &text) { status_->setText(text); }

void FindBar::setNavigationEnabled(bool previous, bool next) {
    previous_->setEnabled(previous);
    next_->setEnabled(next);
}

bool FindBar::eventFilter(QObject *watched, QEvent *event) {
    if (watched == query_ && event->type() == QEvent::KeyPress) {
        auto *key = static_cast<QKeyEvent *>(event);
        if (key->key() == Qt::Key_Escape) {
            emit closeRequested();
            return true;
        }
        if (key->key() == Qt::Key_Return || key->key() == Qt::Key_Enter) {
            if (key->modifiers().testFlag(Qt::ShiftModifier))
                emit previousRequested();
            else
                emit nextRequested();
            return true;
        }
    }
    return QWidget::eventFilter(watched, event);
}
