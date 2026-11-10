#pragma once

#include <QWidget>
#include <memory>

// Platform boundary: the application owns navigation and controls; an adapter
// owns PDF parsing, interaction, and native display. No PDFKit types escape
// here.
class PdfView : public QWidget {
  public:
    using QWidget::QWidget;
    virtual bool openFile(const QString &path, QString &error) = 0;
    virtual int pageCount() const = 0;
    virtual int currentPage() const = 0; // One-based; zero without a document.
    virtual void goToPage(int page) = 0;
    virtual double scaleFactor() const = 0;
    virtual void setScaleFactor(double factor) = 0;
    virtual void fitWidth() = 0;
    virtual void setInverted(bool inverted) = 0;
};

std::unique_ptr<PdfView> createPdfView();
