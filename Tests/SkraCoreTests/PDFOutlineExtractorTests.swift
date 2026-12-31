import CoreGraphics
import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("PDFOutlineExtractor Tests")
struct PDFOutlineExtractorTests {
    private func makeBlankPDF(pageCount: Int) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        for _ in 0..<pageCount {
            ctx.beginPDFPage(nil)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return try #require(PDFDocument(data: data as Data))
    }

    @Test("Constants match specification and empty/outline-less documents return empty list")
    func constantsAndEmptyDocuments() throws {
        #expect(PDFOutlineExtractor.maxOutlineDepth == 32)
        #expect(PDFOutlineExtractor.maxValidCoordinateMagnitude == 1e7)
        #expect(ReadingProgressCalculator.maxOutlineDepth == PDFOutlineExtractor.maxOutlineDepth)

        #expect(PDFOutlineExtractor.extract(from: PDFDocument()).isEmpty)

        let noOutlineDoc = try makeBlankPDF(pageCount: 3)
        #expect(PDFOutlineExtractor.extract(from: noOutlineDoc).isEmpty)

        noOutlineDoc.outlineRoot = PDFOutline()
        #expect(PDFOutlineExtractor.extract(from: noOutlineDoc).isEmpty)
    }

    @Test("Container nodes (nil destination, blank label, URL action, foreign page) preserve child subtrees with deterministic IDs and preOrderIndex")
    func containerNodesPreserveChildSubtrees() throws {
        let doc = try makeBlankPDF(pageCount: 10)
        let foreignDoc = try makeBlankPDF(pageCount: 2)
        let root = PDFOutline()

        // 1. Destination-less container node (e.g. \part) with valid child and grandchild
        let part1 = PDFOutline()
        part1.label = "Part I"

        let ch1 = PDFOutline()
        ch1.label = "  Chapter 1 \n\t "
        ch1.destination = PDFDestination(page: try #require(doc.page(at: 1)), at: CGPoint(x: 72, y: 680))

        let sec11 = PDFOutline()
        sec11.label = "Section 1.1"
        sec11.action = PDFActionGoTo(destination: PDFDestination(page: try #require(doc.page(at: 2)), at: CGPoint(x: 90, y: 500)))
        ch1.insertChild(sec11, at: 0)
        part1.insertChild(ch1, at: 0)

        // 2. Blank-label container node WITH a destination -> omitted itself, child still emitted!
        let blankContainer = PDFOutline()
        blankContainer.label = "   \t\n  "
        blankContainer.destination = PDFDestination(page: try #require(doc.page(at: 3)), at: CGPoint(x: 10, y: 10))
        let underBlank = PDFOutline()
        underBlank.label = "Under Blank"
        underBlank.destination = PDFDestination(page: try #require(doc.page(at: 4)), at: CGPoint(x: 20, y: 30))
        blankContainer.insertChild(underBlank, at: 0)

        // 3. Nil-label container node -> omitted itself, child still emitted
        let nilLabelContainer = PDFOutline()
        nilLabelContainer.label = nil
        nilLabelContainer.destination = PDFDestination(page: try #require(doc.page(at: 5)), at: .zero)
        let underNilLabel = PDFOutline()
        underNilLabel.label = "Under Nil Label"
        underNilLabel.destination = PDFDestination(page: try #require(doc.page(at: 5)), at: CGPoint(x: 0, y: 100))
        nilLabelContainer.insertChild(underNilLabel, at: 0)

        // 4. Non-GoTo URL action container -> omitted itself, valid child emitted
        let urlContainer = PDFOutline()
        urlContainer.label = "External Link"
        urlContainer.action = PDFActionURL(url: try #require(URL(string: "https://example.com")))
        let underURL = PDFOutline()
        underURL.label = "Under URL"
        underURL.destination = PDFDestination(page: try #require(doc.page(at: 6)), at: CGPoint(x: 15, y: 25))
        urlContainer.insertChild(underURL, at: 0)

        // 5. Foreign-document page destination container -> omitted itself, valid child emitted
        let foreignContainer = PDFOutline()
        foreignContainer.label = "Foreign Page"
        foreignContainer.destination = PDFDestination(page: try #require(foreignDoc.page(at: 0)), at: .zero)
        let underForeign = PDFOutline()
        underForeign.label = "Under Foreign"
        underForeign.destination = PDFDestination(page: try #require(doc.page(at: 7)), at: CGPoint(x: 30, y: 40))
        foreignContainer.insertChild(underForeign, at: 0)

        // 6. Top-level node using PDFActionGoTo directly
        let actionGoToNode = PDFOutline()
        actionGoToNode.label = "Action GoTo Top"
        actionGoToNode.action = PDFActionGoTo(destination: PDFDestination(page: try #require(doc.page(at: 8)), at: CGPoint(x: 100, y: 200)))

        root.insertChild(part1, at: 0)
        root.insertChild(blankContainer, at: 1)
        root.insertChild(nilLabelContainer, at: 2)
        root.insertChild(urlContainer, at: 3)
        root.insertChild(foreignContainer, at: 4)
        root.insertChild(actionGoToNode, at: 5)
        doc.outlineRoot = root

        let items = PDFOutlineExtractor.extract(from: doc)
        #expect(items == [
            OutlineItem(id: "outline-0", title: "Chapter 1", pageIndex: 1, pointX: 72, pointY: 680, depth: 2, preOrderIndex: 0),
            OutlineItem(id: "outline-1", title: "Section 1.1", pageIndex: 2, pointX: 90, pointY: 500, depth: 3, preOrderIndex: 1),
            OutlineItem(id: "outline-2", title: "Under Blank", pageIndex: 4, pointX: 20, pointY: 30, depth: 2, preOrderIndex: 2),
            OutlineItem(id: "outline-3", title: "Under Nil Label", pageIndex: 5, pointX: 0, pointY: 100, depth: 2, preOrderIndex: 3),
            OutlineItem(id: "outline-4", title: "Under URL", pageIndex: 6, pointX: 15, pointY: 25, depth: 2, preOrderIndex: 4),
            OutlineItem(id: "outline-5", title: "Under Foreign", pageIndex: 7, pointX: 30, pointY: 40, depth: 2, preOrderIndex: 5),
            OutlineItem(id: "outline-6", title: "Action GoTo Top", pageIndex: 8, pointX: 100, pointY: 200, depth: 1, preOrderIndex: 6)
        ])
    }

    @Test("Depth cap 32 emits depth 1...32 and omits depth 33+, including through container nodes")
    func depthCapAt32() throws {
        let doc = try makeBlankPDF(pageCount: 5)
        let root = PDFOutline()

        // Branch 1: valid nodes at depths 1...35
        let top = PDFOutline()
        top.label = "D1"
        top.destination = PDFDestination(page: try #require(doc.page(at: 0)), at: .zero)
        var cursor = top
        for depth in 2...35 {
            let child = PDFOutline()
            child.label = "D\(depth)"
            child.destination = PDFDestination(page: try #require(doc.page(at: 1)), at: .zero)
            cursor.insertChild(child, at: 0)
            cursor = child
        }
        root.insertChild(top, at: 0)

        // Branch 2: destination-less container chain depths 1...31, valid node at depth 32, valid node at depth 33
        let containerTop = PDFOutline()
        containerTop.label = "C1"
        var cCursor = containerTop
        for depth in 2...31 {
            let container = PDFOutline()
            container.label = "C\(depth)"
            cCursor.insertChild(container, at: 0)
            cCursor = container
        }
        let leaf32 = PDFOutline()
        leaf32.label = "ContainerLeaf32"
        leaf32.destination = PDFDestination(page: try #require(doc.page(at: 2)), at: .zero)
        let leaf33 = PDFOutline()
        leaf33.label = "ContainerLeaf33"
        leaf33.destination = PDFDestination(page: try #require(doc.page(at: 3)), at: .zero)
        leaf32.insertChild(leaf33, at: 0)
        cCursor.insertChild(leaf32, at: 0)
        root.insertChild(containerTop, at: 1)

        doc.outlineRoot = root

        let items = PDFOutlineExtractor.extract(from: doc)
        #expect(items.count == 33) // D1...D32 + ContainerLeaf32

        let branch1 = Array(items.prefix(32))
        #expect(branch1.map(\.depth) == Array(1...32))
        #expect(branch1.first?.title == "D1")
        #expect(branch1.last?.title == "D32")
        #expect(!items.contains(where: { $0.title == "D33" || $0.title == "D34" || $0.title == "D35" }))

        let lastItem = try #require(items.last)
        #expect(lastItem.title == "ContainerLeaf32")
        #expect(lastItem.depth == 32)
        #expect(lastItem.preOrderIndex == 32)
        #expect(lastItem.id == "outline-32")
        #expect(!items.contains(where: { $0.title == "ContainerLeaf33" }))
    }

    @Test("Independent X/Y kPDFDestinationUnspecifiedValue, magnitude >= 1e7, and non-finite coordinate sanitization")
    func independentCoordinateSanitization() throws {
        let doc = try makeBlankPDF(pageCount: 2)
        let page0 = try #require(doc.page(at: 0))
        let root = PDFOutline()

        let unspec = kPDFDestinationUnspecifiedValue
        let cases: [(String, CGPoint, Double?, Double?)] = [
            ("BothValid", CGPoint(x: -50.5, y: 742.25), -50.5, 742.25),
            ("UnspecXOnly", CGPoint(x: unspec, y: 512.0), nil, 512.0),
            ("UnspecYOnly", CGPoint(x: 88.0, y: unspec), 88.0, nil),
            ("BothUnspec", CGPoint(x: unspec, y: unspec), nil, nil),
            ("HugeXBoundary", CGPoint(x: 1e7, y: 100.0), nil, 100.0),
            ("NegHugeYBoundary", CGPoint(x: 100.0, y: -1e7), 100.0, nil),
            ("JustUnderBoundary", CGPoint(x: 9_999_999.0, y: -9_999_999.0), 9_999_999.0, -9_999_999.0),
            ("NaNXValidY", CGPoint(x: CGFloat.nan, y: 42.0), nil, 42.0),
            ("ValidXInfY", CGPoint(x: 42.0, y: CGFloat.infinity), 42.0, nil),
            ("NegInfXNaNY", CGPoint(x: -CGFloat.infinity, y: CGFloat.nan), nil, nil)
        ]

        #expect(!cases.isEmpty)
        for (idx, testCase) in cases.enumerated() {
            let node = PDFOutline()
            node.label = testCase.0
            node.destination = PDFDestination(page: page0, at: testCase.1)
            root.insertChild(node, at: idx)
        }
        doc.outlineRoot = root

        let items = PDFOutlineExtractor.extract(from: doc)
        #expect(items.count == cases.count)
        for (item, expected) in zip(items, cases) {
            #expect(item.title == expected.0)
            #expect(item.pointX == expected.2)
            #expect(item.pointY == expected.3)
        }
    }

    @Test("Parity with ReadingProgressCalculator and ReadingProgressIndex including destination-less containers and PDFActionGoTo")
    func parityWithReadingProgressCalculator() throws {
        let doc = try makeBlankPDF(pageCount: 12)
        let root = PDFOutline()

        // Container node with no destination wrapping Chapter 1 (page 1) and Section 1.1 (page 3 via PDFActionGoTo)
        let part = PDFOutline()
        part.label = "Part I"

        let ch1 = PDFOutline()
        ch1.label = "Chapter 1"
        ch1.destination = PDFDestination(page: try #require(doc.page(at: 1)), at: CGPoint(x: kPDFDestinationUnspecifiedValue, y: 700))

        let sec11 = PDFOutline()
        sec11.label = "Section 1.1"
        sec11.action = PDFActionGoTo(destination: PDFDestination(page: try #require(doc.page(at: 3)), at: CGPoint(x: 72, y: kPDFDestinationUnspecifiedValue)))
        ch1.insertChild(sec11, at: 0)
        part.insertChild(ch1, at: 0)

        // Two headings on the same page 6: later preOrderIndex wins
        let ch2 = PDFOutline()
        ch2.label = "Chapter 2"
        ch2.destination = PDFDestination(page: try #require(doc.page(at: 6)), at: .zero)
        let sec21 = PDFOutline()
        sec21.label = "Section 2.1"
        sec21.action = PDFActionGoTo(destination: PDFDestination(page: try #require(doc.page(at: 6)), at: .zero))
        ch2.insertChild(sec21, at: 0)

        root.insertChild(part, at: 0)
        root.insertChild(ch2, at: 1)
        doc.outlineRoot = root

        let extracted = PDFOutlineExtractor.extract(from: doc)
        #expect(extracted.map(\.title) == ["Chapter 1", "Section 1.1", "Chapter 2", "Section 2.1"])

        let index = ReadingProgressIndex(document: doc)
        for pageIdx in 0..<doc.pageCount {
            let expectedTitle = extracted
                .filter { $0.pageIndex <= pageIdx }
                .max { lhs, rhs in
                    if lhs.pageIndex != rhs.pageIndex {
                        return lhs.pageIndex < rhs.pageIndex
                    }
                    return lhs.preOrderIndex < rhs.preOrderIndex
                }?
                .title

            let calcSnap = try #require(ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: pageIdx))
            let indexSnap = try #require(index.snapshot(currentPageIndex: pageIdx))
            #expect(calcSnap.chapterTitle == expectedTitle)
            #expect(indexSnap.chapterTitle == expectedTitle)
            #expect(calcSnap == indexSnap)
        }
    }
}
