#include "main_window.h"

#include <QApplication>
#include <QCommandLineParser>
#include <QFileOpenEvent>
#include <QTimer>

class Application : public QApplication {
  public:
    using QApplication::QApplication;
    MainWindow *window = nullptr;

  protected:
    bool event(QEvent *event) override {
        if (event->type() == QEvent::FileOpen && window) {
            window->openFile(static_cast<QFileOpenEvent *>(event)->file());
            window->show();
            window->raise();
            window->activateWindow();
            return true;
        }
        return QApplication::event(event);
    }
};

int main(int argc, char **argv) {
    Application app(argc, argv);
    QApplication::setApplicationName("My PDF Viewer");
    QApplication::setApplicationVersion("0.1.0");
    QApplication::setOrganizationName("ytret");
    QCommandLineParser parser;
    parser.setApplicationDescription("Read-only PDFKit rendering experiment");
    parser.addHelpOption();
    parser.addVersionOption();
    parser.addPositionalArgument("file", "PDF to open", "[file.pdf]");
    parser.process(app);
    if (parser.positionalArguments().size() > 1) parser.showHelp(1);

    MainWindow window;
    app.window = &window;
    window.show();
    if (!parser.positionalArguments().isEmpty()) {
        const auto path = parser.positionalArguments().first();
        QTimer::singleShot(0, &window,
                           [&window, path] { window.openFile(path); });
    }
    const int result = app.exec();
    app.window = nullptr;
    return result;
}
