import CoreGraphics
import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("MarginCropEngine Tests")
struct MarginCropEngineTests {
    private struct PageSpec {
        var mediaBox: CGRect = CGRect(x: 0, y: 0, width: 600, height: 800)
        var backgroundGray: CGFloat? = nil
        var inkBlocks: [(rect: CGRect, gray: CGFloat)] = []
        var cropBox: CGRect? = nil
        var rotation: Int = 0
    }

    private func makePDFDocument(pages: [PageSpec]) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        var firstBox = pages.first?.mediaBox ?? CGRect(x: 0, y: 0, width: 600, height: 800)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &firstBox, nil))

        for spec in pages {
            var box = spec.mediaBox
            let pageInfo: [CFString: Any] = [
                kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)
            ]
            ctx.beginPDFPage(pageInfo as CFDictionary)
            if let bg = spec.backgroundGray {
                ctx.setFillColor(gray: bg, alpha: 1.0)
                ctx.fill(spec.mediaBox)
            }
            for block in spec.inkBlocks {
                ctx.setFillColor(gray: block.gray, alpha: 1.0)
                ctx.fill(block.rect)
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()

        let doc = try #require(PDFDocument(data: data as Data))
        for (idx, spec) in pages.enumerated() {
            if let page = doc.page(at: idx) {
                if let crop = spec.cropBox {
                    page.setBounds(crop, for: .cropBox)
                }
                if spec.rotation != 0 {
                    page.rotation = spec.rotation
                }
            }
        }
        return doc
    }

    private func expectRectApproxEqual(_ actual: CGRect, _ expected: CGRect, tolerance: CGFloat = 5.0) {
        #expect(abs(actual.origin.x - expected.origin.x) <= tolerance)
        #expect(abs(actual.origin.y - expected.origin.y) <= tolerance)
        #expect(abs(actual.size.width - expected.size.width) <= tolerance)
        #expect(abs(actual.size.height - expected.size.height) <= tolerance)
    }

    private func expectInvalidInput(field expectedField: String, _ body: () throws -> some Any) {
        do {
            _ = try body()
            Issue.record("Expected SkraError.invalidInput(field: \(expectedField))")
        } catch let error as SkraError {
            if case .invalidInput(let field, let reason) = error {
                #expect(field == expectedField)
                #expect(!reason.isEmpty)
            } else {
                Issue.record("Expected invalidInput(field: \(expectedField)), got \(error)")
            }
        } catch {
            Issue.record("Expected SkraError, got \(error)")
        }
    }

    @Test("Max render dimension constant matches specification")
    func maxRenderDimensionConstant() {
        #expect(MarginCropEngine.maxRenderDimensionPixels == 1024)
    }

    @Test("detectInkBounds returns nil for transparent and blank white pages and filters isolated dust clusters")
    func blankPagesAndDustFiltering() throws {
        let engine = MarginCropEngine()

        let transparentDoc = try makePDFDocument(pages: [PageSpec()])
        let transparentPage = try #require(transparentDoc.page(at: 0))
        #expect(try engine.detectInkBounds(on: transparentPage) == nil)

        let whiteDoc = try makePDFDocument(pages: [PageSpec(backgroundGray: 1.0)])
        let whitePage = try #require(whiteDoc.page(at: 0))
        #expect(try engine.detectInkBounds(on: whitePage) == nil)

        let dustOnlyDoc = try makePDFDocument(pages: [
            PageSpec(inkBlocks: [(CGRect(x: 20, y: 20, width: 1, height: 1), 0.0)])
        ])
        let dustOnlyPage = try #require(dustOnlyDoc.page(at: 0))
        #expect(try engine.detectInkBounds(on: dustOnlyPage) == nil)

        let expectedContent = CGRect(x: 120, y: 160, width: 360, height: 480)
        let dustyContentDoc = try makePDFDocument(pages: [
            PageSpec(inkBlocks: [
                (CGRect(x: 15, y: 15, width: 1, height: 1), 0.0),
                (expectedContent, 0.0)
            ])
        ])
        let dustyPage = try #require(dustyContentDoc.page(at: 0))
        let rawDetected = try engine.detectInkBounds(on: dustyPage)
        let detected = try #require(rawDetected)
        expectRectApproxEqual(detected, expectedContent, tolerance: 4.0)

        let customThresholdDoc = try makePDFDocument(pages: [
            PageSpec(inkBlocks: [
                (CGRect(x: 40, y: 40, width: 100, height: 100), 0.80),
                (CGRect(x: 200, y: 250, width: 150, height: 200), 0.0)
            ])
        ])
        let customPage = try #require(customThresholdDoc.page(at: 0))
        let rawStrict = try engine.detectInkBounds(
            on: customPage,
            renderDPI: 72.0,
            luminanceThreshold: 120,
            minClusterPixels: 10
        )
        let strictDetected = try #require(rawStrict)
        expectRectApproxEqual(strictDetected, CGRect(x: 200, y: 250, width: 150, height: 200), tolerance: 4.0)
    }

    @Test("detectInkBounds maps rotated pages and non-zero cropBox origins back to PDF page coordinates")
    func rotatedAndOffsetCropBoxMapping() throws {
        let engine = MarginCropEngine()
        let asymmetricInk = CGRect(x: 100, y: 210, width: 240, height: 320)

        for rot in [0, 90, 180, 270] {
            let doc = try makePDFDocument(pages: [
                PageSpec(
                    mediaBox: CGRect(x: 0, y: 0, width: 600, height: 800),
                    inkBlocks: [(asymmetricInk, 0.0)],
                    rotation: rot
                )
            ])
            let page = try #require(doc.page(at: 0))
            let rawBounds = try engine.detectInkBounds(on: page)
            let bounds = try #require(rawBounds)
            expectRectApproxEqual(bounds, asymmetricInk, tolerance: 5.0)
        }

        let offsetInk = CGRect(x: 150, y: 200, width: 300, height: 380)
        let offsetDoc = try makePDFDocument(pages: [
            PageSpec(
                mediaBox: CGRect(x: 0, y: 0, width: 700, height: 900),
                inkBlocks: [(offsetInk, 0.0)],
                cropBox: CGRect(x: 50, y: 80, width: 600, height: 700)
            )
        ])
        let offsetPage = try #require(offsetDoc.page(at: 0))
        let rawOffsetBounds = try engine.detectInkBounds(on: offsetPage)
        let offsetBounds = try #require(rawOffsetBounds)
        expectRectApproxEqual(offsetBounds, offsetInk, tolerance: 5.0)
    }

    @Test("detectInkBounds handles 1024x1024 full-bleed dark page via iterative BFS without stack overflow")
    func denseDarkPageIterativeBFSNoStackOverflow() throws {
        let engine = MarginCropEngine()
        let fullRect = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let denseDoc = try makePDFDocument(pages: [
            PageSpec(
                mediaBox: fullRect,
                backgroundGray: 0.05
            )
        ])
        let page = try #require(denseDoc.page(at: 0))

        let detected = try engine.detectInkBounds(on: page, renderDPI: 144.0)
        let unwrapped = try #require(detected)
        expectRectApproxEqual(unwrapped, fullRect, tolerance: 3.0)
    }

    @Test("detectInkBounds validates renderDPI, minClusterPixels, and empty cropBox")
    func detectInkBoundsValidation() throws {
        let engine = MarginCropEngine()
        let doc = try makePDFDocument(pages: [
            PageSpec(inkBlocks: [(CGRect(x: 100, y: 100, width: 200, height: 200), 0.0)])
        ])
        let page = try #require(doc.page(at: 0))

        #expect(try engine.detectInkBounds(on: page, renderDPI: 300.0, minClusterPixels: 1) != nil)

        for badDPI in [0.0, -72.0, 300.1, Double.nan, Double.infinity, -Double.infinity] {
            expectInvalidInput(field: "renderDPI") {
                try engine.detectInkBounds(on: page, renderDPI: badDPI)
            }
        }

        for badMin in [0, -1, -100] {
            expectInvalidInput(field: "minClusterPixels") {
                try engine.detectInkBounds(on: page, minClusterPixels: badMin)
            }
        }

        final class EmptyCropBoxMarginPage: PDFPage {
            override func bounds(for box: PDFDisplayBox) -> CGRect { .zero }
        }
        let emptyPage = EmptyCropBoxMarginPage()
        #expect(emptyPage.bounds(for: .cropBox).isEmpty)
        do {
            _ = try engine.detectInkBounds(on: emptyPage)
            Issue.record("Expected SkraError.renderFailed for empty cropBox")
        } catch let error as SkraError {
            if case .renderFailed = error {
                // expected
            } else {
                Issue.record("Expected SkraError.renderFailed, got \(error)")
            }
        }
    }

    @Test("computeCropPlan separates odd/even gutters, deterministically samples pages, and validates inputs")
    func computeCropPlanParitySamplingAndValidation() throws {
        let engine = MarginCropEngine()

        let oddInk = CGRect(x: 120, y: 100, width: 400, height: 600)
        let evenInk = CGRect(x: 80, y: 100, width: 400, height: 600)
        var specs: [PageSpec] = []
        for idx in 0..<6 {
            specs.append(PageSpec(inkBlocks: [(idx % 2 == 0 ? oddInk : evenInk, 0.0)]))
        }
        let doc6 = try makePDFDocument(pages: specs)

        let plan = try engine.computeCropPlan(for: doc6, maxSamplePagesPerParity: 10, paddingFraction: 0.05)
        #expect(plan.sampledPageIndices == [0, 1, 2, 3, 4, 5])
        #expect(plan.paddingFraction == 0.05)

        let oddBox = try #require(plan.oddPageCropBox)
        let evenBox = try #require(plan.evenPageCropBox)
        expectRectApproxEqual(oddBox, CGRect(x: 90, y: 60, width: 460, height: 680), tolerance: 6.0)
        expectRectApproxEqual(evenBox, CGRect(x: 50, y: 60, width: 460, height: 680), tolerance: 6.0)
        #expect(oddBox.minX > evenBox.minX + 30)

        let doc12 = try makePDFDocument(pages: Array(repeating: PageSpec(inkBlocks: [(oddInk, 0.0)]), count: 12))
        let sampledPlan3 = try engine.computeCropPlan(for: doc12, maxSamplePagesPerParity: 3, paddingFraction: 0.0)
        #expect(sampledPlan3.sampledPageIndices == [0, 1, 4, 5, 10, 11])

        let sampledPlan1 = try engine.computeCropPlan(for: doc12, maxSamplePagesPerParity: 1, paddingFraction: 0.0)
        #expect(sampledPlan1.sampledPageIndices == [0, 1])

        let doc1 = try makePDFDocument(pages: [PageSpec(inkBlocks: [(oddInk, 0.0)])])
        let singlePagePlan = try engine.computeCropPlan(for: doc1)
        #expect(singlePagePlan.sampledPageIndices == [0])
        #expect(singlePagePlan.oddPageCropBox != nil)
        #expect(singlePagePlan.evenPageCropBox == nil)

        expectInvalidInput(field: "document") {
            try engine.computeCropPlan(for: PDFDocument())
        }
        expectInvalidInput(field: "maxSamplePagesPerParity") {
            try engine.computeCropPlan(for: doc6, maxSamplePagesPerParity: 0)
        }
        for badPad in [-0.01, 0.45, 0.9, Double.nan, Double.infinity, -Double.infinity] {
            expectInvalidInput(field: "paddingFraction") {
                try engine.computeCropPlan(for: doc6, paddingFraction: badPad)
            }
        }
    }

    @Test("applyCropPlan returns exact original cropBoxes, skips tiny/disjoint intersections, and restoreOriginalCropBoxes restores cleanly")
    func applyAndRestoreCropPlan() throws {
        let engine = MarginCropEngine()
        let orig0 = CGRect(x: 0, y: 0, width: 600, height: 800)
        let orig1 = CGRect(x: 10, y: 20, width: 580, height: 760)
        let orig2 = CGRect(x: 0, y: 0, width: 600, height: 800)

        let doc = try makePDFDocument(pages: [
            PageSpec(mediaBox: orig0, cropBox: orig0),
            PageSpec(mediaBox: orig0, cropBox: orig1),
            PageSpec(mediaBox: orig2, cropBox: orig2)
        ])

        let targetOdd = CGRect(x: 80, y: 90, width: 440, height: 620)
        let targetEven = CGRect(x: 60, y: 90, width: 440, height: 620)
        let plan = MarginCropPlan(
            oddPageCropBox: targetOdd,
            evenPageCropBox: targetEven,
            sampledPageIndices: [0, 1, 2],
            paddingFraction: 0.05
        )

        let savedOriginals = engine.applyCropPlan(plan, to: doc)
        #expect(savedOriginals.count == 3)
        expectRectApproxEqual(try #require(savedOriginals[0]), orig0, tolerance: 0.5)
        expectRectApproxEqual(try #require(savedOriginals[1]), orig1, tolerance: 0.5)
        expectRectApproxEqual(try #require(savedOriginals[2]), orig2, tolerance: 0.5)

        let p0 = try #require(doc.page(at: 0))
        let p1 = try #require(doc.page(at: 1))
        let p2 = try #require(doc.page(at: 2))
        expectRectApproxEqual(p0.bounds(for: .cropBox), targetOdd, tolerance: 0.5)
        expectRectApproxEqual(p1.bounds(for: .cropBox), targetEven, tolerance: 0.5)
        expectRectApproxEqual(p2.bounds(for: .cropBox), targetOdd, tolerance: 0.5)

        var withExtraKeys = savedOriginals
        withExtraKeys[-1] = CGRect(x: 0, y: 0, width: 100, height: 100)
        withExtraKeys[99] = CGRect(x: 0, y: 0, width: 100, height: 100)
        engine.restoreOriginalCropBoxes(withExtraKeys, on: doc)

        expectRectApproxEqual(p0.bounds(for: .cropBox), orig0, tolerance: 0.5)
        expectRectApproxEqual(p1.bounds(for: .cropBox), orig1, tolerance: 0.5)
        expectRectApproxEqual(p2.bounds(for: .cropBox), orig2, tolerance: 0.5)

        let disjointPlan = MarginCropPlan(
            oddPageCropBox: CGRect(x: 5000, y: 5000, width: 200, height: 200),
            evenPageCropBox: CGRect(x: 0, y: 0, width: 0.5, height: 0.5),
            sampledPageIndices: [0, 1],
            paddingFraction: 0.0
        )
        let skippedOriginals = engine.applyCropPlan(disjointPlan, to: doc)
        #expect(skippedOriginals.isEmpty)
        expectRectApproxEqual(p0.bounds(for: .cropBox), orig0, tolerance: 0.5)
        expectRectApproxEqual(p1.bounds(for: .cropBox), orig1, tolerance: 0.5)
    }

    @Test("skipCoverPage excludes full-bleed page 0 cover from odd-page sampling and leaves page 0 uncropped when pageCount > 2")
    func skipCoverPageFullBleedCoverHandling() throws {
        let engine = MarginCropEngine()
        let fullPage = CGRect(x: 0, y: 0, width: 600, height: 800)
        let interiorOddInk = CGRect(x: 120, y: 100, width: 360, height: 600)
        let interiorEvenInk = CGRect(x: 80, y: 100, width: 360, height: 600)

        let bookSpecs: [PageSpec] = [
            PageSpec(mediaBox: fullPage, backgroundGray: 0.1),
            PageSpec(mediaBox: fullPage, inkBlocks: [(interiorEvenInk, 0.0)]),
            PageSpec(mediaBox: fullPage, inkBlocks: [(interiorOddInk, 0.0)]),
            PageSpec(mediaBox: fullPage, inkBlocks: [(interiorEvenInk, 0.0)]),
            PageSpec(mediaBox: fullPage, inkBlocks: [(interiorOddInk, 0.0)])
        ]

        // With skipCoverPage: false (default), full-bleed page 0 pollutes oddPageCropBox to full page.
        let docIncludeCover = try makePDFDocument(pages: bookSpecs)
        let planIncludeCover = try engine.computeCropPlan(
            for: docIncludeCover,
            maxSamplePagesPerParity: 10,
            paddingFraction: 0.05,
            skipCoverPage: false
        )
        #expect(planIncludeCover.skipCoverPage == false)
        #expect(planIncludeCover.sampledPageIndices == [0, 1, 2, 3, 4])
        let unskippedOddBox = try #require(planIncludeCover.oddPageCropBox)
        expectRectApproxEqual(unskippedOddBox, fullPage, tolerance: 6.0)
        let appliedInclude = engine.applyCropPlan(planIncludeCover, to: docIncludeCover)
        #expect(appliedInclude[0] != nil)

        // With skipCoverPage: true on pageCount > 2, page 0 is excluded from sampling and left uncropped,
        // while interior odd pages (2, 4) trim tightly around their ink bounds.
        let docSkipCover = try makePDFDocument(pages: bookSpecs)
        let planSkipCover = try engine.computeCropPlan(
            for: docSkipCover,
            maxSamplePagesPerParity: 10,
            paddingFraction: 0.05,
            skipCoverPage: true
        )
        #expect(planSkipCover.skipCoverPage == true)
        #expect(planSkipCover.sampledPageIndices == [1, 2, 3, 4])
        let skippedOddBox = try #require(planSkipCover.oddPageCropBox)
        let skippedEvenBox = try #require(planSkipCover.evenPageCropBox)
        expectRectApproxEqual(skippedOddBox, CGRect(x: 90, y: 60, width: 420, height: 680), tolerance: 6.0)
        expectRectApproxEqual(skippedEvenBox, CGRect(x: 50, y: 60, width: 420, height: 680), tolerance: 6.0)

        let appliedSkip = engine.applyCropPlan(planSkipCover, to: docSkipCover)
        #expect(appliedSkip[0] == nil)
        #expect(appliedSkip.keys.sorted() == [1, 2, 3, 4])

        let coverPage = try #require(docSkipCover.page(at: 0))
        let page2 = try #require(docSkipCover.page(at: 2))
        expectRectApproxEqual(coverPage.bounds(for: .cropBox), fullPage, tolerance: 0.5)
        expectRectApproxEqual(page2.bounds(for: .cropBox), skippedOddBox, tolerance: 0.5)

        // For 2-page documents (pageCount <= 2), skipCoverPage: true must NOT drop page 0.
        let docTwoPages = try makePDFDocument(pages: [
            PageSpec(mediaBox: fullPage, inkBlocks: [(interiorOddInk, 0.0)]),
            PageSpec(mediaBox: fullPage, inkBlocks: [(interiorEvenInk, 0.0)])
        ])
        let planTwoPages = try engine.computeCropPlan(
            for: docTwoPages,
            paddingFraction: 0.05,
            skipCoverPage: true
        )
        #expect(planTwoPages.skipCoverPage == false)
        #expect(planTwoPages.sampledPageIndices == [0, 1])
        let appliedTwo = engine.applyCropPlan(planTwoPages, to: docTwoPages)
        #expect(appliedTwo[0] != nil)
        #expect(appliedTwo[1] != nil)
    }

    @Test("Pages with other sizes or ink outside the sampled area keep all their content")
    func outlierPagesAreNotCutOff() throws {
        let engine = MarginCropEngine()
        let body = CGRect(x: 100, y: 200, width: 300, height: 400)
        let footnote = CGRect(x: 60, y: 40, width: 80, height: 20)
        let landscape = CGRect(x: 0, y: 0, width: 1200, height: 800)
        var specs = Array(repeating: PageSpec(inkBlocks: [(body, 0.0)]), count: 10)
        specs[2] = PageSpec(inkBlocks: [(body, 0.0), (footnote, 0.0)])
        specs[3] = PageSpec(mediaBox: landscape, inkBlocks: [(CGRect(x: 900, y: 100, width: 200, height: 50), 0.0)])
        let document = try makePDFDocument(pages: specs)

        let plan = try engine.computeCropPlan(for: document, maxSamplePagesPerParity: 2)
        #expect(!plan.sampledPageIndices.contains(2) && !plan.sampledPageIndices.contains(3))
        _ = engine.applyCropPlan(plan, to: document)

        func crop(_ index: Int) throws -> CGRect { try #require(document.page(at: index)).bounds(for: .cropBox) }
        #expect(try crop(2).contains(footnote))
        #expect(try crop(2).contains(body))
        expectRectApproxEqual(try crop(3), landscape, tolerance: 0.5)
        #expect(try crop(4).minY > 100)
    }
}
