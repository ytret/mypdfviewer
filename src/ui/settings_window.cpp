#include "app/application_controller.h"
#include "settings_window.h"
#include <QCheckBox>
#include <QComboBox>
#include <QFormLayout>
#include <QLabel>
#include <QPushButton>
#include <QShortcut>
#include <QSignalBlocker>
#include <QSpinBox>
#include <QVBoxLayout>

SettingsWindow::SettingsWindow(ApplicationController &application) {
    setWindowTitle("Settings");
#ifdef Q_OS_MACOS
    // Preferences is an auxiliary panel: taking keyboard focus must not
    // replace the reader's native application menu.
    setWindowFlag(Qt::Tool);
#endif
    auto *closeShortcut = new QShortcut(QKeySequence::Close, this);
    connect(closeShortcut, &QShortcut::activated, this, &QWidget::close);
    auto *layout = new QVBoxLayout(this);
    layout->setContentsMargins(24, 24, 24, 24);
    layout->setSpacing(0);
    auto heading = [&](const QString &text) {
        auto *label = new QLabel(text, this);
        auto font = label->font();
        font.setBold(true);
        label->setFont(font);
        layout->addWidget(label);
    };
    auto helper = [&](const QString &text) {
        auto *label = new QLabel(text, this);
        label->setWordWrap(true);
        layout->addSpacing(4);
        layout->addWidget(label);
    };
    auto check = [&](const QString &text, const char *name) {
        auto *box = new QCheckBox(text, this);
        box->setObjectName(name);
        layout->addWidget(box);
        return box;
    };
    heading("Startup");
    layout->addSpacing(12);
    auto *reopen = check("Reopen windows and tabs at startup", "reopenSession");
    helper("Restore the previous session when the app launches.");
    layout->addSpacing(16);
    auto *restore =
        check("Restore previous reading state", "restoreReadingState");
    helper("Restore page, zoom, page colors, and Contents state. When off, "
           "reopened documents start at page 1 using the defaults below.");
    layout->addSpacing(24);
    heading("New Documents");
    helper("Used when no previous reading state is restored.");
    layout->addSpacing(16);
    auto *form = new QFormLayout;
    form->setVerticalSpacing(14);
    form->setFieldGrowthPolicy(QFormLayout::AllNonFixedFieldsGrow);
    auto *zoom = new QComboBox(this);
    zoom->setObjectName("zoom");
    zoom->addItems({"Fit width", "Fit page", "Custom"});
    form->addRow("&Zoom", zoom);
    auto *percent = new QSpinBox(this);
    percent->setObjectName("customZoomPercent");
    percent->setRange(10, 1000);
    percent->setSuffix("%");
    form->addRow("Custom zoom &percentage", percent);
    auto *colors = new QComboBox(this);
    colors->setObjectName("pageColors");
    colors->addItems({"Follow System", "Normal", "Inverted"});
    form->addRow("Page &colors", colors);
    layout->addLayout(form);
    helper("Follow System inverts PDF pages in dark appearance.");
    layout->addSpacing(24);
    heading("Contents");
    helper("Show Contents and Follow reading configure new documents. The "
           "highlight preference applies to every tab.");
    layout->addSpacing(16);
    auto *contents = check("Show Contents", "showContents");
    layout->addSpacing(16);
    auto *follow = check("Follow reading in Contents", "followReading");
    helper("Reveal and scroll to the current section automatically. Each tab "
           "remembers this setting.");
    layout->addSpacing(16);
    auto *highlight =
        check("Highlight the current section", "highlightReading");
    helper("Always select the section at the reading position, even when "
           "Follow reading is off. Turning this off leaves the Contents "
           "selection under your control.");
    layout->addSpacing(24);
    layout->addStretch();
    auto *errorRow = new QHBoxLayout;
    auto *error = new QLabel(this);
    error->setObjectName("settingsError");
    error->setWordWrap(true);
    error->setTextFormat(Qt::PlainText);
    error->setTextInteractionFlags(Qt::TextSelectableByMouse);
    auto *retry = new QPushButton("Retry", this);
    retry->setObjectName("retrySettings");
    errorRow->addWidget(error, 1);
    errorRow->addWidget(retry);
    layout->addLayout(errorRow);
    layout->addSpacing(12);
    auto *footer = new QHBoxLayout;
    footer->addWidget(new QLabel("Changes save automatically.", this));
    footer->addStretch();
    auto *close = new QPushButton("Close", this);
    connect(close, &QPushButton::clicked, this, &QWidget::close);
    footer->addWidget(close);
    layout->addLayout(footer);

    auto refresh = [=, this, &application] {
        const auto &s = application.settings();
        const QSignalBlocker b1(reopen), b2(restore), b3(zoom), b4(percent),
            b5(colors), b6(contents), b7(follow), b8(highlight);
        reopen->setChecked(s.reopenSession);
        restore->setChecked(s.restoreReadingState);
        zoom->setCurrentIndex(int(s.zoom));
        percent->setValue(s.customZoomPercent);
        form->setRowVisible(percent, s.zoom == ZoomMode::Manual);
        colors->setCurrentIndex(int(s.pageColors));
        contents->setChecked(s.showContents);
        follow->setChecked(s.followReading);
        highlight->setChecked(s.highlightReading);
        error->setText(application.settingsWarning());
        error->setVisible(!error->text().isEmpty());
        retry->setVisible(!error->text().isEmpty() &&
                          application.canSaveSettings());
        layout->invalidate();
        // Wrapped helper and error text must fit at the current window width.
        resize(width(),
               std::max(height(), layout->totalHeightForWidth(width())));
    };
    auto update = [=, &application] {
        AppSettings s;
        s.reopenSession = reopen->isChecked();
        s.restoreReadingState = restore->isChecked();
        s.zoom = ZoomMode(zoom->currentIndex());
        s.customZoomPercent = percent->value();
        s.pageColors = AppearanceMode(colors->currentIndex());
        s.showContents = contents->isChecked();
        s.followReading = follow->isChecked();
        s.highlightReading = highlight->isChecked();
        application.updateSettings(s);
    };
    for (auto *box : {reopen, restore, contents, follow, highlight})
        connect(box, &QCheckBox::toggled, this, update);
    connect(zoom, &QComboBox::currentIndexChanged, this, update);
    connect(colors, &QComboBox::currentIndexChanged, this, update);
    connect(percent, &QSpinBox::valueChanged, this, update);
    connect(retry, &QPushButton::clicked, &application,
            &ApplicationController::saveSettings);
    connect(&application, &ApplicationController::settingsChanged, this,
            refresh);
    refresh();
    const int width = std::max(520, minimumSizeHint().width());
    resize(width, std::max(420, layout->totalHeightForWidth(width)));
}
