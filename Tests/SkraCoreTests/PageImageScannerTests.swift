import AppKit
import CoreGraphics
import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("PageImageScanner Tests")
struct PageImageScannerTests {
    private func makeTestCGImage(width: Int = 32, height: Int = 32) throws -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: 0.8, green: 0.3, blue: 0.2, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    private func makePDFPageWithImages(
        pageSize: CGSize = CGSize(width: 612, height: 792),
        imageRects: [CGRect],
        drawVectorBox: Bool = false
    ) throws -> PDFPage {
        let cgImage = try makeTestCGImage()
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        var mediaBox = CGRect(origin: .zero, size: pageSize)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        ctx.beginPDFPage(nil)
        if drawVectorBox {
            ctx.setFillColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1.0)
            ctx.fill(CGRect(x: 40, y: 600, width: 300, height: 40))
        }
        for rect in imageRects {
            ctx.draw(cgImage, in: rect)
        }
        ctx.endPDFPage()
        ctx.closePDF()

        let doc = try #require(PDFDocument(data: data as Data))
        return try #require(doc.page(at: 0))
    }

    private func buildRawPDFDocument(objects: [(Int, Data)]) throws -> PDFDocument {
        var pdf = Data("%PDF-1.4\n".utf8)
        var offsets: [Int: Int] = [:]

        for (objNum, objBody) in objects {
            offsets[objNum] = pdf.count
            pdf.append(Data("\(objNum) 0 obj\n".utf8))
            pdf.append(objBody)
            pdf.append(Data("\nendobj\n".utf8))
        }

        let maxObj = (objects.map(\.0).max() ?? 0) + 1
        let xrefOffset = pdf.count
        pdf.append(Data("xref\n0 \(maxObj)\n".utf8))
        pdf.append(Data("0000000000 65535 f \n".utf8))
        for i in 1..<maxObj {
            let off = offsets[i] ?? 0
            pdf.append(Data(String(format: "%010d 00000 n \n", off).utf8))
        }
        pdf.append(Data("trailer\n<< /Size \(maxObj) /Root 1 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return try #require(PDFDocument(data: pdf))
    }

    private func rawStreamObject(dictEntries: String, streamBytes: Data) -> Data {
        var out = Data("<< \(dictEntries) /Length \(streamBytes.count) >>\nstream\n".utf8)
        out.append(streamBytes)
        out.append(Data("\nendstream".utf8))
        return out
    }

    private func expectRectApproxEqual(_ actual: CGRect, _ expected: CGRect, tolerance: CGFloat = 1.0) {
        #expect(abs(actual.origin.x - expected.origin.x) <= tolerance)
        #expect(abs(actual.origin.y - expected.origin.y) <= tolerance)
        #expect(abs(actual.size.width - expected.size.width) <= tolerance)
        #expect(abs(actual.size.height - expected.size.height) <= tolerance)
    }

    @Test("Constants and PageCacheKey Hashable semantics match contract")
    func constantsAndCacheKey() {
        #expect(PageImageScanner.maxFormRecursionDepth == 8)
        #expect(PageImageScanner.minimumImageDimensionPoints == 16.0)

        let k1 = PageCacheKey(documentKey: "fp1", pageIndex: 2)
        let k2 = PageCacheKey(documentKey: "fp1", pageIndex: 2)
        let k3 = PageCacheKey(documentKey: "fp1", pageIndex: 3)
        #expect(k1 == k2)
        #expect(k1 != k3)
        let set: Set<PageCacheKey> = [k1, k2, k3]
        #expect(set.count == 2)
    }

    @Test("Detects embedded raster images in page space and falls back cleanly when page.pageRef == nil")
    func detectsEmbeddedImagesAndImageBackedPageFallback() throws {
        let scanner = PageImageScanner()
        let expectedRect = CGRect(x: 100, y: 180, width: 240, height: 160)
        let page = try makePDFPageWithImages(imageRects: [expectedRect], drawVectorBox: true)

        let rects = scanner.imageRects(on: page)
        #expect(rects.count == 1)
        expectRectApproxEqual(rects[0], expectedRect)
        #expect(scanner.cachedEntryCount() == 0)

        let cgImg = try makeTestCGImage(width: 200, height: 150)
        let nsImage = NSImage(cgImage: cgImg, size: NSSize(width: 200, height: 150))
        let imageBackedPage = try #require(PDFPage(image: nsImage))
        let fallbackRects = scanner.imageRects(on: imageBackedPage)
        #expect(!fallbackRects.isEmpty)
        #expect(fallbackRects[0].width >= 100 && fallbackRects[0].height >= 100)
    }

    @Test("Ignores raster icons smaller than 16x16 pt and returns empty for vector/text-only pages")
    func filtersSmallIconsAndVectorOnlyPages() throws {
        let scanner = PageImageScanner()

        let vectorOnlyPage = try makePDFPageWithImages(imageRects: [], drawVectorBox: true)
        #expect(scanner.imageRects(on: vectorOnlyPage).isEmpty)

        let smallIcon1 = CGRect(x: 20, y: 20, width: 12, height: 12)
        let thinStripW = CGRect(x: 50, y: 20, width: 14, height: 60)
        let thinStripH = CGRect(x: 90, y: 20, width: 60, height: 15)
        let realPhoto = CGRect(x: 150, y: 220, width: 200, height: 140)

        let mixedPage = try makePDFPageWithImages(
            imageRects: [smallIcon1, thinStripW, thinStripH, realPhoto],
            drawVectorBox: true
        )
        let found = scanner.imageRects(on: mixedPage)
        #expect(found.count == 1)
        expectRectApproxEqual(found[0], realPhoto)
    }

    @Test("MediaBox caching prevents crop-cache poisoning when cropBox is tightened and later restored")
    func cropCachePoisoningPrevention() throws {
        let scanner = PageImageScanner()
        let fullBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let photoRect = CGRect(x: 60, y: 120, width: 300, height: 240)
        let page = try makePDFPageWithImages(pageSize: fullBox.size, imageRects: [photoRect])
        let key = PageCacheKey(documentKey: "doc-crop-test", pageIndex: 0)

        let tightCrop = CGRect(x: 150, y: 160, width: 120, height: 100)
        page.setBounds(tightCrop, for: .cropBox)

        let clippedRects = scanner.imageRects(on: page, cacheKey: key)
        #expect(scanner.cachedEntryCount() == 1)
        #expect(clippedRects.count == 1)
        expectRectApproxEqual(clippedRects[0], tightCrop)

        page.setBounds(CGRect(x: 420, y: 500, width: 150, height: 150), for: .cropBox)
        #expect(scanner.imageRects(on: page, cacheKey: key).isEmpty)

        page.setBounds(fullBox, for: .cropBox)
        let restoredRects = scanner.imageRects(on: page, cacheKey: key)
        #expect(restoredRects.count == 1)
        expectRectApproxEqual(restoredRects[0], photoRect)
    }

    @Test("Handles nested Form XObjects, terminates on cyclic Form XObjects, and tolerates unbalanced Q pops")
    func nestedAndCyclicFormXObjectsAndUnbalancedGState() throws {
        let scanner = PageImageScanner()
        let rgb2x2 = Data(repeating: 0xCC, count: 12)

        let docNested = try buildRawPDFDocument(objects: [
            (1, Data("<< /Type /Catalog /Pages 2 0 R >>".utf8)),
            (2, Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8)),
            (3, Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /XObject << /Fm1 5 0 R >> >> /Contents 4 0 R >>".utf8)),
            (4, rawStreamObject(dictEntries: "", streamBytes: Data("Q Q q 1 0 0 1 50 70 cm /Fm1 Do Q Q Q".utf8))),
            (5, rawStreamObject(
                dictEntries: "/Type /XObject /Subtype /Form /BBox [0 0 500 500] /Matrix [1 0 0 1 10 20] /Resources << /XObject << /Fm2 6 0 R >> >>",
                streamBytes: Data("q /Fm2 Do Q".utf8)
            )),
            (6, rawStreamObject(
                dictEntries: "/Type /XObject /Subtype /Form /BBox [0 0 500 500] /Resources << /XObject << /Im1 7 0 R >> >>",
                streamBytes: Data("q 180 0 0 120 30 40 cm /Im1 Do Q".utf8)
            )),
            (7, rawStreamObject(
                dictEntries: "/Type /XObject /Subtype /Image /Width 2 /Height 2 /ColorSpace /DeviceRGB /BitsPerComponent 8",
                streamBytes: rgb2x2
            ))
        ])
        let nestedPage = try #require(docNested.page(at: 0))
        let nestedRects = scanner.imageRects(on: nestedPage)
        #expect(nestedRects.count == 1)
        expectRectApproxEqual(nestedRects[0], CGRect(x: 90, y: 130, width: 180, height: 120))

        let docCyclic = try buildRawPDFDocument(objects: [
            (1, Data("<< /Type /Catalog /Pages 2 0 R >>".utf8)),
            (2, Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8)),
            (3, Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /XObject << /FmCycle 5 0 R >> >> /Contents 4 0 R >>".utf8)),
            (4, rawStreamObject(dictEntries: "", streamBytes: Data("q /FmCycle Do Q".utf8))),
            (5, rawStreamObject(
                dictEntries: "/Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << /XObject << /FmCycle 5 0 R /Im1 6 0 R >> >>",
                streamBytes: Data("q 100 0 0 80 40 50 cm /Im1 Do Q /FmCycle Do".utf8)
            )),
            (6, rawStreamObject(
                dictEntries: "/Type /XObject /Subtype /Image /Width 2 /Height 2 /ColorSpace /DeviceRGB /BitsPerComponent 8",
                streamBytes: rgb2x2
            ))
        ])
        let cyclicPage = try #require(docCyclic.page(at: 0))
        let cyclicRects = scanner.imageRects(on: cyclicPage)
        #expect(!cyclicRects.isEmpty)
        expectRectApproxEqual(cyclicRects[0], CGRect(x: 40, y: 50, width: 100, height: 80))
    }

    @Test("Enforces maxCachedPages cap, zero/negative cache size, and selective/full clearCache")
    func cacheEvictionAndClearCache() throws {
        let page = try makePDFPageWithImages(imageRects: [CGRect(x: 80, y: 80, width: 120, height: 100)])

        for zeroCap in [0, -5] {
            let uncached = PageImageScanner(maxCachedPages: zeroCap)
            let rects = uncached.imageRects(on: page, cacheKey: PageCacheKey(documentKey: "d", pageIndex: 0))
            #expect(rects.count == 1)
            #expect(uncached.cachedEntryCount() == 0)
        }

        let bounded = PageImageScanner(maxCachedPages: 3)
        #expect(bounded.maxCachedPages == 3)
        _ = bounded.imageRects(on: page, cacheKey: PageCacheKey(documentKey: "docA", pageIndex: 0))
        _ = bounded.imageRects(on: page, cacheKey: PageCacheKey(documentKey: "docA", pageIndex: 1))
        _ = bounded.imageRects(on: page, cacheKey: PageCacheKey(documentKey: "docB", pageIndex: 0))
        #expect(bounded.cachedEntryCount() == 3)

        _ = bounded.imageRects(on: page, cacheKey: PageCacheKey(documentKey: "docB", pageIndex: 1))
        #expect(bounded.cachedEntryCount() == 3)

        bounded.clearCache(forDocumentKey: "docA")
        #expect(bounded.cachedEntryCount() == 2)

        bounded.clearCache(forDocumentKey: nil)
        #expect(bounded.cachedEntryCount() == 0)
    }

    @Test("photoRects keeps photos but ignores a full-page scan, even when its margins are trimmed")
    func photoRectsIgnoresScans() throws {
        let scanner = PageImageScanner()
        let photo = CGRect(x: 100, y: 180, width: 240, height: 160)
        #expect(scanner.photoRects(on: try makePDFPageWithImages(imageRects: [photo])).count == 1)

        let scan = try makePDFPageWithImages(imageRects: [CGRect(x: 0, y: 0, width: 612, height: 792)])
        #expect(scanner.photoRects(on: scan).isEmpty)
        scan.setBounds(CGRect(x: 150, y: 150, width: 300, height: 400), for: .cropBox)
        #expect(scanner.photoRects(on: scan).isEmpty)
    }

    @Test("photoRects treats a scan stored as strips as a scan, but keeps separate photos")
    func photoRectsIgnoresStripedScans() throws {
        let strips = (0..<8).map { CGRect(x: 0, y: CGFloat($0) * 99, width: 612, height: 99) }
        #expect(PageImageScanner().photoRects(on: try makePDFPageWithImages(imageRects: strips)).isEmpty)
        let photos = Array(strips.prefix(3))
        #expect(PageImageScanner().photoRects(on: try makePDFPageWithImages(imageRects: photos)).count == 3)
    }
}
