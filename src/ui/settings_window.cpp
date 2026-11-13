#include "app/application_controller.h"
#include "settings_window.h"
#include <QCheckBox>
#include <QComboBox>
#include <QFormLayout>
#include <QLabel>
#include <QPushButton>
#include <QSignalBlocker>
#include <QSpinBox>
#include <QVBoxLayout>

SettingsWindow::SettingsWindow(ApplicationController &application) {
    setWindowTitle("Settings");
    auto *layout = new QVBoxLayout(this);
    layout->setContentsMargins(24, 24, 24, 24);
    layout->setSpacing(6);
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
        layout->addWidget(label);
    };
    auto check = [&](const QString &text, const char *name) {
        auto *box = new QCheckBox(text, this);
        box->setObjectName(name);
        layout->addWidget(box);
        return box;
    };
    heading("Startup");
    auto *reopen = check("Reopen windows and tabs at startup", "reopenSession");
    helper("Restore the previous session when the app launches.");
    auto *restore =
        check("Restore previous reading state", "restoreReadingState");
    helper("Restore page, zoom, page colors, and Contents state. When off, "
           "reopened documents start at page 1 using the defaults below.");
    layout->addSpacing(8);
    heading("New Documents");
    helper("Used when no previous reading state is restored.");
    auto *form = new QFormLayout;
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
    auto *colorHelp =
        new QLabel("Follow System inverts PDF pages in dark appearance.", this);
    colorHelp->setWordWrap(true);
    form->addRow(colorHelp);
    layout->addLayout(form);
    auto *contents = check("Show Contents", "showContents");
    auto *follow = check("Follow reading in Contents", "followReading");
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
            b5(colors), b6(contents), b7(follow);
        reopen->setChecked(s.reopenSession);
        restore->setChecked(s.restoreReadingState);
        zoom->setCurrentIndex(int(s.zoom));
        percent->setValue(s.customZoomPercent);
        form->setRowVisible(percent, s.zoom == ZoomMode::Manual);
        colors->setCurrentIndex(int(s.pageColors));
        contents->setChecked(s.showContents);
        follow->setChecked(s.followReading);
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
        application.updateSettings(s);
    };
    for (auto *box : {reopen, restore, contents, follow})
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
