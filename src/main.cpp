#include "app/application_controller.h"
#include <QApplication>
#include <QCommandLineParser>

int main(int argc, char **argv) {
    QApplication app(argc, argv);
    QApplication::setApplicationName("My PDF Viewer");
    QApplication::setApplicationVersion(MYPDFVIEWER_VERSION);
    QApplication::setOrganizationName("ytret");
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
    controller.startPersistence(parser.value(stateDirectory));
    for (const auto &path : parser.positionalArguments())
        controller.openFile(path);
    if (controller.windows().isEmpty()) controller.createWindow();
    return app.exec();
}
