import AppKit
import PDFKit
@testable import Skra
import SkraCore
import Testing

extension AppTests {
    @Test("The split view opens where you are reading, stays put, and shows new highlights")
    func splitView() async throws {
        let fixture = try DocumentFixture(pages: (1...6).map { "text of page \($0)" })
        let controller = try await fixture.openOnScreen()
        let main = try pdfView(of: controller)
        controller.jumpToPage(3, recordHistory: false)
        controller.openSplit(sideBySide: true)

        let pane = try #require(controller.splitPane.pane)
        let copy = try #require(pane.pdfView.document)
        #expect(copy !== main.document)
        #expect(pane.pdfView.captureTopLeftScrollPosition()?.pageIndex == 3)
        #expect(pane.frame.width > 150)

        controller.jumpToPage(0, recordHistory: false)
        #expect(pane.pdfView.captureTopLeftScrollPosition()?.pageIndex == 3)

        let page = try #require(main.document?.page(at: 3))
        main.setCurrentSelection(page.selection(for: NSRange(location: 0, length: 4)), animate: false)
        controller.annotations.markUpSelection(.highlight(.blue))
        #expect(PDFAnnotationExtractor.extract(from: copy).map(\.excerpt) == ["text"])
        controller.window?.undoManager?.undo()
        #expect(PDFAnnotationExtractor.extract(from: copy).isEmpty)

        controller.splitPane.close()
        #expect(!controller.splitPane.isOpen)
        #expect(controller.splitPane.splitView.arrangedSubviews.count == 1)
        controller.close()
    }

    @Test("Pinning keeps just the chosen part of a page, without changing the document")
    func pinnedRegion() async throws {
        let fixture = try DocumentFixture(pages: ["one", "two", "three"])
        let controller = try await fixture.openOnScreen()
        let main = try pdfView(of: controller)
        let rect = CGRect(x: 60, y: 650, width: 200, height: 80)
        controller.splitPane.pin(rect, pageIndex: 1, style: ReferencePane.Style(
            theme: .light, isAlreadyDarkPage: false, preservePhotos: true, documentKey: "k",
            engine: ColorThemeEngine(), scanner: PageImageScanner()
        ))
        let pinned = try #require(controller.splitPane.pane?.pdfView.document)
        #expect(pinned.pageCount == 1)
        #expect(pinned.page(at: 0)?.string == "two")
        #expect(pinned.page(at: 0)?.bounds(for: .cropBox) == rect)
        #expect(main.document?.pageCount == 3)
        #expect(main.document?.page(at: 1)?.bounds(for: .cropBox).width == 612)
        controller.close()
    }

    @Test("Resting on a link previews its target, which opens in the split view")
    func linkPreview() async throws {
        let fixture = try DocumentFixture()
        try linkedPDF(pageCount: 5).write(to: fixture.fileURL)
        let controller = try await fixture.openOnScreen()
        let main = try pdfView(of: controller)
        let page = try #require(main.document?.page(at: 0))
        let preview = controller.linkPreview

        preview.pointerMoved(to: main.convert(CGPoint(x: 300, y: 300), from: page))
        try await Task.sleep(for: .milliseconds(400))
        #expect(preview.panel == nil)

        preview.pointerMoved(to: main.convert(CGPoint(x: 100, y: 700), from: page))
        #expect(preview.panel == nil)
        try await Task.sleep(for: .milliseconds(400))
        let content = try #require(preview.panel?.contentView)
        #expect(content.accessibilityPerformPress())
        #expect(preview.panel == nil)
        #expect(controller.splitPane.pane?.pdfView.captureTopLeftScrollPosition()?.pageIndex == 4)
        controller.close()
    }

    @Test("The preview starts at the target and stays on the page")
    func previewRegion() {
        let box = CGRect(x: 0, y: 0, width: 600, height: 800)
        func region(_ y: CGFloat) -> CGRect { LinkPreviewController.previewRegion(cropBox: box, pointY: y) }
        #expect(region(500) == CGRect(x: 0, y: 314, width: 600, height: 200))
        #expect(region(50) == CGRect(x: 0, y: 0, width: 600, height: 200))
        #expect(region(.greatestFiniteMagnitude) == CGRect(x: 0, y: 600, width: 600, height: 200))
    }
}
