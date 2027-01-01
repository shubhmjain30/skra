import AppKit
import PDFKit
@testable import Skra
import SkraCore
import Testing

extension AppTests {
    private func wait(until condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(condition())
    }

    @Test("The library indexes a folder, shows progress and tags, and opens a search result on its page")
    func library() async throws {
        let fixture = try DocumentFixture(pages: ["one", "two", "the needle is here", "four"])
        try DocumentFixture.writePDF(["other"], to: fixture.directory.appendingPathComponent("other.pdf"))
        let path = try #require(
            try fixture.fileURL.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
        )
        var opened: (url: URL, hit: LibraryHit?)?
        let model = LibraryViewModel(library: try LibraryStore(databaseURL: nil), store: fixture.store) {
            opened = ($0, $1)
        }
        model.addFolder(fixture.directory)
        try await wait { model.entries.count == 2 && !model.isIndexing }

        let file = try #require(model.entries.first { $0.file.path == path }?.file)
        model.editTags(of: file)
        model.tagDraft = "thesis, , urgent"
        model.saveTags()
        model.query = "thesis"
        #expect(model.visibleEntries.map(\.file.id) == [file.id])

        model.query = "needle"
        try await wait { model.hits.count == 1 }
        let hit = try #require(model.hits.first)
        #expect(hit.pageIndex == 2)
        model.onOpen(URL(fileURLWithPath: hit.file.path), hit)
        #expect(opened?.hit == hit)

        let controller = try fixture.open(URL(fileURLWithPath: path))
        controller.presentAndRestoreScrollPosition()
        controller.showSearchResult(pageIndex: hit.pageIndex, text: hit.matchedText)
        try await wait { controller.searchModel.matches.count == 1 }
        #expect(try pdfView(of: controller).currentSelection?.string == "needle")
        controller.flushReadingStateSync()
        controller.close()

        model.reload()
        model.query = ""
        #expect(model.visibleEntries.first?.file.id == file.id)
        #expect(model.visibleEntries.map { $0.progress != nil } == [true, false])

        model.isRegex = true
        model.query = "(a"
        try await wait { model.errorMessage != nil }
        model.query = "ne+dle"
        try await wait { model.hits.count == 1 && model.errorMessage == nil }

        let answer = clicking("Stop Watching") {
            model.removeFolder(model.folders[0])
            return true
        }
        #expect(answer.alertText?.contains("tags") == true)
        #expect(model.entries.isEmpty)
    }
}
