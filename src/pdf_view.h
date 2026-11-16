#pragma once

#include "documents/pdf_document.h"
#include "documents/search.h"
#include "input/document_keys.h"
#include <QWidget>
#include <algorithm>
#include <cmath>
#include <memory>

enum class PointerTool { Browse, SelectText };

class PdfView : public QWidget {
    Q_OBJECT
  public:
    using QWidget::QWidget;
    // A failed attach preserves the current revision and view.
    virtual bool attachRevision(PdfRevision revision, QString &error) = 0;
    virtual PdfRevision revision() const = 0;
    virtual ViewState captureState() const = 0;
    // Deferred until native geometry is valid; latest restoration wins.
    virtual void restoreState(const ViewState &state) = 0;
    virtual bool navigate(const Destination &destination) = 0;
    virtual void setZoom(ZoomState zoom) = 0;
    virtual void setAppearanceMode(AppearanceMode mode) = 0;
    virtual void setInverted(bool inverted) = 0;
    virtual void setPointerTool(PointerTool tool) = 0;
    // Page-surface keys. Empty means adapters consume whitelisted keys
    // without scrolling, never falling back to framework defaults.
    virtual void setDocumentKeyBindings(const QVector<DocumentKeyBinding> &) {}
    // The Contents divider resizes the viewport independently of the window.
    virtual void setPaneResizeActive(bool) {}
    virtual void focusDocument() = 0;
    // Hand native first-responder ownership back to a Qt reader control.
    virtual void focusControl(QWidget *control) = 0;
    virtual void copySelection() = 0;
    virtual bool isReady() const = 0;

    // Full-text search is optional. The default implementation keeps
    // platforms without a native search implementation buildable and inert.
    virtual bool supportsTextSearch() const { return false; }
    virtual void startSearch(const SearchRequest &) {}
    virtual void cancelSearch() {}
    virtual void setCurrentSearchResult(SearchResultId, bool) {}
    virtual void clearSearch() {}

    int pageCount() const { return revision() ? revision()->pageCount() : 0; }
    int currentPage() const {
        return pageCount() ? captureState().anchor.page + 1 : 0;
    }
    void goToPage(int physicalPage) {
        navigate({{physicalPage - 1, {}}, std::nullopt});
    }
    double scaleFactor() const { return captureState().zoom.factor; }
    void setScaleFactor(double factor) { setZoom({ZoomMode::Manual, factor}); }
    void fitWidth() { setZoom({ZoomMode::FitWidth, 1.0}); }

  protected:
    static constexpr double zoomPixelsPerStep = 40.0;
    static double steppedZoom(double current, double steps, double minimum,
                              double maximum) {
        return std::clamp(current * std::pow(1.2, steps), minimum, maximum);
    }
    static double easeWheelZoom(double current, double target) {
        if (std::abs(std::log(target / current)) < .002) return target;
        return current * std::pow(target / current, .45);
    }

  signals:
    void stateChanged(); // Coalesced native scroll/scale changes, no polling.
    void readyForRestore();
    void filesDropped(const QStringList &paths);
    void navigationRequested(Destination destination,
                             Qt::KeyboardModifiers modifiers);
    void searchResultsAdded(const QVector<SearchResult> &results);
    void searchFinished(bool truncated);
    void searchFailed(const QString &message);
};

std::unique_ptr<PdfView> createPdfView();
