#include "adapter_test.h"
#include "test_display.h"

#include <QApplication>
#include <QTest>

#include <cstdio>
#include <vector>

int main(int argc, char **argv) {
    // Keep every Qt Test argument intact, but remove the harness-only listing
    // switch before QApplication or QTest sees it.
    std::vector<char *> arguments;
    bool listScreens = false;
    for (int index = 0; index < argc; ++index) {
        if (qstrcmp(argv[index], "--list-test-screens") == 0) {
            listScreens = true;
            continue;
        }
        arguments.push_back(argv[index]);
    }
    arguments.push_back(nullptr);
    int argumentCount = int(arguments.size()) - 1;
    QApplication application(argumentCount, arguments.data());
    QCoreApplication::setApplicationName(QStringLiteral("adapter_test"));

    QString error;
    if (listScreens) {
        if (!adapter_test::listTestScreens(&error)) {
            std::fprintf(stderr, "%s\n", qPrintable(error));
            return 2;
        }
        return 0;
    }

    if (!adapter_test::initializeTestDisplay(&error)) {
        std::fprintf(stderr, "Test display error: %s\n", qPrintable(error));
        return 2;
    }
    qInfo().noquote() << "Selected test display:"
                      << adapter_test::testDisplayDescription();

    AdapterTest suite;
    return QTest::qExec(&suite, argumentCount, arguments.data());
}
