import AppKit
import PDFKit
@testable import Skra
import SkraCore
import Testing

extension AppTests {
    @Test func insertedPagesStress() async throws {
        let fixture = try DocumentFixture(pages: ["one", "two", "three"])
        let other = fixture.directory.appendingPathComponent("other.pdf")
        try DocumentFixture.writePDF(["inserted a", "inserted b"], to: other)
        let source = try #require(PDFDocument(url: other))
        for i in 0..<2 {
            let page = source.page(at: i)!
            page.addAnnotation(AnnotationFactory.note("keep me", at: CGPoint(x: 100, y: 100), on: page))
        }
        try #require(source.dataRepresentation()).write(to: other)
        let controller = try await fixture.openOnScreen()
        controller.openPageOrganizer()
        let organizer = try #require(controller.organizer)
        organizer.click(organizer.arrangement.pages[0].id, modifiers: [])
        #expect(organizer.insertPages(from: other))
        organizer.onSave?(organizer.arrangement, organizer.imports)
        let document = try #require(try pdfView(of: controller).document)
        #expect(document.pageCount == 5)
        for page in [1, 2, 0, 1] {
            controller.jumpToPage(page, recordHistory: false)
            try await Task.sleep(for: .milliseconds(150))
        }
        let page = document.page(at: 1)!
        page.addAnnotation(AnnotationFactory.note("new", at: CGPoint(x: 200, y: 200), on: page))
        #expect(controller.saveDocument())
        controller.close()
        // PDFKit's delayed work runs about a second after closing.
        try await Task.sleep(for: .milliseconds(2500))
    }
}
