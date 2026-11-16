#include "app/command_catalog.h"

#include <QHash>

QKeySequence defaultSettingsShortcut() {
#ifdef Q_OS_MACOS
    return QKeySequence(QKeySequence::Preferences);
#else
    const auto preferences = QKeySequence(QKeySequence::Preferences);
    return preferences.isEmpty() ? QKeySequence(Qt::CTRL | Qt::Key_Comma)
                                 : preferences;
#endif
}

namespace {
QVector<CommandSpec> buildCommandSpecs() {
    constexpr auto application = CommandScope::Application;
    constexpr auto window = CommandScope::Window;
    constexpr auto document = CommandScope::Document;
#ifdef Q_OS_MACOS
    const auto findNext = QKeySequence(QKeySequence::FindNext);
    const auto findPrevious = QKeySequence(QKeySequence::FindPrevious);
    const QString tabModifier = "Meta";
#else
    const auto findNext = QKeySequence("F3");
    const auto findPrevious = QKeySequence("Shift+F3");
    const QString tabModifier = "Ctrl";
#endif

    QVector<CommandSpec> specs{
        {"app.newWindow", "New Window", "Application", application,
         QKeySequence(QKeySequence::New)},
        {"app.open", "Open…", "Application", application,
         QKeySequence(QKeySequence::Open)},
        {"app.settings", "Settings…", "Application", application,
         defaultSettingsShortcut()},
        {"file.duplicateTab", "Duplicate Tab", "File", window,
         QKeySequence("Ctrl+Shift+D")},
        {"file.closeTab", "Close Tab", "File", window,
         QKeySequence(QKeySequence::Close)},
        {"file.closeWindow", "Close Window", "File", window,
         QKeySequence("Ctrl+Shift+W")},
        {"file.retryOpen", "Retry Opening PDF", "File", window, {}},
        {"edit.copy", "Copy", "Edit", window,
         QKeySequence(QKeySequence::Copy)},
        {"edit.find", "Find…", "Edit", window,
         QKeySequence(QKeySequence::Find)},
        {"edit.findNext", "Find Next", "Edit", window, findNext, {}},
        {"edit.findPrevious", "Find Previous", "Edit", window, findPrevious,
         {}},
        {"edit.filterContents", "Filter Contents", "Edit", window,
         QKeySequence("Ctrl+Alt+F")},
        {"window.nextTab", "Select Next Tab", "Window", window,
         QKeySequence("Ctrl+Shift+]"),
         {QKeySequence(tabModifier + "+Tab")}},
        {"window.previousTab", "Select Previous Tab", "Window", window,
         QKeySequence("Ctrl+Shift+["),
         {QKeySequence(tabModifier + "+Shift+Tab")}},
        {"view.browseTool", "Browse", "View", window, {}},
        {"view.selectTextTool", "Select Text", "View", window, {}},
        {"view.zoomIn", "Zoom In", "View", window,
         QKeySequence(QKeySequence::ZoomIn), {QKeySequence("Ctrl+=")}},
        {"view.zoomOut", "Zoom Out", "View", window,
         QKeySequence(QKeySequence::ZoomOut)},
        {"view.actualSize", "Actual Size", "View", window,
         QKeySequence("Ctrl+0")},
        {"view.fitWidth", "Fit Width", "View", window, {}},
        {"view.fitPage", "Fit Page", "View", window, {}},
        {"view.toggleContents", "Show Contents", "View", window,
         QKeySequence("Ctrl+Shift+L")},
        {"view.followReading", "Follow Reading in Contents", "View", window,
         QKeySequence("Ctrl+Shift+F")},
        {"view.invertColors", "Invert Colors", "View", window,
         QKeySequence("Ctrl+I")},
        {"view.colorsSystem", "Page Colors: Follow System", "View", window,
         {}},
        {"view.colorsNormal", "Page Colors: Normal", "View", window, {}},
        {"view.colorsInverted", "Page Colors: Inverted", "View", window, {}},
        {"go.back", "Back", "Go", window, QKeySequence("Ctrl+Alt+Left")},
        {"go.forward", "Forward", "Go", window,
         QKeySequence("Ctrl+Alt+Right")},
        {"go.previousPage", "Previous Page", "Go", window, {}},
        {"go.nextPage", "Next Page", "Go", window, {}},
        {"go.goToPage", "Go to Page…", "Go", window,
         QKeySequence("Ctrl+L")},
    };

    // Fixed keys stay in the catalog so the resolver can detect conflicts
    // against them, but they are not listed in Settings.
    specs.append(
        {"app.quit", "Quit", "Application", application,
         QKeySequence(QKeySequence::Quit), {}, std::nullopt, false});
    for (int i = 0; i < 9; ++i)
        specs.append({QString("window.selectTab%1").arg(i + 1),
                      QString("Select Tab %1").arg(i + 1),
                      "Window",
                      window,
                      QKeySequence(QString("Ctrl+%1").arg(i + 1)),
                      {},
                      std::nullopt,
                      false});

    // The scrolling entries come from the adapter-facing table so the
    // catalog defaults and the adapters cannot drift.
    for (const auto &info : documentCommandInfos())
        specs.append({info.id,
                      info.title,
                      "Page Scrolling",
                      document,
                      info.primary,
                      info.aliases,
                      info.command});

    return specs;
}
} // namespace

const QVector<CommandSpec> &commandSpecs() {
    static const auto specs = buildCommandSpecs();

    return specs;
}

const CommandSpec *commandSpec(const QString &id) {
    static const auto index = [] {
        QHash<QString, int> result;
        const auto &specs = commandSpecs();
        for (int i = 0; i < specs.size(); ++i)
            result.insert(specs[i].id, i);
        return result;
    }();

    const auto it = index.constFind(id);
    return it == index.cend() ? nullptr : &commandSpecs()[*it];
}
