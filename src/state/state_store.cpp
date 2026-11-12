#include "state_store.h"
#include <QDir>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QSaveFile>
#include <QSet>
#include <cmath>
#include <limits>

namespace {
QString uuid(QUuid id) { return id.toString(QUuid::WithoutBraces); }

QJsonObject reading(const ReadingState &s) {
    return {{"page", s.view.anchor.page},
            {"x", s.view.anchor.position.x()},
            {"y", s.view.anchor.position.y()},
            {"zoom", int(s.view.zoom.mode)},
            {"factor", s.view.zoom.factor},
            {"appearance", int(s.view.appearance)},
            {"sidebar", s.sidebar}};
}

bool integer(QJsonValue v, int min, int max) {
    return v.isDouble() && std::isfinite(v.toDouble()) && v.toDouble() >= min &&
           v.toDouble() <= max && std::floor(v.toDouble()) == v.toDouble();
}

bool parseReading(QJsonValue value, ReadingState &s) {
    if (!value.isObject()) return false;

    auto o = value.toObject();
    if (!integer(o["page"], 0, std::numeric_limits<int>::max()) ||
        !integer(o["zoom"], 0, 2) || !integer(o["appearance"], 0, 2) ||
        !o["x"].isDouble() || !o["y"].isDouble() || !o["factor"].isDouble() ||
        !std::isfinite(o["x"].toDouble()) ||
        !std::isfinite(o["y"].toDouble()) || o["factor"].toDouble() < 0.1 ||
        o["factor"].toDouble() > 10 || !o["sidebar"].isObject())
        return false;

    s.view = {{o["page"].toInt(), {o["x"].toDouble(), o["y"].toDouble()}},
              {ZoomMode(o["zoom"].toInt()), o["factor"].toDouble()},
              AppearanceMode(o["appearance"].toInt())};
    s.sidebar = o["sidebar"].toObject();

    return true;
}

bool number(QJsonValue v, quint64 &n) {
    if (!v.isString()) return false;

    bool ok;
    n = v.toString().toULongLong(&ok);

    return ok;
}
} // namespace

StateStore::StateStore(QString directory) : directory_(std::move(directory)) {}

QString StateStore::path() const {
    return QDir(directory_).filePath("state-v1.json");
}

QByteArray StateStore::encode(const SessionState &state) {
    QJsonArray documents, windows;
    for (const auto &d : state.documents)
        documents.append(
            QJsonObject{{"id", uuid(d.id)},
                        {"path", d.path},
                        {"device", QString::number(d.device)},
                        {"inode", QString::number(d.inode)},
                        {"resume", reading(d.resume)},
                        {"activity", QString::number(d.activity)}});

    for (const auto &w : state.windows) {
        QJsonArray tabs;
        for (const auto &t : w.tabs)
            tabs.append(QJsonObject{{"id", uuid(t.id)},
                                    {"document", uuid(t.document)},
                                    {"activity", QString::number(t.activity)},
                                    {"reading", reading(t.reading)}});

        windows.append(QJsonObject{{"id", uuid(w.id)},
                                   {"x", w.geometry.x()},
                                   {"y", w.geometry.y()},
                                   {"width", w.geometry.width()},
                                   {"height", w.geometry.height()},
                                   {"maximized", w.maximized},
                                   {"active", uuid(w.active)},
                                   {"tabs", tabs}});
    }

    return QJsonDocument(QJsonObject{{"schema", 1},
                                     {"documents", documents},
                                     {"windows", windows}})
        .toJson();
}

std::optional<SessionState> StateStore::decode(const QByteArray &bytes,
                                               QString &error) {
    error = "Unreadable saved state. The original file has been preserved; "
            "saving is disabled for this run.";
    auto json = QJsonDocument::fromJson(bytes);
    if (!json.isObject()) return {};

    auto root = json.object();
    if (root["schema"].toInt(-1) != 1) {
        error = "Unsupported saved-state schema. The original file has been "
                "preserved; saving is disabled for this run.";
        return {};
    }

    if (!root["documents"].isArray() || !root["windows"].isArray()) return {};

    SessionState s;
    QSet<QUuid> documents, tabs, windows;
    for (auto value : root["documents"].toArray()) {
        auto o = value.toObject();
        SavedDocument d;
        d.id = QUuid(o["id"].toString());
        d.path = o["path"].toString();
        if (d.id.isNull() || documents.contains(d.id) ||
            !QDir::isAbsolutePath(d.path) || !number(o["device"], d.device) ||
            !number(o["inode"], d.inode) ||
            !number(o["activity"], d.activity) ||
            !parseReading(o["resume"], d.resume))
            return {};

        documents.insert(d.id);
        s.documents.append(d);
    }

    for (auto value : root["windows"].toArray()) {
        auto o = value.toObject();
        SavedWindow w;
        w.id = QUuid(o["id"].toString());
        w.active = QUuid(o["active"].toString());
        if (w.id.isNull() || windows.contains(w.id) || !o["tabs"].isArray() ||
            !integer(o["x"], -1000000, 1000000) ||
            !integer(o["y"], -1000000, 1000000) ||
            !integer(o["width"], 1, 100000) ||
            !integer(o["height"], 1, 100000) || !o["maximized"].isBool())
            return {};

        windows.insert(w.id);
        w.geometry = {o["x"].toInt(), o["y"].toInt(), o["width"].toInt(),
                      o["height"].toInt()};
        w.maximized = o["maximized"].toBool();

        bool activeFound = w.active.isNull();
        for (auto v : o["tabs"].toArray()) {
            auto t = v.toObject();
            SavedTab tab;
            tab.id = QUuid(t["id"].toString());
            tab.document = QUuid(t["document"].toString());
            if (tab.id.isNull() || tabs.contains(tab.id) ||
                !documents.contains(tab.document) ||
                !number(t["activity"], tab.activity) ||
                !parseReading(t["reading"], tab.reading))
                return {};

            tabs.insert(tab.id);
            activeFound |= tab.id == w.active;
            w.tabs.append(tab);
        }

        if (!activeFound || (!w.tabs.isEmpty() && w.active.isNull())) return {};

        s.windows.append(w);
    }

    error.clear();

    return s;
}

SessionState StateStore::read(QString &warning) {
    warning.clear();

    QFile file(path());
    if (!file.exists()) return {};

    if (!file.open(QIODevice::ReadOnly)) {
        writable_ = false;
        warning = "Cannot read saved state: " + file.errorString();
        return {};
    }

    auto state = decode(file.readAll(), warning);
    if (!state) writable_ = false;

    return state.value_or(SessionState{});
}

bool StateStore::write(const SessionState &state, QString &error) {
    error.clear();
    if (!writable_) {
        error = "Saved state is preserved; writing is disabled for this run.";
        return false;
    }

    if (!QDir().mkpath(directory_)) {
        error = "Cannot create application data directory.";
        return false;
    }

    QSaveFile file(path());
    file.setDirectWriteFallback(false);
    if (!file.open(QIODevice::WriteOnly)) {
        error = file.errorString();
        return false;
    }

    auto bytes = encode(state);
    if (file.write(bytes) != bytes.size() || !file.commit()) {
        error = file.errorString();
        return false;
    }

    return true;
}
