import AppKit
import PDFKit
import SkraCore
import SwiftUI

/// The second, read-only view of a PDF, with a small header.
@MainActor
final class ReferencePane: NSView {
    struct Style {
        var theme: ColorTheme
        var isAlreadyDarkPage: Bool
        var preservePhotos: Bool
        var documentKey: String
        var engine: ColorThemeEngine
        var scanner: PageImageScanner
    }

    let pdfView = SkraPDFView(frame: .zero)
    /// The page a pinned region came from, or `nil` when the whole document is shown.
    private(set) var pinnedPageIndex: Int?
    private let model = ReferencePaneHeaderModel()

    var onClose: (() -> Void)? {
        get { model.onClose }
        set { model.onClose = newValue }
    }
    var onRotateLayout: (() -> Void)? {
        get { model.onRotateLayout }
        set { model.onRotateLayout = newValue }
    }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        pdfView.isReadOnly = true
        pdfView.displaysPageBreaks = true
        let header = NSHostingView(rootView: ReferencePaneHeader(model: model))
        for view in [header, pdfView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            pdfView.topAnchor.constraint(equalTo: header.bottomAnchor),
            pdfView.leadingAnchor.constraint(equalTo: leadingAnchor),
            pdfView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pdfView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        NotificationCenter.default.addObserver(
            self, selector: #selector(pageChanged(_:)), name: .PDFViewPageChanged, object: pdfView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show(_ document: PDFDocument, pinnedPageIndex: Int?, style: Style) {
        self.pinnedPageIndex = pinnedPageIndex
        pdfView.document = document
        pdfView.applyDisplayMode(pinnedPageIndex == nil ? .continuous : .single, firstPageIsCover: false)
        pdfView.autoScales = true
        apply(style)
        updateTitle()
    }

    func apply(_ style: Style) {
        pdfView.colorThemeEngine = style.engine
        pdfView.pageImageScanner = style.scanner
        // A pinned page is page 0 of its own document, so it needs its own cache entries.
        pdfView.documentKey = pinnedPageIndex.map { "\(style.documentKey)-pinned-\($0)" } ?? style.documentKey
        pdfView.applyTheme(
            style.theme, isAlreadyDarkPage: style.isAlreadyDarkPage, preservePhotos: style.preservePhotos
        )
    }

    func go(to location: NavigationLocation) {
        layoutSubtreeIfNeeded()
        pdfView.layoutDocumentView()
        guard let document = pdfView.document, let page = document.page(at: location.pageIndex) else { return }
        pdfView.performManagedNavigation {
            pdfView.go(to: PDFDestination(page: page, at: CGPoint(x: location.pointX, y: location.pointY)))
        }
    }

    func replaceAnnotations(onPage pageIndex: Int, with annotations: [PDFAnnotation]) {
        let index = pinnedPageIndex == nil ? pageIndex : 0
        guard pinnedPageIndex == nil || pinnedPageIndex == pageIndex,
              let page = pdfView.document?.page(at: index)
        else { return }
        for annotation in page.annotations {
            page.removeAnnotation(annotation)
        }
        for annotation in annotations {
            if let copy = annotation.copy() as? PDFAnnotation {
                page.addAnnotation(copy)
            }
        }
        pdfView.annotationsChanged(on: page)
    }

    @objc private func pageChanged(_ notification: Notification) {
        updateTitle()
    }

    private func updateTitle() {
        if let pinnedPageIndex {
            model.title = "Pinned from page \(pinnedPageIndex + 1)"
        } else if let document = pdfView.document, let page = pdfView.currentPage {
            model.title = "Page \(document.index(for: page) + 1) of \(document.pageCount)"
        }
    }
}

@MainActor
final class ReferencePaneHeaderModel: ObservableObject {
    @Published var title = ""
    var onClose: (() -> Void)?
    var onRotateLayout: (() -> Void)?
}

private struct ReferencePaneHeader: View {
    @ObservedObject var model: ReferencePaneHeaderModel

    var body: some View {
        HStack(spacing: 10) {
            Text(model.title)
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            button("rectangle.split.2x1", "Switch Between Side by Side and Stacked") { model.onRotateLayout?() }
            button("xmark", "Close Split View") { model.onClose?() }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(.bar)
    }

    private func button(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}
