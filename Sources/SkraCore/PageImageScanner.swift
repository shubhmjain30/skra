import CoreGraphics
import Foundation
import PDFKit

public struct PageCacheKey: Hashable, Sendable {
    public let documentKey: String
    public let pageIndex: Int

    public init(documentKey: String, pageIndex: Int) {
        self.documentKey = documentKey
        self.pageIndex = pageIndex
    }
}

public final class PageImageScanner: @unchecked Sendable {
    public static let maxFormRecursionDepth: Int = 8
    public static let minimumImageDimensionPoints: CGFloat = 16.0
    public static let scanCoverageFraction: CGFloat = 0.85

    public let maxCachedPages: Int

    private let lock = NSLock()
    private var cache: [PageCacheKey: [CGRect]] = [:]
    private var insertionOrder: [PageCacheKey] = []

    public init(maxCachedPages: Int = 256) {
        self.maxCachedPages = maxCachedPages
    }

    /// Image rects to leave un-inverted in Dark mode. Empty for scans, where the page is one image or
    /// a set of strips, and preserving them would leave the page white.
    public func photoRects(on page: PDFPage, cacheKey: PageCacheKey? = nil) -> [CGRect] {
        let mediaBox = page.bounds(for: .mediaBox).standardized
        let rects = mediaBoxImageRects(on: page, cacheKey: cacheKey)
        if Self.coveredFraction(of: mediaBox, by: rects) >= Self.scanCoverageFraction {
            return []
        }
        return Self.filterRects(rects, intersecting: page.bounds(for: .cropBox).standardized)
    }

    /// Estimated on a 40 by 40 grid, so overlapping rects are not counted twice.
    private static func coveredFraction(of box: CGRect, by rects: [CGRect]) -> CGFloat {
        guard !rects.isEmpty, box.width > 0, box.height > 0 else { return 0 }
        let steps = 40
        var covered = 0
        for row in 0..<steps {
            for column in 0..<steps {
                let point = CGPoint(
                    x: box.minX + (CGFloat(column) + 0.5) / CGFloat(steps) * box.width,
                    y: box.minY + (CGFloat(row) + 0.5) / CGFloat(steps) * box.height
                )
                if rects.contains(where: { $0.contains(point) }) { covered += 1 }
            }
        }
        return CGFloat(covered) / CGFloat(steps * steps)
    }

    public func imageRects(on page: PDFPage, cacheKey: PageCacheKey? = nil) -> [CGRect] {
        Self.filterRects(
            mediaBoxImageRects(on: page, cacheKey: cacheKey),
            intersecting: page.bounds(for: .cropBox).standardized
        )
    }

    private func mediaBoxImageRects(on page: PDFPage, cacheKey: PageCacheKey?) -> [CGRect] {
        if let key = cacheKey {
            lock.lock()
            let cached = cache[key]
            lock.unlock()
            if let mediaBoxRects = cached {
                return mediaBoxRects
            }
        }

        let mediaBoxRects = Self.scanMediaBoxImageRects(on: page)

        if let key = cacheKey, maxCachedPages > 0 {
            lock.lock()
            if cache[key] == nil {
                while cache.count >= maxCachedPages, !insertionOrder.isEmpty {
                    let evicted = insertionOrder.removeFirst()
                    cache.removeValue(forKey: evicted)
                }
                insertionOrder.append(key)
            }
            cache[key] = mediaBoxRects
            lock.unlock()
        }

        return mediaBoxRects
    }

    public func cachedEntryCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return cache.count
    }

    public func clearCache(forDocumentKey documentKey: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let documentKey {
            insertionOrder.removeAll { $0.documentKey == documentKey }
            cache = cache.filter { $0.key.documentKey != documentKey }
        } else {
            cache.removeAll()
            insertionOrder.removeAll()
        }
    }

    private static func filterRects(_ rects: [CGRect], intersecting cropBox: CGRect) -> [CGRect] {
        guard !cropBox.isNull, !cropBox.isEmpty else { return [] }
        var result: [CGRect] = []
        result.reserveCapacity(rects.count)
        for rect in rects {
            let visible = rect.intersection(cropBox)
            if !visible.isNull && !visible.isEmpty && visible.width >= 1.0 && visible.height >= 1.0 {
                result.append(visible)
            }
        }
        return result
    }

    private static func scanMediaBoxImageRects(on page: PDFPage) -> [CGRect] {
        var fallbackDocument: CGPDFDocument?
        let resolvedCGPage: CGPDFPage?

        if let directPage = page.pageRef {
            resolvedCGPage = directPage
        } else if let data = page.dataRepresentation,
                  let provider = CGDataProvider(data: data as CFData),
                  let pdfDoc = CGPDFDocument(provider),
                  let firstPage = pdfDoc.page(at: 1) {
            fallbackDocument = pdfDoc
            resolvedCGPage = firstPage
        } else {
            resolvedCGPage = nil
        }

        guard let cgPage = resolvedCGPage else {
            return []
        }

        return withExtendedLifetime(fallbackDocument) {
            var mediaBox = page.bounds(for: .mediaBox).standardized
            if mediaBox.isNull || mediaBox.isEmpty {
                mediaBox = cgPage.getBoxRect(.mediaBox).standardized
            }
            guard !mediaBox.isNull, !mediaBox.isEmpty else {
                return []
            }

            guard let operatorTable = CGPDFOperatorTableCreate() else {
                return []
            }
            defer { CGPDFOperatorTableRelease(operatorTable) }

            CGPDFOperatorTableSetCallback(operatorTable, "q") { _, info in
                guard let info else { return }
                let ctx = Unmanaged<ScanContext>.fromOpaque(info).takeUnretainedValue()
                ctx.stateStack.append(ctx.ctm)
            }

            CGPDFOperatorTableSetCallback(operatorTable, "Q") { _, info in
                guard let info else { return }
                let ctx = Unmanaged<ScanContext>.fromOpaque(info).takeUnretainedValue()
                if let restored = ctx.stateStack.popLast() {
                    ctx.ctm = restored
                }
            }

            CGPDFOperatorTableSetCallback(operatorTable, "cm") { scanner, info in
                guard let info else { return }
                var f: CGPDFReal = 0
                var e: CGPDFReal = 0
                var d: CGPDFReal = 0
                var c: CGPDFReal = 0
                var b: CGPDFReal = 0
                var a: CGPDFReal = 0
                guard CGPDFScannerPopNumber(scanner, &f),
                      CGPDFScannerPopNumber(scanner, &e),
                      CGPDFScannerPopNumber(scanner, &d),
                      CGPDFScannerPopNumber(scanner, &c),
                      CGPDFScannerPopNumber(scanner, &b),
                      CGPDFScannerPopNumber(scanner, &a),
                      a.isFinite, b.isFinite, c.isFinite, d.isFinite, e.isFinite, f.isFinite
                else {
                    return
                }
                let ctx = Unmanaged<ScanContext>.fromOpaque(info).takeUnretainedValue()
                let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
                ctx.ctm = m.concatenating(ctx.ctm)
            }

            CGPDFOperatorTableSetCallback(operatorTable, "Do") { scanner, info in
                guard let info else { return }
                var namePtr: UnsafePointer<CChar>?
                guard CGPDFScannerPopName(scanner, &namePtr), let namePtr else {
                    return
                }
                let ctx = Unmanaged<ScanContext>.fromOpaque(info).takeUnretainedValue()
                ctx.handleDoOperator(namePtr: namePtr)
            }

            let contentStream = CGPDFContentStreamCreateWithPage(cgPage)
            defer { CGPDFContentStreamRelease(contentStream) }

            var pageResources: CGPDFDictionaryRef?
            if let pageDict = cgPage.dictionary {
                _ = CGPDFDictionaryGetDictionary(pageDict, "Resources", &pageResources)
            }

            let context = ScanContext(
                mediaBox: mediaBox,
                operatorTable: operatorTable,
                rootContentStream: contentStream,
                rootResources: pageResources
            )

            let scanner = CGPDFScannerCreate(
                contentStream,
                operatorTable,
                Unmanaged.passUnretained(context).toOpaque()
            )
            defer { CGPDFScannerRelease(scanner) }

            CGPDFScannerScan(scanner)
            return context.results
        }
    }
}

private final class ScanContext {
    private static let maxTotalFormVisits: Int = 10_000

    let mediaBox: CGRect
    let operatorTable: CGPDFOperatorTableRef

    var ctm: CGAffineTransform = .identity
    var stateStack: [CGAffineTransform] = []
    var contentStreamStack: [CGPDFContentStreamRef]
    var resourcesStack: [CGPDFDictionaryRef?]
    var formDepth: Int = 0
    var totalFormVisits: Int = 0
    var results: [CGRect] = []

    init(
        mediaBox: CGRect,
        operatorTable: CGPDFOperatorTableRef,
        rootContentStream: CGPDFContentStreamRef,
        rootResources: CGPDFDictionaryRef?
    ) {
        self.mediaBox = mediaBox
        self.operatorTable = operatorTable
        self.contentStreamStack = [rootContentStream]
        self.resourcesStack = [rootResources]
    }

    func handleDoOperator(namePtr: UnsafePointer<CChar>) {
        guard let currentContentStream = contentStreamStack.last else {
            return
        }

        guard let xObjectObj = CGPDFContentStreamGetResource(
            currentContentStream,
            "XObject",
            namePtr
        ) else {
            return
        }

        var stream: CGPDFStreamRef?
        guard CGPDFObjectGetValue(xObjectObj, .stream, &stream),
              let stream,
              let streamDict = CGPDFStreamGetDictionary(stream)
        else {
            return
        }

        var subtypePtr: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(streamDict, "Subtype", &subtypePtr),
              let subtypePtr
        else {
            return
        }

        let subtype = String(cString: subtypePtr)
        if subtype == "Image" {
            recordImageRect()
        } else if subtype == "Form" {
            scanFormXObject(stream: stream, streamDict: streamDict)
        }
    }

    private func recordImageRect() {
        let unitSquare = CGRect(x: 0, y: 0, width: 1, height: 1)
        let rawRect = unitSquare.applying(ctm).standardized
        guard rawRect.origin.x.isFinite,
              rawRect.origin.y.isFinite,
              rawRect.size.width.isFinite,
              rawRect.size.height.isFinite
        else {
            return
        }

        let clamped = rawRect.intersection(mediaBox)
        if !clamped.isNull &&
           !clamped.isEmpty &&
           clamped.width >= PageImageScanner.minimumImageDimensionPoints &&
           clamped.height >= PageImageScanner.minimumImageDimensionPoints {
            results.append(clamped)
        }
    }

    private func scanFormXObject(stream: CGPDFStreamRef, streamDict: CGPDFDictionaryRef) {
        guard formDepth < PageImageScanner.maxFormRecursionDepth,
              totalFormVisits < Self.maxTotalFormVisits
        else {
            return
        }
        guard let parentContentStream = contentStreamStack.last else {
            return
        }

        totalFormVisits += 1
        let savedCTM = ctm
        let savedStackCount = stateStack.count
        formDepth += 1
        defer {
            formDepth -= 1
            ctm = savedCTM
            if stateStack.count > savedStackCount {
                stateStack.removeSubrange(savedStackCount...)
            }
        }

        var matrixArray: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(streamDict, "Matrix", &matrixArray),
           let matrixArray,
           CGPDFArrayGetCount(matrixArray) == 6 {
            var values = [CGPDFReal](repeating: 0, count: 6)
            var allValid = true
            for i in 0..<6 {
                if !CGPDFArrayGetNumber(matrixArray, i, &values[i]) || !values[i].isFinite {
                    allValid = false
                    break
                }
            }
            if allValid {
                let formMatrix = CGAffineTransform(
                    a: values[0],
                    b: values[1],
                    c: values[2],
                    d: values[3],
                    tx: values[4],
                    ty: values[5]
                )
                ctm = formMatrix.concatenating(ctm)
            }
        }

        var ownResources: CGPDFDictionaryRef?
        let hasOwnResources =
            CGPDFDictionaryGetDictionary(streamDict, "Resources", &ownResources) && ownResources != nil
        let effectiveResources = hasOwnResources ? ownResources : (resourcesStack.last ?? nil)
        let streamResources = effectiveResources ?? streamDict

        let formContentStream = CGPDFContentStreamCreateWithStream(
            stream,
            streamResources,
            parentContentStream
        )
        defer { CGPDFContentStreamRelease(formContentStream) }

        contentStreamStack.append(formContentStream)
        resourcesStack.append(effectiveResources)
        defer {
            contentStreamStack.removeLast()
            resourcesStack.removeLast()
        }

        let subScanner = CGPDFScannerCreate(
            formContentStream,
            operatorTable,
            Unmanaged.passUnretained(self).toOpaque()
        )
        defer { CGPDFScannerRelease(subScanner) }

        CGPDFScannerScan(subScanner)
    }
}
