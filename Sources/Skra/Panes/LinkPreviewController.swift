import AppKit
import CoreImage
import PDFKit
import SkraCore

/// Shows where a footnote, citation or other internal link leads while the pointer rests on it.
@MainActor
final class LinkPreviewController {
    private static let showDelay = Duration.milliseconds(250)
    private static let hideDelay = Duration.milliseconds(300)

    private let pdfView: SkraPDFView
    private let engine: ColorThemeEngine
    private lazy var ciContext = CIContext(options: nil)
    private var hoveredLink: PDFAnnotation?
    private var showTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private(set) var panel: NSPanel?

    var theme: () -> ColorTheme = { .light }
    var onOpen: ((NavigationLocation) -> Void)?

    init(pdfView: SkraPDFView, engine: ColorThemeEngine) {
        self.pdfView = pdfView
        self.engine = engine
    }

    /// - Parameter point: in the PDF view's coordinates.
    func pointerMoved(to point: NSPoint) {
        let link = Self.internalLink(at: point, in: pdfView)
        guard link !== hoveredLink else { return }
        hoveredLink = link
        showTask?.cancel()
        guard let link, let destination = Self.destination(of: link) else {
            scheduleHide()
            return
        }
        hideTask?.cancel()
        showTask = Task { [weak self] in
            try? await Task.sleep(for: Self.showDelay)
            guard !Task.isCancelled, let self, self.hoveredLink === link else { return }
            self.show(destination, for: link)
        }
    }

    func hide() {
        showTask?.cancel()
        hideTask?.cancel()
        hoveredLink = nil
        guard let panel else { return }
        self.panel = nil
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    func scheduleHide() {
        showTask?.cancel()
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            // Long enough to move the pointer onto the preview to click it.
            try? await Task.sleep(for: Self.hideDelay)
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    // MARK: - Links

    private static func internalLink(at point: NSPoint, in pdfView: PDFView) -> PDFAnnotation? {
        guard let page = pdfView.page(for: point, nearest: false),
              let annotation = page.annotation(at: pdfView.convert(point, to: page)),
              annotation.type == "Link",
              destination(of: annotation)?.page != nil
        else { return nil }
        return annotation
    }

    private static func destination(of link: PDFAnnotation) -> PDFDestination? {
        (link.action as? PDFActionGoTo)?.destination ?? link.destination
    }

    /// The part of the page to show: full width, starting just above the target.
    static func previewRegion(cropBox: CGRect, pointY: CGFloat, height: CGFloat = 200) -> CGRect {
        // PDFs may leave the position out, which PDFKit reports as a huge number.
        let top = (pointY > cropBox.minY && pointY < cropBox.maxY) ? min(cropBox.maxY, pointY + 14) : cropBox.maxY
        let bottom = max(cropBox.minY, top - height)
        return CGRect(x: cropBox.minX, y: bottom, width: cropBox.width, height: min(cropBox.maxY, bottom + height) - bottom)
    }

    // MARK: - Panel

    private func show(_ destination: PDFDestination, for link: PDFAnnotation) {
        guard let page = destination.page, let document = pdfView.document,
              let linkPage = link.page, let window = pdfView.window
        else { return }
        let region = Self.previewRegion(
            cropBox: page.bounds(for: .cropBox).standardized, pointY: destination.point.y
        )
        guard let image = try? PDFPageRenderer.renderRegion(of: page, rect: region, scale: 2) else { return }

        hide()
        hoveredLink = link

        let scale = min(1, 480 / CGFloat(image.width) * 2)
        let size = NSSize(width: CGFloat(image.width) / 2 * scale, height: CGFloat(image.height) / 2 * scale)
        let view = PreviewImageView(frame: NSRect(origin: .zero, size: size))
        view.image = NSImage(cgImage: themed(image), size: size)
        view.imageScaling = .scaleProportionallyUpOrDown
        view.toolTip = "Click to open in split view"
        view.setAccessibilityLabel("Preview of page \(document.index(for: page) + 1)")
        view.onEnter = { [weak self] in self?.hideTask?.cancel() }
        view.onExit = { [weak self] in self?.scheduleHide() }
        let location = NavigationLocation(
            pageIndex: document.index(for: page), pointX: Double(region.minX), pointY: Double(region.maxY)
        )
        view.onClick = { [weak self] in
            self?.hide()
            self?.onOpen?(location)
        }

        let panel = NSPanel(
            contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.hasShadow = true
        panel.contentView = view
        panel.setFrameOrigin(origin(for: size, near: link, on: linkPage, in: window))
        window.addChildWindow(panel, ordered: .above)
        self.panel = panel
    }

    private func origin(for size: NSSize, near link: PDFAnnotation, on page: PDFPage, in window: NSWindow) -> NSPoint {
        let linkRect = window.convertToScreen(pdfView.convert(pdfView.convert(link.bounds, from: page), to: nil))
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? linkRect
        let gap: CGFloat = 6
        let below = linkRect.minY - gap - size.height
        return NSPoint(
            x: max(screen.minX, min(linkRect.midX - size.width / 2, screen.maxX - size.width)),
            y: below >= screen.minY ? below : linkRect.maxY + gap
        )
    }

    private func themed(_ image: CGImage) -> CGImage {
        guard let output = try? engine.renderThemedImage(CIImage(cgImage: image), theme: theme()) else { return image }
        return ciContext.createCGImage(output, from: output.extent) ?? image
    }
}

private final class PreviewImageView: NSImageView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    var onClick: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { onClick?() }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }
}
