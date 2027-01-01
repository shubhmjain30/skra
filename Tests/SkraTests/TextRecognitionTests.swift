import AppKit
import PDFKit
@testable import Skra
import SkraCore
import Testing

/// Turns page 2 of a linked PDF into a picture of its text, like a scanner would.
@MainActor
func scannedPDF(rotation: Int = 0) throws -> Data {
    let document = try #require(PDFDocument(data: linkedPDF(pageCount: 3)))
    let page = try #require(document.page(at: 1))
    let upright = CGRect(x: 0, y: 0, width: 612, height: 792)
    let image = try PDFPageRenderer.renderRegion(of: page, rect: upright)

    // A rotated scan is stored sideways and turned upright when displayed.
    var box = rotation == 90 ? CGRect(x: 0, y: 0, width: 792, height: 612) : upright
    let data = NSMutableData()
    let consumer = try #require(CGDataConsumer(data: data))
    let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
    context.beginPDFPage(nil)
    if rotation == 90 {
        context.concatenate(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 792, ty: 0))
    }
    context.draw(image, in: upright)
    context.endPDFPage()
    context.closePDF()
    let scan = try #require(PDFDocument(data: data as Data))
    let scannedPage = try #require(scan.page(at: 0))
    document.replacePage(at: 1, with: scannedPage)
    scannedPage.rotation = rotation
    scannedPage.setBounds(box, for: .cropBox)
    return try #require(document.dataRepresentation())
}

extension AppTests {
    @Test("Recognizing text makes a scan searchable, and can be undone or saved", arguments: [0, 90])
    func recognizeText(rotation: Int) async throws {
        let fixture = try DocumentFixture()
        try scannedPDF(rotation: rotation).write(to: fixture.fileURL)
        let controller = try await fixture.openOnScreen()
        let document = try #require(try pdfView(of: controller).document)
        #expect(document.page(at: 1)?.string?.contains("Page") != true)
        document.page(at: 1)?.addAnnotation(AnnotationFactory.note("keep me", at: CGPoint(x: 100, y: 100), on: document.page(at: 1)!))

        controller.recognizeText(onCurrentPageOnly: false)
        for _ in 0..<300 where controller.isRecognizingText {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(document.page(at: 1)?.string?.contains("Page 2 text") == true)
        #expect(controller.hasUnsavedEdits)

        controller.openSearchBar()
        controller.searchModel.queryText = "page 2"
        controller.searchModel.onQueryChanged?()
        for _ in 0..<100 where controller.searchModel.matches.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(controller.searchModel.matches.map(\.pageIndex) == [1])

        controller.window?.undoManager?.undo()
        #expect(document.page(at: 1)?.string?.contains("Page") != true)
        controller.window?.undoManager?.redo()

        #expect(controller.saveDocument())
        let saved = try #require(PDFDocument(url: fixture.fileURL))
        let page = try #require(saved.page(at: 1))
        #expect(saved.pageCount == 3)
        #expect(page.rotation == rotation)
        #expect(page.annotations.contains { $0.contents == "keep me" })
        #expect(saved.outlineRoot?.child(at: 1)?.destination?.page === page)

        // The text must lie over the picture of it, 72 points from the left and top edges or so.
        let range = (try #require(page.string) as NSString).range(of: "Page")
        let bounds = try #require(page.selection(for: range)).bounds(for: page)
            .applying(page.transform(for: .cropBox)).standardized
        let original = CGRect(x: 72, y: 700, width: 32, height: 10)
        #expect(bounds.insetBy(dx: -4, dy: -6).contains(CGPoint(x: original.midX, y: original.midY)))
        controller.close()
    }
}
