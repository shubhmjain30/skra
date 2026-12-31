import AppKit
import PDFKit
@testable import Skra
import SkraCore
import SwiftUI
import Testing

extension AppTests {
    private func select(_ text: String, in view: SkraPDFView, page index: Int = 0) throws {
        let page = try #require(view.document?.page(at: index))
        let range = (try #require(page.string) as NSString).range(of: text)
        try #require(range.location != NSNotFound)
        view.setCurrentSelection(page.selection(for: range), animate: false)
    }

    @Test("Highlighting a wrapped phrase marks only its words, can be undone, and is saved to the PDF")
    func highlightUndoAndSave() async throws {
        let fixture = try DocumentFixture(pages: ["before quick brown\nfox jumps after"])
        let controller = try await fixture.openOnScreen()
        let view = try pdfView(of: controller)
        let page = try #require(view.document?.page(at: 0))

        try select("brown\nfox", in: view)
        controller.annotations.markUpSelection(.highlight(.green))
        #expect(page.annotations.count == 1)
        #expect(controller.hasUnsavedEdits)

        let undoManager = try #require(controller.window?.undoManager)
        undoManager.undo()
        #expect(page.annotations.isEmpty)
        undoManager.redo()
        #expect(page.annotations.count == 1)

        #expect(controller.saveDocument())
        let saved = PDFAnnotationExtractor.extract(from: try #require(PDFDocument(url: fixture.fileURL)))
        #expect(saved.map(\.typeLabel) == ["Highlight"])
        #expect(saved.first?.excerpt == "brown fox")
        #expect(saved.first?.colorRGBA.map(HighlightColor.nearest) == .green)
        controller.close()
    }

    @Test("Without a text selection, markup adds nothing")
    func markupNeedsSelection() async throws {
        let fixture = try DocumentFixture()
        let controller = try await fixture.openOnScreen()
        controller.annotations.markUpSelection(.underline)
        #expect(!controller.hasUnsavedEdits)
        controller.close()
    }

    @Test("The sidebar filters by text and color, and deleting there removes the right annotation")
    func sidebarFilterAndDelete() async throws {
        let fixture = try DocumentFixture(pages: ["alpha beta gamma"])
        let controller = try await fixture.openOnScreen()
        let view = try pdfView(of: controller)
        let sidebar = controller.sidebarModel
        controller.showSidebar(tab: .annotations)

        try select("alpha", in: view)
        controller.annotations.markUpSelection(.highlight(.yellow))
        try select("gamma", in: view)
        controller.annotations.markUpSelection(.highlight(.blue))
        #expect(sidebar.filteredAnnotations.map(\.excerpt) == ["alpha", "gamma"])

        sidebar.annotationColor = .blue
        #expect(sidebar.filteredAnnotations.map(\.excerpt) == ["gamma"])
        sidebar.annotationColor = nil
        sidebar.annotationQuery = "ALPH"
        let alpha = try #require(sidebar.filteredAnnotations.first)
        #expect(alpha.excerpt == "alpha")

        controller.annotations.delete(alpha)
        sidebar.annotationQuery = ""
        #expect(sidebar.annotations.map(\.excerpt) == ["gamma"])
        controller.close()
    }

    @Test("Snipping copies just the chosen area at high resolution, or keeps it as a diagram")
    func snipRegion() async throws {
        let fixture = try DocumentFixture(pages: ["text at the top"])
        let controller = try await fixture.openOnScreen()
        let page = try #require(pdfView(of: controller).document?.page(at: 0))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("skra-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        func darkPixels(in rect: CGRect) throws -> Bool {
            controller.annotations.copyRegion(rect, of: page, to: pasteboard)
            let data = try #require(pasteboard.data(forType: .tiff))
            let image = try #require(NSBitmapImageRep(data: data))
            #expect(image.pixelsWide == Int(rect.width) * 3)
            return (0..<image.pixelsWide).contains { x in
                (0..<image.pixelsHigh).contains { y in
                    (image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.brightnessComponent ?? 1) < 0.5
                }
            }
        }
        #expect(try darkPixels(in: CGRect(x: 70, y: 690, width: 100, height: 30)))
        #expect(try !darkPixels(in: CGRect(x: 70, y: 300, width: 100, height: 30)))

        controller.annotations.addDiagram(CGRect(x: 70, y: 690, width: 100, height: 30), on: page)
        #expect(controller.saveDocument())
        let saved = PDFAnnotationExtractor.extract(from: try #require(PDFDocument(url: fixture.fileURL)))
        #expect(saved.map(\.typeLabel) == ["Diagram"])
        controller.close()
    }

    @Test("Selecting text shows the bar in front of the page, and marking the text hides it")
    func selectionBarIsClickable() async throws {
        let fixture = try DocumentFixture(pages: ["some words to select"])
        let controller = try await fixture.openOnScreen()
        let view = try pdfView(of: controller)
        let content = try #require(controller.window?.contentView)
        func bar() -> NSView? {
            allSubviews(of: content).first { $0 is NSHostingView<SelectionBarView> && !$0.isHidden }
        }

        try select("words", in: view)
        for _ in 0..<40 where bar() == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let shown = try #require(bar())
        let center = shown.convert(NSPoint(x: shown.bounds.midX, y: shown.bounds.midY), to: content.superview)
        #expect(content.hitTest(center)?.isDescendant(of: shown) == true)

        controller.annotations.markUpSelection(.underline)
        #expect(bar() == nil)
        controller.close()
    }
}
