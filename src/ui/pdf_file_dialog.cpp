#include "pdf_file_dialog.h"

#include <QFileDialog>

namespace {

QStringList runDialog(QWidget *parent, const QString &title,
                      const QString &startPath, QFileDialog::FileMode mode) {
    QFileDialog dialog(parent, title, startPath, "PDF files (*.pdf)");
    dialog.setAcceptMode(QFileDialog::AcceptOpen);
    dialog.setFileMode(mode);
    if (dialog.exec() != QDialog::Accepted) return {};

    return dialog.selectedFiles();
}

} // namespace

QStringList pdf_dialogs::choosePdfs(QWidget *parent, const QString &title) {
    return runDialog(parent, title, {}, QFileDialog::ExistingFiles);
}

QString pdf_dialogs::choosePdf(QWidget *parent, const QString &title,
                               const QString &startPath) {
    return runDialog(parent, title, startPath, QFileDialog::ExistingFile)
        .value(0);
}
