import AppKit
import PDFKit
import SkraCore

/// Covers photos on inverted pages with the same photos in their original colors.
///
/// Each page's photos are drawn once, in the background, and the finished image then only moves
/// with the page. Drawing them while scrolling would take longer than a frame.
@MainActor
final class PhotoOverlayView: NSView {
    weak var pdfView: SkraPDFView?
    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            isHidden = !isActive
            if !isActive { removeAll() }
        }
    }

    /// Everything that changes how a page's photos look.
    private struct Appearance: Equatable {
        var pixelSize: CGSize
        var cropBox: CGRect
        var rotation: Int
    }

    private final class Entry {
        let page: PDFPage
        let layer = CALayer()
        var region = CGRect.zero
        var drawn: Appearance?
        var requested: Appearance?
        var task: Task<Void, Never>?

        init(page: PDFPage) {
            self.page = page
        }
    }

    /// PDFKit itself draws pages on background threads while they are on screen.
    private struct Request: @unchecked Sendable {
        let page: PDFPage
        /// A page crashes when drawn after its document is gone.
        let document: PDFDocument
        let scanner: PageImageScanner
        let cacheKey: PageCacheKey
        let pixelSize: CGSize
    }

    /// One page at a time, so that scrolling keeps the other cores.
    private actor Renderer {
        func render(_ request: Request) -> PDFPageRenderer.PhotoImage? {
            guard !Task.isCancelled else { return nil }
            return autoreleasepool {
                let rects = request.scanner.photoRects(on: request.page, cacheKey: request.cacheKey)
                return withExtendedLifetime(request.document) {
                    PDFPageRenderer.renderPhotos(of: request.page, rects: rects, pagePixelSize: request.pixelSize)
                }
            }
        }
    }

    private static let pagesAhead = 2
    private static let renderer = Renderer()
    private var entries: [ObjectIdentifier: Entry] = [:]

    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    /// Whether the photos on every visible page have been looked for and drawn.
    var isUpToDate: Bool {
        guard let pdfView else { return true }
        return pdfView.visiblePages.allSatisfy { page in
            entries[ObjectIdentifier(page)].map { $0.drawn != nil && $0.drawn == $0.requested } ?? false
        }
    }

    var shownPhotoFrames: [CGRect] {
        entries.values.filter { $0.layer.contents != nil && !$0.layer.isHidden }
            .map(\.layer.frame).filter(bounds.intersects)
    }

    /// Redraws the photos on `page`, for example after something was drawn over them.
    func invalidate(_ page: PDFPage) {
        guard let entry = entries[ObjectIdentifier(page)] else { return }
        entry.requested = nil
        update()
    }

    /// Moves the photos to where their pages are now, and draws any that are missing.
    func update() {
        guard isActive, let pdfView, let document = pdfView.document, !pdfView.documentKey.isEmpty,
              let scanner = pdfView.pageImageScanner, let layer
        else {
            return
        }
        let visible = pdfView.visiblePages
        let isContinuous = pdfView.displayMode == .singlePageContinuous
        let indices = visible.map(document.index(for:)).filter { $0 != NSNotFound }
        guard let first = indices.min(), let last = indices.max() else { return }

        var unused = Set(entries.keys)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let nearby = (first - Self.pagesAhead..<first).reversed() + Array(last + 1..<last + 1 + Self.pagesAhead)
        for index in indices + nearby {
            guard index >= 0, index < document.pageCount, let page = document.page(at: index) else { continue }
            let id = ObjectIdentifier(page)
            unused.remove(id)
            let entry = entries[id] ?? Entry(page: page)
            if entries[id] == nil {
                entries[id] = entry
                layer.addSublayer(entry.layer)
            }

            let cropBox = page.bounds(for: .cropBox)
            let frame = convert(pdfView.convert(cropBox, from: page), from: pdfView).standardized
            // PDFKit updates `visiblePages` a little late, which only matters where it shows one
            // page or spread at a time. Elsewhere, pages out of view are outside the bounds.
            entry.layer.isHidden = !isContinuous && !visible.contains(page)
            entry.layer.frame = CGRect(
                x: frame.minX + entry.region.minX * frame.width,
                y: frame.minY + entry.region.minY * frame.height,
                width: entry.region.width * frame.width,
                height: entry.region.height * frame.height
            )

            let backingScale = window?.backingScaleFactor ?? 2
            let wanted = Appearance(
                pixelSize: CGSize(
                    width: (frame.width * backingScale).rounded(), height: (frame.height * backingScale).rounded()
                ),
                cropBox: cropBox,
                rotation: page.rotation
            )
            guard wanted.pixelSize.width > 0, wanted.pixelSize.height > 0, entry.requested != wanted else { continue }
            request(wanted, for: entry, Request(
                page: page,
                document: document,
                scanner: scanner,
                cacheKey: PageCacheKey(documentKey: pdfView.documentKey, pageIndex: index),
                pixelSize: wanted.pixelSize
            ))
        }
        for id in unused {
            remove(id)
        }
    }

    private func request(_ wanted: Appearance, for entry: Entry, _ request: Request) {
        // While zooming, stretch the image there is and redraw it once the size settles.
        let isResizing = entry.drawn.map { $0.pixelSize != wanted.pixelSize } ?? false
        entry.requested = wanted
        entry.task?.cancel()
        entry.task = Task { [weak self, weak entry] in
            if isResizing {
                try? await Task.sleep(for: .milliseconds(120))
            }
            guard !Task.isCancelled else { return }
            let image = await Self.renderer.render(request)
            guard !Task.isCancelled, let self, let entry else { return }
            entry.drawn = wanted
            entry.region = image?.region ?? .zero
            entry.layer.contents = image?.surface
            self.update()
        }
    }

    private func remove(_ id: ObjectIdentifier) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.task?.cancel()
        entry.layer.removeFromSuperlayer()
    }

    private func removeAll() {
        for id in Array(entries.keys) {
            remove(id)
        }
    }
}
