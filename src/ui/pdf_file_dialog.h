#pragma once

#include <QString>
#include <QStringList>

class QWidget;

// Picks PDF files with a QFileDialog instance rather than the getOpenFile*
// convenience functions. Those pass a local-file scheme restriction to the
// platform file dialog, which makes KDE hide the Trash, Network, and Recent
// places and enlarge every Places icon.
namespace pdf_dialogs {

QStringList choosePdfs(QWidget *parent, const QString &title);
QString choosePdf(QWidget *parent, const QString &title,
                  const QString &startPath);

} // namespace pdf_dialogs
