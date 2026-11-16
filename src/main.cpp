#include "app/application_controller.h"
#include <QApplication>
#include <QCommandLineParser>
#include <QIcon>
#include <QStringList>
#include <QTimer>

int main(int argc, char **argv) {
    QApplication app(argc, argv);

    QApplication::setApplicationName("My PDF Viewer");
    QApplication::setApplicationVersion(MYPDFVIEWER_VERSION);
    QApplication::setOrganizationName("ytret");
#ifdef Q_OS_LINUX
    QApplication::setDesktopFileName("dev.ytret.mypdfviewer");
#endif
    // Set the Dock icon even when launching the bundle executable directly.
    QApplication::setWindowIcon(QIcon(":/app-icon-256.png"));

    ApplicationController controller;
    QCommandLineParser parser;
    parser.setApplicationDescription("Read-only tabbed PDF viewer");
    parser.addHelpOption();
    parser.addVersionOption();

    QCommandLineOption stateDirectory(
        "state-dir", "Use a separate directory for reading state.",
        "directory");
    parser.addOption(stateDirectory);
    parser.addPositionalArgument("files", "PDFs to open", "[files…]");
    parser.process(app);

    // Let Qt finish launching before the first window is ordered front. Qt
    // asks AppKit to activate the application during launch; a window shown
    // from main() can leave the app frontmost without becoming active when the
    // pointer moves during startup. The application then has no key window:
    // the fallback menu bar stays installed and the reader window looks
    // inactive. Starting from the event loop lets activation land first, and
    // the window becomes key when it is shown.
    const QString stateDir = parser.value(stateDirectory);
    const QStringList files = parser.positionalArguments();
    QTimer::singleShot(0, &controller, [&controller, stateDir, files] {
        controller.startPersistence(stateDir);
        for (const auto &path : files)
            controller.openFile(path);
        if (controller.windows().isEmpty()) controller.createWindow();
    });

    return app.exec();
}
