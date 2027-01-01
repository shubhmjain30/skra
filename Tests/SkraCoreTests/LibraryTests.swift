import CoreGraphics
import CoreText
import Foundation
import PDFKit
@testable import SkraCore
import Testing

@Suite("Library tests")
struct LibraryTests {
    private final class Fixture {
        let folder: URL
        let store: LibraryStore

        init() throws {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("skra-library-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            store = try LibraryStore(databaseURL: nil)
            try store.addFolder(folder.path)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func write(_ name: String, _ pages: [String]) throws {
            var box = CGRect(x: 0, y: 0, width: 612, height: 792)
            let url = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
            for text in pages {
                context.beginPDFPage(nil)
                for (index, line) in text.split(separator: "\n").enumerated() {
                    context.textPosition = CGPoint(x: 72, y: 700 - index * 20)
                    let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
                    let attributes = [kCTFontAttributeName: font] as CFDictionary
                    let string = try #require(CFAttributedStringCreate(nil, String(line) as CFString, attributes))
                    CTLineDraw(CTLineCreateWithAttributedString(string), context)
                }
                context.endPDFPage()
            }
            context.closePDF()
        }

        func names() throws -> [String] {
            try store.files().map { URL(fileURLWithPath: $0.path).lastPathComponent }
        }
    }

    @Test("Finds words, phrases, prefixes and regular expressions on the right pages")
    func searching() throws {
        let fixture = try Fixture()
        try fixture.write("a.pdf", ["intro", "the café serves exam-\nple coffee"])
        try fixture.write("sub/b.pdf", ["coffee beans, order 4711"])
        try fixture.write("sub/notes.txt", ["coffee"])
        try LibraryIndexer.update(fixture.store)
        #expect(try fixture.names() == ["a.pdf", "b.pdf"])

        func hits(_ query: String) throws -> [String] {
            try fixture.store.search(query).map { "\($0.file.title)\($0.pageIndex)" }.sorted()
        }
        #expect(try hits("coffee") == ["a1", "b0"])
        #expect(try hits("coffee cafe") == ["a1"])
        #expect(try hits("example") == ["a1"])
        #expect(try hits("coff") == ["a1", "b0"])
        #expect(try hits("\"coffee beans\"") == ["b0"])
        #expect(try hits("\"beans coffee\"") == [])
        #expect(try hits("coffee AND (") == [])
        #expect(try hits("*\"-") == [])

        let hit = try #require(try fixture.store.search("beans").first)
        #expect(hit.matchedText == "beans")
        #expect(hit.snippet.contains("coffee beans, order"))

        let regex = try fixture.store.search(regex: #"\b\d{4}\b"#)
        #expect(regex.map(\.matchedText) == ["4711"])
        #expect(throws: (any Error).self) { try fixture.store.search(regex: "(") }
    }

    @Test("Follows edits, renames and deletions, keeping tags")
    func updating() throws {
        let fixture = try Fixture()
        try fixture.write("a.pdf", ["first version"])
        try fixture.write("b.pdf", ["other"])
        try LibraryIndexer.update(fixture.store)
        let id = try #require(try fixture.store.files().first).id
        try fixture.store.setTags([" work ", "", "Work", "to  read"], forFile: id)

        let manager = FileManager.default
        try manager.moveItem(
            at: fixture.folder.appendingPathComponent("a.pdf"), to: fixture.folder.appendingPathComponent("renamed.pdf")
        )
        try manager.removeItem(at: fixture.folder.appendingPathComponent("b.pdf"))
        try LibraryIndexer.update(fixture.store)
        #expect(try fixture.names() == ["renamed.pdf"])
        #expect(try fixture.store.files().first?.tags == ["work", "to read"])
        #expect(try fixture.store.search("other").isEmpty)

        try fixture.write("renamed.pdf", ["second edition", "more"])
        var reads = 0
        try LibraryIndexer.update(fixture.store, onProgress: { _, _ in reads += 1 })
        #expect(reads == 1)
        #expect(try fixture.store.search("version").isEmpty)
        #expect(try fixture.store.search("edition").count == 1)
        #expect(try fixture.store.files().first?.tags == ["work", "to read"])

        try LibraryIndexer.update(fixture.store, onProgress: { _, _ in reads += 1 })
        #expect(reads == 1)
    }

    @Test("A disconnected folder keeps its files; removing a folder forgets them")
    func folders() throws {
        let fixture = try Fixture()
        try fixture.write("a.pdf", ["text"])
        try LibraryIndexer.update(fixture.store)
        let away = fixture.folder.appendingPathExtension("away")
        try FileManager.default.moveItem(at: fixture.folder, to: away)
        try LibraryIndexer.update(fixture.store)
        #expect(try fixture.names() == ["a.pdf"])
        try FileManager.default.moveItem(at: away, to: fixture.folder)

        try fixture.store.removeFolder(try #require(try fixture.store.folders().first))
        #expect(try fixture.store.files().isEmpty)
        #expect(try fixture.store.search("text").isEmpty)
    }
}
