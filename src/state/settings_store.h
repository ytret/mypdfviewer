#pragma once

#include "app_settings.h"

class SettingsStore final {
  public:
    explicit SettingsStore(QString directory);
    AppSettings read(QString &warning);
    bool write(const AppSettings &settings, QString &error);
    QString path() const;
    bool writable() const { return writable_; }
    static QByteArray encode(const AppSettings &settings);
    static std::optional<AppSettings> decode(const QByteArray &bytes,
                                             QString &error);

  private:
    QString directory_;
    bool writable_ = true;
};
