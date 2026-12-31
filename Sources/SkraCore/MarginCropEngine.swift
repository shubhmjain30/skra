import CoreGraphics
import PDFKit

public struct MarginCropPlan: Equatable, Sendable {
    public let oddPageCropBox: CGRect?
    public let evenPageCropBox: CGRect?
    /// Boxes for pages the odd/even box does not suit: other page sizes, or ink outside it.
    public let pageCropBoxes: [Int: CGRect]
    public let sampledPageIndices: [Int]
    public let paddingFraction: Double
    public let skipCoverPage: Bool

    public init(
        oddPageCropBox: CGRect?,
        evenPageCropBox: CGRect?,
        sampledPageIndices: [Int],
        paddingFraction: Double,
        skipCoverPage: Bool = false,
        pageCropBoxes: [Int: CGRect] = [:]
    ) {
        self.pageCropBoxes = pageCropBoxes
        self.oddPageCropBox = oddPageCropBox
        self.evenPageCropBox = evenPageCropBox
        self.sampledPageIndices = sampledPageIndices
        self.paddingFraction = paddingFraction
        self.skipCoverPage = skipCoverPage
    }
}

public final class MarginCropEngine: Sendable {
    public static let maxRenderDimensionPixels: Int = 1024

    public init() {}

    public func detectInkBounds(
        on page: PDFPage,
        renderDPI: Double = 72.0,
        luminanceThreshold: UInt8 = 245,
        minClusterPixels: Int = 4
    ) throws -> CGRect? {
        guard renderDPI.isFinite && renderDPI > 0 && renderDPI <= 300 else {
            throw SkraError.invalidInput(
                field: "renderDPI",
                reason: "renderDPI must be finite and in (0, 300]"
            )
        }
        guard minClusterPixels >= 1 else {
            throw SkraError.invalidInput(
                field: "minClusterPixels",
                reason: "minClusterPixels must be at least 1"
            )
        }

        let geometry = try PDFPageRenderer.cropGeometry(for: page)
        let cropBox = geometry.cropBox
        let transform = geometry.transform
        let rotatedRect = geometry.rotatedRect

        let maxDim = Double(max(rotatedRect.width, rotatedRect.height))
        let effectiveScale = min(renderDPI / 72.0, Double(Self.maxRenderDimensionPixels) / maxDim)
        let bitmapW = min(
            Self.maxRenderDimensionPixels,
            max(1, Int(ceil(Double(rotatedRect.width) * effectiveScale)))
        )
        let bitmapH = min(
            Self.maxRenderDimensionPixels,
            max(1, Int(ceil(Double(rotatedRect.height) * effectiveScale)))
        )

        let totalPixels = bitmapW * bitmapH
        let pixels = try PDFPageRenderer.renderGrayscalePixels(
            of: page,
            geometry: geometry,
            width: bitmapW,
            height: bitmapH
        )

        var visited = [UInt8](repeating: 0, count: totalPixels)
        var queue: [Int] = []
        queue.reserveCapacity(min(totalPixels, 4096))

        var foundInk = false
        var globalMinCol = bitmapW
        var globalMaxCol = -1
        var globalMinRow = bitmapH
        var globalMaxRow = -1

        for row in 0..<bitmapH {
            let rowBase = row * bitmapW
            for col in 0..<bitmapW {
                let startIdx = rowBase + col
                if visited[startIdx] != 0 || pixels[startIdx] >= luminanceThreshold {
                    continue
                }

                queue.removeAll(keepingCapacity: true)
                var head = 0
                visited[startIdx] = 1
                queue.append(startIdx)

                var compMinCol = col
                var compMaxCol = col
                var compMinRow = row
                var compMaxRow = row

                while head < queue.count {
                    let curr = queue[head]
                    head += 1
                    let r = curr / bitmapW
                    let c = curr % bitmapW

                    if c < compMinCol { compMinCol = c }
                    if c > compMaxCol { compMaxCol = c }
                    if r < compMinRow { compMinRow = r }
                    if r > compMaxRow { compMaxRow = r }

                    let rStart = max(0, r - 1)
                    let rEnd = min(bitmapH - 1, r + 1)
                    let cStart = max(0, c - 1)
                    let cEnd = min(bitmapW - 1, c + 1)

                    for nr in rStart...rEnd {
                        let nrBase = nr * bitmapW
                        for nc in cStart...cEnd {
                            let nIdx = nrBase + nc
                            if visited[nIdx] == 0 && pixels[nIdx] < luminanceThreshold {
                                visited[nIdx] = 1
                                queue.append(nIdx)
                            }
                        }
                    }
                }

                if queue.count >= minClusterPixels {
                    foundInk = true
                    if compMinCol < globalMinCol { globalMinCol = compMinCol }
                    if compMaxCol > globalMaxCol { globalMaxCol = compMaxCol }
                    if compMinRow < globalMinRow { globalMinRow = compMinRow }
                    if compMaxRow > globalMaxRow { globalMaxRow = compMaxRow }
                }
            }
        }

        guard foundInk else {
            return nil
        }

        let displayMinX =
            rotatedRect.minX + (CGFloat(globalMinCol) / CGFloat(bitmapW)) * rotatedRect.width
        let displayMaxX =
            rotatedRect.minX + (CGFloat(globalMaxCol + 1) / CGFloat(bitmapW)) * rotatedRect.width
        let displayMinY =
            rotatedRect.minY
            + (CGFloat(bitmapH - 1 - globalMaxRow) / CGFloat(bitmapH)) * rotatedRect.height
        let displayMaxY =
            rotatedRect.minY
            + (CGFloat(bitmapH - globalMinRow) / CGFloat(bitmapH)) * rotatedRect.height

        let displayRect = CGRect(
            x: displayMinX,
            y: displayMinY,
            width: displayMaxX - displayMinX,
            height: displayMaxY - displayMinY
        )

        let pageRect = displayRect.applying(transform.inverted()).standardized
        guard pageRect.origin.x.isFinite,
              pageRect.origin.y.isFinite,
              pageRect.size.width.isFinite,
              pageRect.size.height.isFinite
        else {
            return nil
        }

        let clamped = pageRect.intersection(cropBox.standardized)
        if clamped.isNull || clamped.isEmpty {
            return nil
        }
        return clamped
    }

    public func computeCropPlan(
        for document: PDFDocument,
        maxSamplePagesPerParity: Int = 10,
        paddingFraction: Double = 0.05,
        skipCoverPage: Bool = false
    ) throws -> MarginCropPlan {
        guard document.pageCount > 0 else {
            throw SkraError.invalidInput(
                field: "document",
                reason: "Document must contain at least one page"
            )
        }
        guard maxSamplePagesPerParity >= 1 else {
            throw SkraError.invalidInput(
                field: "maxSamplePagesPerParity",
                reason: "maxSamplePagesPerParity must be at least 1"
            )
        }
        guard paddingFraction.isFinite && paddingFraction >= 0 && paddingFraction < 0.45 else {
            throw SkraError.invalidInput(
                field: "paddingFraction",
                reason: "paddingFraction must be finite and in [0, 0.45)"
            )
        }

        let shouldSkipCover = skipCoverPage && document.pageCount > 2
        let oddStart = shouldSkipCover ? 2 : 0
        let oddPool = Array(stride(from: oddStart, to: document.pageCount, by: 2))
        let evenPool = Array(stride(from: 1, to: document.pageCount, by: 2))

        let sampledOdd = Self.sampleIndices(from: oddPool, maxCount: maxSamplePagesPerParity)
        let sampledEven = Self.sampleIndices(from: evenPool, maxCount: maxSamplePagesPerParity)
        let sampledPageIndices = (sampledOdd + sampledEven).sorted()

        let oddBox = try computeSideCropBox(
            for: sampledOdd,
            in: document,
            paddingFraction: paddingFraction
        )
        let evenBox = try computeSideCropBox(
            for: sampledEven,
            in: document,
            paddingFraction: paddingFraction
        )

        var pageCropBoxes: [Int: CGRect] = [:]
        for (pool, sideBox) in [(oddPool, oddBox), (evenPool, evenBox)] {
            guard let sideBox else { continue }
            let geometry = Self.commonGeometry(of: pool, in: document)
            let sampled = Set(sampledPageIndices)
            for index in pool {
                guard let page = document.page(at: index) else { continue }
                let cropBox = page.bounds(for: .cropBox).standardized
                if PageGeometry(page) != geometry {
                    pageCropBoxes[index] = cropBox
                } else if !sampled.contains(index),
                          let ink = try detectInkBounds(on: page),
                          !sideBox.insetBy(dx: -1, dy: -1).contains(ink)
                {
                    let padded = ink.insetBy(
                        dx: -cropBox.width * paddingFraction,
                        dy: -cropBox.height * paddingFraction
                    )
                    pageCropBoxes[index] = sideBox.union(padded).intersection(cropBox)
                }
            }
        }

        return MarginCropPlan(
            oddPageCropBox: oddBox,
            evenPageCropBox: evenBox,
            sampledPageIndices: sampledPageIndices,
            paddingFraction: paddingFraction,
            skipCoverPage: shouldSkipCover,
            pageCropBoxes: pageCropBoxes
        )
    }

    public func applyCropPlan(_ plan: MarginCropPlan, to document: PDFDocument) -> [Int: CGRect] {
        var originals: [Int: CGRect] = [:]
        let skipFirstPage = plan.skipCoverPage && document.pageCount > 2
        for pageIndex in 0..<document.pageCount {
            if skipFirstPage && pageIndex == 0 {
                continue
            }
            guard let page = document.page(at: pageIndex) else { continue }
            let candidate = plan.pageCropBoxes[pageIndex]
                ?? ((pageIndex % 2 == 0) ? plan.oddPageCropBox : plan.evenPageCropBox)
            guard let rawTarget = candidate,
                  rawTarget.origin.x.isFinite,
                  rawTarget.origin.y.isFinite,
                  rawTarget.size.width.isFinite,
                  rawTarget.size.height.isFinite
            else {
                continue
            }

            let cropBox = page.bounds(for: .cropBox).standardized
            let clipped = rawTarget.standardized.intersection(cropBox)
            guard !clipped.isNull, !clipped.isEmpty, clipped.width >= 1.0, clipped.height >= 1.0
            else {
                continue
            }

            originals[pageIndex] = page.bounds(for: .cropBox)
            page.setBounds(clipped, for: .cropBox)
        }
        return originals
    }

    public func restoreOriginalCropBoxes(
        _ originalCropBoxes: [Int: CGRect],
        on document: PDFDocument
    ) {
        let count = document.pageCount
        for (pageIndex, originalBox) in originalCropBoxes {
            guard pageIndex >= 0 && pageIndex < count,
                  let page = document.page(at: pageIndex),
                  originalBox.origin.x.isFinite,
                  originalBox.origin.y.isFinite,
                  originalBox.size.width.isFinite,
                  originalBox.size.height.isFinite
            else {
                continue
            }
            page.setBounds(originalBox, for: .cropBox)
        }
    }

    private struct PageGeometry: Hashable {
        let cropBox: CGRect
        let rotation: Int

        init(_ page: PDFPage) {
            cropBox = page.bounds(for: .cropBox).standardized.integral
            rotation = page.rotation
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(cropBox.width)
            hasher.combine(cropBox.height)
        }
    }

    private static func commonGeometry(of indices: [Int], in document: PDFDocument) -> PageGeometry? {
        var counts: [PageGeometry: Int] = [:]
        var best: PageGeometry?
        for index in indices {
            guard let page = document.page(at: index) else { continue }
            let geometry = PageGeometry(page)
            counts[geometry, default: 0] += 1
            if best.map({ counts[geometry]! > counts[$0]! }) ?? true {
                best = geometry
            }
        }
        return best
    }

    private static func sampleIndices(from pool: [Int], maxCount: Int) -> [Int] {
        guard !pool.isEmpty else { return [] }
        if pool.count <= maxCount {
            return pool
        }
        if maxCount == 1 {
            return [pool[0]]
        }
        return (0..<maxCount).map { j in
            pool[(j * (pool.count - 1)) / (maxCount - 1)]
        }
    }

    private func computeSideCropBox(
        for indices: [Int],
        in document: PDFDocument,
        paddingFraction: Double
    ) throws -> CGRect? {
        guard let geometry = Self.commonGeometry(of: indices, in: document) else {
            return nil
        }
        let refBounds = geometry.cropBox

        var unionRect: CGRect?
        for index in indices {
            guard let page = document.page(at: index), PageGeometry(page) == geometry else { continue }
            if let ink = try detectInkBounds(on: page) {
                if let existing = unionRect {
                    unionRect = existing.union(ink)
                } else {
                    unionRect = ink
                }
            }
        }

        guard let union = unionRect else {
            return nil
        }

        let dx = refBounds.width * CGFloat(paddingFraction)
        let dy = refBounds.height * CGFloat(paddingFraction)
        let expanded = union.insetBy(dx: -dx, dy: -dy)
        let clamped = expanded.intersection(refBounds)
        if clamped.isNull || clamped.isEmpty {
            return nil
        }
        return clamped
    }
}
