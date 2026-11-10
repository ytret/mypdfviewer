#include "app/application_controller.h"
#include <QApplication>
#include <QCommandLineParser>

int main(int argc, char **argv) {
    QApplication app(argc, argv);
    QApplication::setApplicationName("My PDF Viewer");
    QApplication::setApplicationVersion("0.1.0");
    QApplication::setOrganizationName("ytret");
    ApplicationController controller;
    QCommandLineParser parser;
    parser.setApplicationDescription("Read-only tabbed PDF viewer");
    parser.addHelpOption();
    parser.addVersionOption();
    parser.addPositionalArgument("files", "PDFs to open", "[files…]");
    parser.process(app);
    controller.startPersistence();
    for (const auto &path : parser.positionalArguments())
        controller.openFile(path);
    if (controller.windows().isEmpty()) controller.createWindow();
    return app.exec();
}
