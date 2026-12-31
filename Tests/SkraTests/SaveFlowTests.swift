import AppKit
import PDFKit
@testable import Skra
import SkraCore
import Testing

extension AppTests {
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
