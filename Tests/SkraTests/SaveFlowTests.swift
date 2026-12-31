import AppKit
import PDFKit
@testable import Skra
import SkraCore
import Testing

extension AppTests {
    private func pdfView(of controller: DocumentWindowController) throws -> SkraPDFView {
        let content = try #require(controller.window?.contentView)
        return try #require(allSubviews(of: content).compactMap { $0 as? SkraPDFView }.first)
    }

    /// Rewrites the fixture with a text field in it.
    private func addTextField(to fixture: DocumentFixture) throws {
        let document = try #require(PDFDocument(url: fixture.fileURL))
        let field = PDFAnnotation(
            bounds: CGRect(x: 72, y: 600, width: 200, height: 24), forType: .widget, withProperties: nil
        )
        field.widgetFieldType = .text
        field.fieldName = "name"
        document.page(at: 0)?.addAnnotation(field)
        #expect(document.write(to: fixture.fileURL))
    }

    private func field(in document: PDFDocument?) throws -> PDFAnnotation {
        try #require(document?.page(at: 0)?.annotations.first { $0.fieldName == "name" })
    }

    @Test("Closing with an edited form offers Save, Cancel and Don’t Save, and Save writes the value")
    func closePromptsForFormEdits() async throws {
        let fixture = try DocumentFixture()
        try addTextField(to: fixture)
        let controller = try await fixture.openOnScreen()
        #expect(controller.confirmClose())

        try field(in: pdfView(of: controller).document).widgetStringValue = "Ada"

        let cancelled = clicking("Cancel") { controller.confirmClose() }
        #expect(cancelled.alertText?.contains("report.pdf") == true)
        #expect(!cancelled.result)
        #expect(clicking("Don’t Save") { controller.confirmClose() }.result)
        #expect(try field(in: PDFDocument(url: fixture.fileURL)).widgetStringValue != "Ada")

        #expect(clicking("Save") { controller.confirmClose() }.result)
        #expect(try field(in: PDFDocument(url: fixture.fileURL)).widgetStringValue == "Ada")
        #expect(!controller.hasUnsavedEdits)
        controller.close()
    }

    @Test("Saving over a file another app changed asks first, and Cancel keeps the newer file")
    func externalChangeIsNotOverwritten() throws {
        let fixture = try DocumentFixture(pages: ["version one"])
        let controller = try fixture.open()
        try DocumentFixture.writePDF(["version two"], to: fixture.fileURL)

        let cancelled = clicking("Cancel") { controller.saveDocument() }
        #expect(cancelled.alertText?.contains("changed by another app") == true)
        #expect(!cancelled.result)
        #expect(fixture.textOnDisk().contains("version two"))

        #expect(clicking("Replace") { controller.saveDocument() }.result)
        #expect(fixture.textOnDisk().contains("version one"))

        // Our own save is not an outside change.
        let again = clicking("Cancel") { controller.saveDocument() }
        #expect(again.result)
        #expect(again.alertText == nil)
    }

    @Test("Saving follows a file renamed while open, and asks when it was deleted")
    func renamedAndDeletedFiles() throws {
        let fixture = try DocumentFixture()
        let controller = try fixture.open()
        let renamed = fixture.directory.appendingPathComponent("renamed.pdf")
        try FileManager.default.moveItem(at: fixture.fileURL, to: renamed)

        #expect(clicking("Cancel") { controller.saveDocument() }.result)
        #expect(controller.fileURL.lastPathComponent == "renamed.pdf")
        #expect(!FileManager.default.fileExists(atPath: fixture.fileURL.path))

        try FileManager.default.removeItem(at: renamed)
        let cancelled = clicking("Cancel") { controller.saveDocument() }
        #expect(cancelled.alertText?.contains("no longer there") == true)
        #expect(!cancelled.result)
        #expect(!FileManager.default.fileExists(atPath: renamed.path))
    }

    @Test("An unrelated PDF reusing a filename does not take the original’s bookmarks")
    func reusedFilenameKeepsBookmarks() throws {
        let fixture = try DocumentFixture(pages: Array(repeating: "Old report", count: 5))
        let original = try fixture.open().fingerprint
        _ = try fixture.store.addBookmark(fingerprint: original, pageIndex: 4, label: "mine", createdAt: 1)

        let archived = fixture.directory.appendingPathComponent("archive.pdf")
        try FileManager.default.moveItem(at: fixture.fileURL, to: archived)
        try DocumentFixture.writePDF(["Unrelated", "Unrelated"], to: fixture.fileURL)

        let unrelated = try fixture.open().fingerprint
        #expect(try fixture.store.bookmarks(fingerprint: unrelated).isEmpty)
        #expect(try fixture.open(archived).fingerprint == original)
        #expect(try fixture.store.bookmarks(fingerprint: original).map(\.label) == ["mine"])
    }

    @Test("A revised version of a document gets a copy of its bookmarks, and the old version keeps its own")
    func revisedDocumentCopiesBookmarks() throws {
        let fixture = try DocumentFixture(pages: Array(repeating: "Draft", count: 5))
        let original = try fixture.open().fingerprint
        _ = try fixture.store.addBookmark(fingerprint: original, pageIndex: 2, label: "mine", createdAt: 1)
        try DocumentFixture.writePDF(Array(repeating: "Final", count: 6), to: fixture.fileURL)

        let revised = try fixture.open().fingerprint
        #expect(revised != original)
        for fingerprint in [original, revised] {
            #expect(try fixture.store.bookmarks(fingerprint: fingerprint).map(\.label) == ["mine"])
        }
    }
}
