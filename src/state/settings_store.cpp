#include "settings_store.h"
#include <QDir>
#include <QFile>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonValue>
#include <QSaveFile>
#include <cmath>

SettingsStore::SettingsStore(QString directory)
    : directory_(std::move(directory)) {}

QString SettingsStore::path() const {
    return QDir(directory_).filePath("settings-v1.json");
}

namespace {
QJsonObject bindingsJson(const QMap<QString, QKeySequence> &bindings) {
    QJsonObject object;
    for (auto it = bindings.constBegin(); it != bindings.constEnd(); ++it)
        object.insert(it.key(),
                      it.value().toString(QKeySequence::PortableText));
    return object;
}
} // namespace

QByteArray SettingsStore::encode(const AppSettings &s) {
    return QJsonDocument(
               QJsonObject{{"schema", 1},
                           {"reopenSession", s.reopenSession},
                           {"restoreReadingState", s.restoreReadingState},
                           {"zoom", int(s.zoom)},
                           {"customZoomPercent", s.customZoomPercent},
                           {"pageColors", int(s.pageColors)},
                           {"showContents", s.showContents},
                           {"followReading", s.followReading},
                           {"highlightReading", s.highlightReading},
                           {"keyBindings", bindingsJson(s.keyBindings)}})
        .toJson();
}

std::optional<AppSettings> SettingsStore::decode(const QByteArray &bytes,
                                                 QString &error) {
    error = "Unreadable or unsupported settings. The original file has been "
            "preserved; automatic saving is disabled for this run.";
    const auto json = QJsonDocument::fromJson(bytes);
    if (!json.isObject()) return {};
    const auto o = json.object();
    auto integer = [&](const char *key, int low, int high) {
        const auto v = o[key];
        const double n = v.toDouble(-1);
        return v.isDouble() && std::isfinite(n) && n >= low && n <= high &&
               std::floor(n) == n;
    };
    if (!integer("schema", 1, 1) || !integer("zoom", 0, 2) ||
        !integer("pageColors", 0, 2) || !integer("customZoomPercent", 10, 1000))
        return {};
    for (auto key : {"reopenSession", "restoreReadingState", "showContents",
                     "followReading"})
        if (!o[key].isBool()) return {};
    // Added after schema 1 shipped. Absent means the original behavior: the
    // current section was always selected while following the reading
    // position, so highlight it by default.
    if (o.contains("highlightReading") && !o["highlightReading"].isBool())
        return {};
    AppSettings s;
    s.reopenSession = o["reopenSession"].toBool();
    s.restoreReadingState = o["restoreReadingState"].toBool();
    s.zoom = ZoomMode(o["zoom"].toInt());
    s.customZoomPercent = o["customZoomPercent"].toInt();
    s.pageColors = AppearanceMode(o["pageColors"].toInt());
    s.showContents = o["showContents"].toBool();
    s.followReading = o["followReading"].toBool();
    s.highlightReading =
        o.contains("highlightReading") ? o["highlightReading"].toBool() : true;
    // Added after schema 1 shipped; absent means no customizations.
    if (o.contains("keyBindings")) {
        const auto value = o["keyBindings"];
        if (!value.isObject()) return {};
        const auto bindings = value.toObject();
        for (auto it = bindings.constBegin(); it != bindings.constEnd(); ++it) {
            if (!it.value().isString()) return {};
            const auto sequence = QKeySequence::fromString(
                it.value().toString(), QKeySequence::PortableText);
            // Reject truncated chords and unparseable text instead of
            // silently binding something else.
            if (!it.value().toString().isEmpty() &&
                (sequence.isEmpty() || sequence.count() != 1 ||
                 sequence[0].key() == Qt::Key_unknown))
                return {};
            s.keyBindings.insert(it.key(), sequence);
        }
    }
    error.clear();
    return s;
}

AppSettings SettingsStore::read(QString &warning) {
    warning.clear();
    QFile file(path());
    if (!file.exists()) return {};
    if (!file.open(QIODevice::ReadOnly)) {
        writable_ = false;
        warning = "Cannot read settings; saving is disabled for this run: " +
                  file.errorString();
        return {};
    }
    auto settings = decode(file.readAll(), warning);
    if (!settings) writable_ = false;
    return settings.value_or(AppSettings{});
}

bool SettingsStore::write(const AppSettings &settings, QString &error) {
    error.clear();
    if (!writable_) {
        error = "Settings file is preserved; saving is disabled for this run.";
        return false;
    }
    if (!QDir().mkpath(directory_)) {
        error = "Cannot create settings directory.";
        return false;
    }
    QSaveFile file(path());
    file.setDirectWriteFallback(false);
    if (!file.open(QIODevice::WriteOnly)) {
        error = file.errorString();
        return false;
    }
    const auto bytes = encode(settings);
    if (file.write(bytes) != bytes.size() || !file.commit()) {
        error = file.errorString();
        return false;
    }
    return true;
}
