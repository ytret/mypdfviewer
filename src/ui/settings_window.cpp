#include "app/application_controller.h"
#include "app/command_catalog.h"
#include "key_binding_editor.h"
#include "settings_window.h"
#include <QCheckBox>
#include <QComboBox>
#include <QFormLayout>
#include <QHBoxLayout>
#include <QLabel>
#include <QPushButton>
#include <QShortcut>
#include <QSignalBlocker>
#include <QSpinBox>
#include <QTabWidget>
#include <QVBoxLayout>
#include <algorithm>

SettingsWindow::SettingsWindow(ApplicationController &application) {
    setWindowTitle("Settings");
#ifdef Q_OS_MACOS
    // Preferences is an auxiliary panel: taking keyboard focus must not
    // replace the reader's native application menu.
    setWindowFlag(Qt::Tool);
#endif
    auto *closeShortcut = new QShortcut(QKeySequence::Close, this);
    connect(closeShortcut, &QShortcut::activated, this, &QWidget::close);

    auto *outer = new QVBoxLayout(this);
    outer->setContentsMargins(24, 24, 24, 24);
    outer->setSpacing(12);
    auto *tabs = new QTabWidget(this);
    tabs->setObjectName("settingsTabs");
    tabs->setDocumentMode(true);
    outer->addWidget(tabs, 1);

    auto *generalPage = new QWidget(tabs);
    auto *layout = new QVBoxLayout(generalPage);
    layout->setContentsMargins(12, 12, 12, 12);
    layout->setSpacing(0);
    auto heading = [&](const QString &text) {
        auto *label = new QLabel(text, generalPage);
        auto font = label->font();
        font.setBold(true);
        label->setFont(font);
        layout->addWidget(label);
    };
    auto helper = [&](const QString &text) {
        auto *label = new QLabel(text, generalPage);
        label->setWordWrap(true);
        layout->addSpacing(4);
        layout->addWidget(label);
    };
    auto check = [&](const QString &text, const char *name) {
        auto *box = new QCheckBox(text, generalPage);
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
    auto *zoom = new QComboBox(generalPage);
    zoom->setObjectName("zoom");
    zoom->addItems({"Fit width", "Fit page", "Custom"});
    form->addRow("&Zoom", zoom);
    auto *percent = new QSpinBox(generalPage);
    percent->setObjectName("customZoomPercent");
    percent->setRange(10, 1000);
    percent->setSuffix("%");
    form->addRow("Custom zoom &percentage", percent);
    auto *colors = new QComboBox(generalPage);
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
    layout->addStretch();
    tabs->addTab(generalPage, "General");

    auto *shortcuts = new KeyBindingEditor(tabs);
    shortcuts->setObjectName("shortcutsPage");
    tabs->addTab(shortcuts, "Shortcuts");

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
    outer->addLayout(errorRow);
    auto *footer = new QHBoxLayout;
    footer->addWidget(new QLabel("Changes save automatically.", this));
    footer->addStretch();
    auto *close = new QPushButton("Close", this);
    connect(close, &QPushButton::clicked, this, &QWidget::close);
    footer->addWidget(close);
    outer->addLayout(footer);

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

        shortcuts->setBindings(application.keyBindings(),
                               application.keyBindingWarnings());

        layout->invalidate();
        if (tabs->currentWidget() != generalPage) return;

        // Wrapped helper and error text must fit at the current window width.
        const int available = std::max(360, width() - 96);
        const int chrome =
            48 + 2 * 12 + 3 * 12 + tabs->tabBar()->sizeHint().height() + 8 +
            (error->isVisible() ? error->heightForWidth(available - 90) : 0) +
            footer->sizeHint().height() + 12;
        resize(width(),
               std::max({height(), 420,
                         layout->totalHeightForWidth(available) + chrome}));
    };
    auto update = [=, &application] {
        // Start from the current settings so shortcut overrides survive a
        // general preference change.
        AppSettings s = application.settings();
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

    auto title = [](const QString &id) {
        const auto *spec = commandSpec(id);
        return spec ? spec->title : id;
    };
    connect(shortcuts, &KeyBindingEditor::bindingEdited, this,
            [&application, shortcuts](const QString &id,
                                      const QKeySequence &sequence) {
                const auto validation =
                    application.keyBindingValidation(id, sequence);
                if (validation.check != BindingCheck::Accepted) {
                    shortcuts->showValidation(id, validation);
                    return;
                }
                if (!application.setKeyBinding(id, sequence)) return;
                shortcuts->setStatus(validation.status);
            });
    connect(
        shortcuts, &KeyBindingEditor::bindingCleared, this,
        [&application, shortcuts](const QString &id) {
            if (!application.clearKeyBinding(id)) return;
            shortcuts->setStatus(
                application.keyBindingValidation(id, QKeySequence()).status);
        });
    connect(shortcuts, &KeyBindingEditor::resetRequested, this,
            [&application, shortcuts, title](const QString &id) {
                if (!application.resetKeyBinding(id)) return;
                shortcuts->setStatus(
                    QString("\"%1\" was reset to its default.").arg(title(id)));
            });
    connect(shortcuts, &KeyBindingEditor::resetAllRequested, this,
            [&application, shortcuts] {
                if (!application.resetAllKeyBindings()) return;
                shortcuts->setStatus("All shortcuts were reset.");
            });

    refresh();
    const int width = std::max(560, minimumSizeHint().width());
    resize(width, 420);
    refresh();
}
