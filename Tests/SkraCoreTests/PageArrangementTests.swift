import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("PageArrangement tests")
struct PageArrangementTests {
    private func sources(_ arrangement: PageArrangement) -> [ArrangedPage.Source] {
        arrangement.pages.map(\.source)
    }

    @Test("Moving keeps a group together and in order")
    func moving() {
        var plan = PageArrangement(pageCount: 5)
        let ids = plan.pages.map(\.id)
        #expect(plan.isUnchanged)
        plan.move([ids[3], ids[1]], before: ids[0])
        #expect(sources(plan) == [1, 3, 0, 2, 4].map { .original($0) })
        plan.move([ids[1]], before: nil)
        #expect(sources(plan) == [3, 0, 2, 4, 1].map { .original($0) })
        plan.move([ids[3], ids[2]], before: ids[2])
        #expect(sources(plan) == [0, 3, 2, 4, 1].map { .original($0) })

        var nudged = PageArrangement(pageCount: 3)
        let first = nudged.pages[0].id
        nudged.nudge([first], later: false)
        #expect(nudged.isUnchanged)
        nudged.nudge([first], later: true)
        #expect(sources(nudged) == [1, 0, 2].map { .original($0) })
        nudged.nudge([first], later: true)
        nudged.nudge([first], later: true)
        #expect(sources(nudged) == [1, 2, 0].map { .original($0) })
        nudged.nudge([first], later: false)
        #expect(sources(nudged) == [1, 0, 2].map { .original($0) })
    }

    @Test("Deleting, rotating and inserting are tracked, and the last page cannot be deleted")
    func editing() {
        var plan = PageArrangement(pageCount: 3)
        let ids = plan.pages.map(\.id)
        plan.rotate([ids[0]], by: -90)
        #expect(plan.pages[0].rotation == 270)
        #expect(!plan.isUnchanged)
        plan.delete([ids[1]])
        #expect(plan.deletedPageCount == 1)
        plan.insert([.blank, .lined], after: [ids[0]])
        #expect(sources(plan) == [.original(0), .blank, .lined, .original(2)])
        #expect(plan.newIndices == [0: 0, 2: 3])
        plan.delete(Set(plan.pages.map(\.id)))
        #expect(plan.pages.count == 4)
        plan.keepOnly([ids[2]])
        #expect(sources(plan) == [.original(2)])
    }

    @Test("Applying a plan keeps outline entries and links on the right pages after saving")
    func applying() throws {
        let document = try #require(PDFDocument(data: linkedPDF(pageCount: 5)))
        let other = try #require(PDFDocument(data: linkedPDF(pageCount: 2)))
        var plan = PageArrangement(pageCount: 5)
        let ids = plan.pages.map(\.id)
        plan.move([ids[4]], before: ids[0])
        plan.delete([ids[2]])
        plan.rotate([ids[3]], by: 90)
        plan.insert([.lined, .imported(file: 0, page: 1)], after: [ids[1]])
        try document.apply(plan, imports: [other])

        let data = try #require(document.dataRepresentation())
        let saved = try #require(PDFDocument(data: data))
        func text(_ index: Int) -> String { saved.page(at: index)?.string ?? "" }
        #expect((0..<saved.pageCount).map(text) == [
            "Page 5 text", "Page 1 text", "Page 2 text", "", "Page 2 text", "Page 4 text",
        ])
        #expect(saved.page(at: 5)?.rotation == 90)
        #expect(saved.page(at: 3)?.bounds(for: .cropBox).size == CGSize(width: 612, height: 792))

        let outline = try #require(saved.outlineRoot)
        let entries = (0..<outline.numberOfChildren).compactMap { outline.child(at: $0) }
        #expect(entries.map(\.label) == ["Chapter 1", "Chapter 2", "Chapter 4", "Chapter 5"])
        #expect(entries.map { $0.destination?.page.map(saved.index(for:)) } == [1, 2, 5, 0])
        let link = try #require(saved.page(at: 1)?.annotations.first)
        #expect(link.destination?.page.map(saved.index(for:)) == 0)
    }

    @Test("A document that pages came from lasts as long as the one they moved to")
    func keepingSources() {
        weak var source: PDFDocument?
        weak var target: PDFDocument?
        autoreleasepool {
            let document = PDFDocument()
            autoreleasepool {
                let other = PDFDocument()
                source = other
                document.keepAlive([other, document])
            }
            target = document
            #expect(source != nil)
        }
        #expect(source == nil)
        #expect(target == nil)
    }
}
