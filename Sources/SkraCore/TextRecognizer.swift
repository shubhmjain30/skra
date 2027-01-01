import AppKit
import PDFKit
import Vision

/// Adds an invisible, selectable text layer to scanned pages. Runs entirely on this Mac.
public enum TextRecognizer {
    /// Whether `page` is a scan: it has no text, and no form fields that rebuilding it could break.
    public static func needsText(_ page: PDFPage) -> Bool {
        (page.string ?? "").allSatisfy(\.isWhitespace) && !page.annotations.contains { $0.type == "Widget" }
    }

    /// Returns a one-page PDF that looks like `page` and has its text, or `nil` if none was found.
    /// Annotations are not included.
    public static func addText(to page: PDFPage) throws -> Data? {
        let geometry = try PDFPageRenderer.cropGeometry(for: page)
        let display = geometry.rotatedRect
        // 200 dpi reads small print well. Huge pages are scaled down to keep memory in check.
        let scale = min(200 / 72, 6_000 / max(display.width, display.height))
        let image = try PDFPageRenderer.renderRegion(of: page, rect: geometry.cropBox, scale: scale)

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first }
        guard !lines.isEmpty else { return nil }

        var mediaBox = page.bounds(for: .mediaBox)
        let data = NSMutableData()
        guard let source = page.pageRef,
              let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
        else {
            throw SkraError.renderFailed(reason: "Could not rebuild the page")
        }
        context.beginPDFPage(nil)
        context.saveGState()
        context.drawPDFPage(source)
        context.restoreGState()

        // Recognized positions are for the page as displayed, so undo its rotation and crop.
        context.concatenate(geometry.transform.inverted())
        context.setTextDrawingMode(.invisible)
        for line in lines {
            for word in line.string.split(separator: " ") {
                guard let box = try? line.boundingBox(for: word.startIndex..<word.endIndex)?.boundingBox else {
                    continue
                }
                draw(String(word), in: context, rect: CGRect(
                    x: display.minX + box.minX * display.width,
                    y: display.minY + box.minY * display.height,
                    width: box.width * display.width,
                    height: box.height * display.height
                ))
            }
        }
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    /// Stretches `word` to fill `rect`, so that selecting it covers the scanned word.
    private static func draw(_ word: String, in context: CGContext, rect: CGRect) {
        let font = NSFont(name: "Helvetica", size: max(1, rect.height * 0.8)) ?? .systemFont(ofSize: rect.height)
        // The trailing space keeps words apart when text is copied.
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: word + " ", attributes: [.font: font])
        )
        let width = CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
        guard width > 0 else { return }
        context.textMatrix = CGAffineTransform(scaleX: rect.width / width, y: 1)
        context.textPosition = CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.2)
        CTLineDraw(line, context)
    }
}

private nonisolated(unsafe) var sourceDocumentsKey: UInt8 = 0

public extension PDFDocument {
    /// Keeps the documents that pages were moved here from for as long as this one. PDFKit still
    /// reads the pages from them, even for a second or so after the window closes, and can crash
    /// without them.
    func keepAlive(_ sources: [PDFDocument]) {
        let kept = objc_getAssociatedObject(self, &sourceDocumentsKey) as? [PDFDocument] ?? []
        objc_setAssociatedObject(
            self, &sourceDocumentsKey, kept + sources.filter { $0 !== self }, .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
    }

    /// Swaps in `newPage`, keeping the old page's annotations, and pointing outline entries and
    /// links at the new one. Returns the page that was replaced.
    @discardableResult
    func replacePage(at index: Int, with newPage: PDFPage) -> PDFPage? {
        guard let oldPage = page(at: index) else { return nil }
        newPage.rotation = oldPage.rotation
        newPage.setBounds(oldPage.bounds(for: .cropBox), for: .cropBox)
        for annotation in oldPage.annotations {
            oldPage.removeAnnotation(annotation)
            newPage.addAnnotation(annotation)
        }
        // While both pages are in the document: PDFKit forgets destinations on removed pages.
        insert(newPage, at: index)
        forEachOutlineItem { item in
            if let destination = item.destination, destination.page === oldPage {
                item.destination = PDFDestination(page: newPage, at: destination.point)
            }
        }
        for pageIndex in 0..<pageCount {
            for link in page(at: pageIndex)?.annotations ?? [] where link.type == "Link" {
                if let destination = (link.action as? PDFActionGoTo)?.destination ?? link.destination,
                   destination.page === oldPage
                {
                    link.action = PDFActionGoTo(destination: PDFDestination(page: newPage, at: destination.point))
                }
            }
        }
        removePage(at: index + 1)
        return oldPage
    }

    func forEachOutlineItem(_ body: (PDFOutline) -> Void) {
        func visit(_ item: PDFOutline) {
            for index in (0..<item.numberOfChildren).reversed() {
                guard let child = item.child(at: index) else { continue }
                visit(child)
                body(child)
            }
        }
        if let outlineRoot { visit(outlineRoot) }
    }
}
