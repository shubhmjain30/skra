import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("Document safety tests")
struct DocumentSafetyTests {
    @Test("FileRevision changes when a file is rewritten or replaced, and is nil when it is missing")
    func fileRevision() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skra-revision-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("a.pdf")
        #expect(FileRevision.current(of: file) == nil)

        try Data("one".utf8).write(to: file)
        let first = try #require(FileRevision.current(of: file))
        #expect(FileRevision.current(of: file) == first)

        // Same size and timestamp, different file.
        let other = dir.appendingPathComponent("b.pdf")
        try Data("two".utf8).write(to: other)
        try FileManager.default.setAttributes([.modificationDate: first.modifiedAt], ofItemAtPath: other.path)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: other, to: file)
        #expect(FileRevision.current(of: file) != first)
    }

    @Test("FormEditTracker notices text and checkbox edits on tracked pages until they are saved")
    func formEdits() throws {
        let document = PDFDocument()
        let page = PDFPage()
        document.insert(page, at: 0)

        let text = PDFAnnotation(
            bounds: CGRect(x: 20, y: 20, width: 100, height: 20), forType: .widget, withProperties: nil
        )
        text.widgetFieldType = .text
        text.fieldName = "name"
        page.addAnnotation(text)

        let checkbox = PDFAnnotation(
            bounds: CGRect(x: 20, y: 60, width: 20, height: 20), forType: .widget, withProperties: nil
        )
        checkbox.widgetFieldType = .button
        checkbox.widgetControlType = .checkBoxControl
        checkbox.fieldName = "agree"
        page.addAnnotation(checkbox)

        var tracker = FormEditTracker()
        tracker.trackPage(at: 0, in: document)
        #expect(!tracker.hasChanges(in: document))

        text.widgetStringValue = "Ada"
        tracker.trackPage(at: 0, in: document) // Seeing the page again must not hide the edit.
        #expect(tracker.hasChanges(in: document))
        tracker.markSaved(in: document)
        #expect(!tracker.hasChanges(in: document))

        checkbox.buttonWidgetState = .onState
        #expect(tracker.hasChanges(in: document))
    }

    @Test("Reading data follows a revised document but not an unrelated PDF with the same filename")
    func likelyEarlierVersion() {
        func record(_ pages: Int) -> DocumentRecord {
            DocumentRecord(fingerprint: "f", lastPath: "/r.pdf", title: "report", pageCount: pages, lastOpenedAt: 1)
        }
        #expect(record(40).isLikelyEarlierVersion(ofTitle: "report", pageCount: 48))
        #expect(record(1).isLikelyEarlierVersion(ofTitle: "report", pageCount: 2))
        #expect(!record(5).isLikelyEarlierVersion(ofTitle: "report", pageCount: 2))
        #expect(!record(5).isLikelyEarlierVersion(ofTitle: "other", pageCount: 5))
    }

    @Test("Recent documents lists only the newest record for a path")
    func recentsDeduplicatePaths() throws {
        let store = try SQLiteStore.inMemory()
        for (fingerprint, path, time) in [("old", "/r.pdf", 1), ("new", "/r.pdf", 2), ("x", "/x.pdf", 1)] {
            try store.upsertDocument(DocumentRecord(
                fingerprint: fingerprint, lastPath: path, title: "t", pageCount: 1, lastOpenedAt: Int64(time)
            ))
        }
        #expect(try store.recentDocuments().map(\.document.fingerprint) == ["new", "x"])
        #expect(try store.document(fingerprint: "old") != nil)
    }

    @Test("Only tabs on a disconnected volume count as temporarily unavailable")
    func disconnectedVolume() {
        func isDisconnected(_ path: String) -> Bool {
            OpenTabEntry(windowGroup: 0, tabOrder: 0, fingerprint: "f", filePath: path).isOnDisconnectedVolume
        }
        #expect(isDisconnected("/Volumes/skra-no-such-disk/a.pdf"))
        #expect(!isDisconnected("/Users/nobody/deleted.pdf"))
    }
}
