#pragma once

#include <QWidget>

class QCheckBox;
class QLabel;
class QLineEdit;
class QPushButton;

class FindBar final : public QWidget {
    Q_OBJECT
  public:
    explicit FindBar(QWidget *parent = nullptr);

    QString query() const;
    bool matchCase() const;
    // The native adapter must hand first-responder ownership to this control
    // on macOS before typing reaches it.
    QWidget *queryWidget() const;
    void focusQuery();
    void setStatus(const QString &text);
    void setNavigationEnabled(bool previous, bool next);

  signals:
    void queryChanged(const QString &text);
    void matchCaseChanged(bool matchCase);
    void nextRequested();
    void previousRequested();
    void closeRequested();

  protected:
    bool eventFilter(QObject *watched, QEvent *event) override;

  private:
    QLineEdit *query_;
    QCheckBox *matchCase_;
    QPushButton *previous_;
    QPushButton *next_;
    QLabel *status_;
    QPushButton *close_;
};
