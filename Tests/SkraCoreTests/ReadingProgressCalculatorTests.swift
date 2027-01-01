import CoreGraphics
import CoreText
import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("ReadingProgressCalculator Tests")
struct ReadingProgressCalculatorTests {
    private func makePDFWithWordCounts(_ wordCountsPerPage: [Int]) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        let font = CTFontCreateWithName("Courier" as CFString, 11.0, nil)
        let vocabulary = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliet"]

        for totalWords in wordCountsPerPage {
            ctx.beginPDFPage(nil)
            if totalWords > 0 {
                ctx.saveGState()
                ctx.setFillColor(gray: 0.0, alpha: 1.0)
                var remaining = totalWords
                var lineIndex = 0
                while remaining > 0 {
                    let lineCount = min(10, remaining)
                    let words = (0..<lineCount).map { vocabulary[$0 % vocabulary.count] }.joined(separator: " ")
                    let attrs: [CFString: Any] = [
                        kCTFontAttributeName: font,
                        kCTForegroundColorFromContextAttributeName: true
                    ]
                    let attrStr = CFAttributedStringCreate(nil, words as CFString, attrs as CFDictionary)!
                    let ctLine = CTLineCreateWithAttributedString(attrStr)
                    ctx.textMatrix = .identity
                    ctx.textPosition = CGPoint(x: 48, y: 740 - CGFloat(lineIndex * 16))
                    CTLineDraw(ctLine, ctx)
                    remaining -= lineCount
                    lineIndex += 1
                }
                ctx.restoreGState()
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()

        return try #require(PDFDocument(data: data as Data))
    }

    @Test("Constants match specification")
    func constantsMatchContract() {
        #expect(ReadingProgressCalculator.maxOutlineDepth == 32)
        #expect(ReadingProgressCalculator.maxWordSamplePages == 32)
    }

    @Test("Returns nil for empty document, out-of-bounds currentPageIndex, or non-positive wordsPerMinute")
    func invalidInputsReturnNil() throws {
        let emptyDoc = PDFDocument()
        #expect(ReadingProgressCalculator.snapshot(for: emptyDoc, currentPageIndex: 0) == nil)

        let doc = try makePDFWithWordCounts([50, 50, 50])
        #expect(ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: -1) == nil)
        #expect(ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: 3) == nil)
        #expect(ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: 99) == nil)
        #expect(ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: 0, wordsPerMinute: 0) == nil)
        #expect(ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: 0, wordsPerMinute: -220) == nil)
    }

    @Test("Single-page and multi-page progressFraction and final-page estimatedMinutesRemaining == 0")
    func progressFractionAndFinalPageZeroMinutes() throws {
        let singleDoc = try makePDFWithWordCounts([0])
        let singleSnap = try #require(ReadingProgressCalculator.snapshot(for: singleDoc, currentPageIndex: 0))
        #expect(singleSnap.currentPageNumber == 1)
        #expect(singleSnap.totalPages == 1)
        #expect(singleSnap.progressFraction == 1.0)
        #expect(singleSnap.chapterTitle == nil)
        #expect(singleSnap.estimatedMinutesRemaining == 0)

        let tenDoc = try makePDFWithWordCounts(Array(repeating: 100, count: 10))
        let firstSnap = try #require(ReadingProgressCalculator.snapshot(for: tenDoc, currentPageIndex: 0))
        #expect(firstSnap.currentPageNumber == 1)
        #expect(firstSnap.totalPages == 10)
        #expect(abs(firstSnap.progressFraction - 0.1) < 1e-9)

        let midSnap = try #require(ReadingProgressCalculator.snapshot(for: tenDoc, currentPageIndex: 4))
        #expect(midSnap.currentPageNumber == 5)
        #expect(abs(midSnap.progressFraction - 0.5) < 1e-9)

        let finalSnap = try #require(ReadingProgressCalculator.snapshot(for: tenDoc, currentPageIndex: 9))
        #expect(finalSnap.currentPageNumber == 10)
        #expect(finalSnap.progressFraction == 1.0)
        #expect(finalSnap.estimatedMinutesRemaining == 0)
    }

    @Test("Resolves chapterTitle maximizing (destinationPageIndex, preOrderIndex), supports destination and PDFActionGoTo, skips blank labels, and caps outline depth at 32")
    func outlineResolutionPriorityActionGoToAndDepthCap() throws {
        let doc = try makePDFWithWordCounts(Array(repeating: 40, count: 20))
        let root = PDFOutline()

        let ch1 = PDFOutline()
        ch1.label = "Chapter 1"
        ch1.destination = PDFDestination(page: try #require(doc.page(at: 1)), at: .zero)

        let sec11 = PDFOutline()
        sec11.label = "Section 1.1"
        sec11.destination = PDFDestination(page: try #require(doc.page(at: 2)), at: .zero)

        let sec12 = PDFOutline()
        sec12.label = "Section 1.2"
        sec12.action = PDFActionGoTo(destination: PDFDestination(page: try #require(doc.page(at: 5)), at: .zero))

        let blankNode = PDFOutline()
        blankNode.label = "   \t  "
        blankNode.destination = PDFDestination(page: try #require(doc.page(at: 7)), at: .zero)

        ch1.insertChild(sec11, at: 0)
        ch1.insertChild(sec12, at: 1)
        ch1.insertChild(blankNode, at: 2)

        let part2 = PDFOutline()
        part2.label = "Part II"
        part2.destination = PDFDestination(page: try #require(doc.page(at: 10)), at: .zero)

        let ch2 = PDFOutline()
        ch2.label = "Chapter 2"
        ch2.action = PDFActionGoTo(destination: PDFDestination(page: try #require(doc.page(at: 10)), at: .zero))
        part2.insertChild(ch2, at: 0)

        let deepRoot = PDFOutline()
        deepRoot.label = "Depth 1"
        deepRoot.destination = PDFDestination(page: try #require(doc.page(at: 15)), at: .zero)
        var parent = deepRoot
        for depth in 2...35 {
            let child = PDFOutline()
            child.label = "Depth \(depth)"
            child.destination = PDFDestination(page: try #require(doc.page(at: 16)), at: .zero)
            parent.insertChild(child, at: 0)
            parent = child
        }

        root.insertChild(ch1, at: 0)
        root.insertChild(part2, at: 1)
        root.insertChild(deepRoot, at: 2)
        doc.outlineRoot = root

        #expect(ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: 0)?.chapterTitle == nil)
        #expect(ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: 1)?.chapterTitle == "Chapter 1")
        #expect(ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: 6)?.chapterTitle == "Section 1.2")
        #expect(ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: 8)?.chapterTitle == "Section 1.2")
        #expect(ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: 12)?.chapterTitle == "Chapter 2")

        let deepTitle = ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: 17)?.chapterTitle
        #expect(deepTitle == "Depth 32")
    }

    @Test("estimatedMinutesRemaining uses exact word counts for <= 32 remaining pages, 32-page deterministic sampling for > 32 pages, and nil for textless pages")
    func estimatedMinutesRemainingExactSampledAndTextless() throws {
        let textlessDoc = try makePDFWithWordCounts([0, 0, 0, 0])
        #expect(ReadingProgressCalculator.snapshot(for: textlessDoc, currentPageIndex: 0)?.estimatedMinutesRemaining == nil)
        #expect(ReadingProgressCalculator.snapshot(for: textlessDoc, currentPageIndex: 3)?.estimatedMinutesRemaining == 0)

        let exactDoc = try makePDFWithWordCounts([999, 110, 120, 130, 100])
        let exactPage1 = try #require(exactDoc.page(at: 1))
        #expect(exactPage1.string?.split(whereSeparator: \.isWhitespace).count == 110)

        let snap230 = try #require(ReadingProgressCalculator.snapshot(for: exactDoc, currentPageIndex: 0, wordsPerMinute: 230))
        #expect(snap230.estimatedMinutesRemaining == 2)

        let snap200 = try #require(ReadingProgressCalculator.snapshot(for: exactDoc, currentPageIndex: 0, wordsPerMinute: 200))
        #expect(snap200.estimatedMinutesRemaining == 3)

        let snapFast = try #require(ReadingProgressCalculator.snapshot(for: exactDoc, currentPageIndex: 3, wordsPerMinute: 1000))
        #expect(snapFast.estimatedMinutesRemaining == 1)

        let sampledDoc = try makePDFWithWordCounts([Int](repeating: 100, count: 64))
        let sampledSnap = try #require(ReadingProgressCalculator.snapshot(
            for: sampledDoc,
            currentPageIndex: 0,
            wordsPerMinute: 200
        ))
        #expect(sampledSnap.estimatedMinutesRemaining == 32)
    }

    @Test("ReadingProgressIndex matches ReadingProgressCalculator.snapshot identically and refreshes after invalidate()")
    func readingProgressIndexParityAndInvalidation() throws {
        // Empty document & invalid parameters
        let emptyIndex = ReadingProgressIndex(document: PDFDocument())
        #expect(emptyIndex.snapshot(currentPageIndex: 0) == nil)

        // Single-page document
        let singleDoc = try makePDFWithWordCounts([120])
        let singleIndex = ReadingProgressIndex(document: singleDoc)
        #expect(singleIndex.snapshot(currentPageIndex: 0) == ReadingProgressCalculator.snapshot(for: singleDoc, currentPageIndex: 0))
        #expect(singleIndex.snapshot(currentPageIndex: -1) == nil)
        #expect(singleIndex.snapshot(currentPageIndex: 1) == nil)
        #expect(singleIndex.snapshot(currentPageIndex: 0, wordsPerMinute: 0) == nil)

        // 48-page document with nested outline (both destination and PDFActionGoTo, same-page ties, depth > 32)
        // exercising both > 32 sampled remaining pages and <= 32 exact remaining pages.
        var counts = [Int](repeating: 0, count: 48)
        for i in 0..<48 {
            counts[i] = (i % 5 == 0) ? 0 : (50 + (i % 4) * 30)
        }
        let doc = try makePDFWithWordCounts(counts)

        let root = PDFOutline()
        let ch1 = PDFOutline()
        ch1.label = "Chapter 1"
        ch1.destination = PDFDestination(page: try #require(doc.page(at: 1)), at: .zero)

        let sec12 = PDFOutline()
        sec12.label = "Section 1.2"
        sec12.action = PDFActionGoTo(destination: PDFDestination(page: try #require(doc.page(at: 5)), at: .zero))
        ch1.insertChild(sec12, at: 0)

        let part2 = PDFOutline()
        part2.label = "Part II"
        part2.destination = PDFDestination(page: try #require(doc.page(at: 10)), at: .zero)
        let ch2 = PDFOutline()
        ch2.label = "Chapter 2"
        ch2.action = PDFActionGoTo(destination: PDFDestination(page: try #require(doc.page(at: 10)), at: .zero))
        part2.insertChild(ch2, at: 0)

        let deepRoot = PDFOutline()
        deepRoot.label = "Depth 1"
        deepRoot.destination = PDFDestination(page: try #require(doc.page(at: 30)), at: .zero)
        var cursor = deepRoot
        for depth in 2...34 {
            let child = PDFOutline()
            child.label = "Depth \(depth)"
            child.destination = PDFDestination(page: try #require(doc.page(at: 35)), at: .zero)
            cursor.insertChild(child, at: 0)
            cursor = child
        }

        root.insertChild(ch1, at: 0)
        root.insertChild(part2, at: 1)
        root.insertChild(deepRoot, at: 2)
        doc.outlineRoot = root

        let index = ReadingProgressIndex(document: doc)
        for pageIdx in 0..<doc.pageCount {
            for wpm in [180, 220, 350] {
                let expected = ReadingProgressCalculator.snapshot(
                    for: doc,
                    currentPageIndex: pageIdx,
                    wordsPerMinute: wpm
                )
                let actual = index.snapshot(currentPageIndex: pageIdx, wordsPerMinute: wpm)
                #expect(actual == expected)
            }
        }

        // Counted separately: no estimate until the counts arrive, then the same one on every page.
        let deferred = ReadingProgressIndex(document: doc)
        #expect(deferred.snapshot(currentPageIndex: 3, countingWords: false)?.estimatedMinutesRemaining == nil)
        #expect(deferred.snapshot(currentPageIndex: 3, countingWords: false)?.chapterTitle == "Chapter 1")
        deferred.setWordCounts(ReadingProgressCalculator.wordCounts(in: doc))
        for pageIdx in 0..<doc.pageCount {
            #expect(deferred.snapshot(currentPageIndex: pageIdx, countingWords: false)
                == index.snapshot(currentPageIndex: pageIdx))
        }

        // Repeat query to confirm cached path remains identical
        #expect(index.snapshot(currentPageIndex: 12, wordsPerMinute: 220)?.chapterTitle == "Chapter 2")
        #expect(index.snapshot(currentPageIndex: 40, wordsPerMinute: 220)?.chapterTitle == "Depth 32")

        // Mutate outline and confirm invalidate() refreshes cached entries
        let updatedRoot = PDFOutline()
        let updatedChapter = PDFOutline()
        updatedChapter.label = "Revised Chapter"
        updatedChapter.destination = PDFDestination(page: try #require(doc.page(at: 10)), at: .zero)
        updatedRoot.insertChild(updatedChapter, at: 0)
        doc.outlineRoot = updatedRoot

        #expect(index.snapshot(currentPageIndex: 12, wordsPerMinute: 220)?.chapterTitle == "Chapter 2")
        index.invalidate()
        #expect(index.snapshot(currentPageIndex: 12, wordsPerMinute: 220)?.chapterTitle == "Revised Chapter")
        #expect(
            index.snapshot(currentPageIndex: 12, wordsPerMinute: 220)
                == ReadingProgressCalculator.snapshot(for: doc, currentPageIndex: 12, wordsPerMinute: 220)
        )
    }
}
