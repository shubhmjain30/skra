import AppKit
import PDFKit
@testable import Skra
import SkraCore
import Testing

extension AppTests {
    @Test("Saving rearranged pages updates the file, the open document, bookmarks and reading position")
    func savePages() async throws {
        let fixture = try DocumentFixture()
        try linkedPDF(pageCount: 5).write(to: fixture.fileURL)
        let controller = try await fixture.openOnScreen()
        let document = try #require(try pdfView(of: controller).document)
        controller.jumpToPage(3, recordHistory: false)
        controller.toggleBookmarkOnCurrentPage()
        controller.jumpToPage(1, recordHistory: false)
        controller.toggleBookmarkOnCurrentPage()
        controller.jumpToPage(3, recordHistory: false)

        controller.openPageOrganizer()
        let organizer = try #require(controller.organizer)
        let ids = organizer.arrangement.pages.map(\.id)
        organizer.click(ids[1], modifiers: [])
        organizer.deleteSelection()
        #expect(organizer.drop(ids[3], before: ids[0]))
        organizer.insertNotePage(lined: true)

        let answer = clicking("Delete and Save") {
            organizer.onSave?(organizer.arrangement, organizer.imports)
            return true
        }
        #expect(answer.alertText?.contains("Delete 1 page") == true)
        #expect(controller.organizer == nil)
        #expect(!controller.hasUnsavedEdits)

        let expected = ["Page 4 text", "", "Page 1 text", "Page 3 text", "Page 5 text"]
        func texts(_ document: PDFDocument) -> [String] {
            (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
        }
        #expect(texts(document) == expected)
        #expect(texts(try #require(PDFDocument(url: fixture.fileURL))) == expected)
        #expect(controller.sidebarModel.bookmarks.map(\.pageIndex) == [0])
        #expect(try pdfView(of: controller).captureTopLeftScrollPosition()?.pageIndex == 0)
        #expect(controller.sidebarModel.outlineItems.map(\.title) == ["Chapter 1", "Chapter 3", "Chapter 4", "Chapter 5"])

        // The open document must still be fully usable afterwards.
        #expect(controller.saveDocument())
        controller.close()
    }

    @Test("If the file cannot be written, nothing changes")
    func savePagesFailure() async throws {
        let fixture = try DocumentFixture(pages: ["one", "two", "three"])
        let controller = try await fixture.openOnScreen()
        let document = try #require(try pdfView(of: controller).document)
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.directory.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.directory.path) }

        var plan = PageArrangement(pageCount: 3)
        plan.delete([plan.pages[0].id])
        let answer = clicking("OK") { controller.savePages(plan, imports: []) }
        #expect(!answer.result)
        #expect(answer.alertText?.contains("Could Not Save Pages") == true)
        #expect(document.pageCount == 3)
        #expect(PDFDocument(url: fixture.fileURL)?.pageCount == 3)
        controller.close()
    }

    @Test("Selecting, merging another PDF and undoing in the organizer")
    func organizerEditing() throws {
        let fixture = try DocumentFixture(pages: ["a", "b", "c", "d"])
        let model = PageOrganizerModel(copy: BackgroundDocument(document: try #require(PDFDocument(url: fixture.fileURL))))
        let ids = model.arrangement.pages.map(\.id)
        model.click(ids[0], modifiers: [])
        model.click(ids[2], modifiers: .shift)
        #expect(model.selection == Set(ids[0...2]))
        model.click(ids[1], modifiers: .command)
        #expect(model.selection == [ids[0], ids[2]])
        #expect(model.selectedPagesOnly.pages.map(\.source) == [.original(0), .original(2)])

        #expect(model.insertPages(from: fixture.fileURL))
        #expect(model.arrangement.pages.count == 8)
        #expect(model.arrangement.pages[3].source == .imported(file: 0, page: 0))
        #expect(!model.insertPages(from: fixture.directory))
        model.undo()
        #expect(model.arrangement.isUnchanged)
        #expect(!model.canUndo)
    }
}
