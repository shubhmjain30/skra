import AppKit
import PDFKit
import SkraCore
import SwiftUI

/// Shows the reader on its own, or next to a second view of the same PDF.
///
/// The second view has its own copy of the document, because PDFKit misdraws one shared by two
/// views. It is for reading: edits are made in the main view and copied across, so there is only
/// ever one version to save.
@MainActor
final class SplitPaneController: NSObject, NSSplitViewDelegate {
    let splitView = NSSplitView()
    private(set) var pane: ReferencePane?

    var makeCopy: (() -> PDFDocument?)?
    var onExternalLink: ((URL) -> Void)?
    var onLayoutChange: (() -> Void)?

    init(reader: NSView) {
        super.init()
        splitView.dividerStyle = .thin
        splitView.delegate = self
        splitView.addArrangedSubview(reader)
    }

    var isOpen: Bool { pane != nil }

    /// Shows `location` in the second view, opening it if needed. Replaces a pinned region.
    /// - Parameter sideBySide: `nil` keeps the current arrangement.
    func open(at location: NavigationLocation, sideBySide: Bool? = nil, style: ReferencePane.Style) {
        if let pane, pane.pinnedPageIndex == nil {
            if let sideBySide { arrange(sideBySide: sideBySide) }
            pane.go(to: location)
            return
        }
        guard let document = makeCopy?() else { return }
        let pane = preparePane(sideBySide: sideBySide ?? splitView.isVertical)
        pane.show(document, pinnedPageIndex: nil, style: style)
        pane.go(to: location)
    }

    /// Keeps `rect` of one page in view while the main view scrolls.
    func pin(_ rect: CGRect, pageIndex: Int, style: ReferencePane.Style) {
        guard let copy = makeCopy?(), let page = copy.page(at: pageIndex) else { return }
        // Remove the other pages rather than moving this one, which would detach it from its file.
        for index in stride(from: copy.pageCount - 1, through: 0, by: -1) where index != pageIndex {
            copy.removePage(at: index)
        }
        page.setBounds(rect, for: .cropBox)
        preparePane(sideBySide: splitView.isVertical)
            .show(copy, pinnedPageIndex: pageIndex, style: style)
    }

    func close() {
        guard let pane else { return }
        self.pane = nil
        pane.removeFromSuperview()
        splitView.adjustSubviews()
        onLayoutChange?()
    }

    /// Opens a fresh copy after pages were replaced or rearranged. Pinned regions are closed, since
    /// their page may be gone.
    func reload(style: ReferencePane.Style) {
        guard let pane else { return }
        guard pane.pinnedPageIndex == nil, let document = makeCopy?() else {
            close()
            return
        }
        let location = pane.pdfView.captureTopLeftScrollPosition()?.navigationLocation
        pane.show(document, pinnedPageIndex: nil, style: style)
        if let location { pane.go(to: location) }
    }

    func copyAnnotations(from pages: [PDFPage], of document: PDFDocument) {
        for page in pages {
            pane?.replaceAnnotations(onPage: document.index(for: page), with: page.annotations)
        }
    }

    private func preparePane(sideBySide: Bool) -> ReferencePane {
        if let pane {
            arrange(sideBySide: sideBySide)
            return pane
        }
        let pane = ReferencePane()
        pane.onClose = { [weak self] in self?.close() }
        pane.onRotateLayout = { [weak self] in
            guard let self else { return }
            self.arrange(sideBySide: !self.splitView.isVertical)
        }
        pane.pdfView.onExternalLinkRequest = { [weak self] in self?.onExternalLink?($0) }
        self.pane = pane
        splitView.addArrangedSubview(pane)
        arrange(sideBySide: sideBySide)
        return pane
    }

    private func arrange(sideBySide: Bool) {
        splitView.isVertical = sideBySide
        splitView.adjustSubviews()
        let length = sideBySide ? splitView.bounds.width : splitView.bounds.height
        splitView.setPosition(length / 2, ofDividerAt: 0)
        onLayoutChange?()
    }

    // MARK: - NSSplitViewDelegate

    private static let minimumPaneLength: CGFloat = 160

    func splitView(
        _ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        Self.minimumPaneLength
    }

    func splitView(
        _ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        (splitView.isVertical ? splitView.bounds.width : splitView.bounds.height) - Self.minimumPaneLength
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        pane?.pdfView.refreshPhotoOverlay()
        onLayoutChange?()
    }
}
