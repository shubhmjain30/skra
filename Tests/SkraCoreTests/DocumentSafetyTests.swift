import Foundation
import SkraCore
import Testing

@Suite("Document safety tests")
struct DocumentSafetyTests {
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
}
