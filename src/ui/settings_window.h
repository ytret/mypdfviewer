#pragma once
#include <QWidget>

class ApplicationController;

class SettingsWindow final : public QWidget {
    Q_OBJECT
  public:
    explicit SettingsWindow(ApplicationController &application);
};
