import Foundation
import PDFKit

public struct ReadingProgressSnapshot: Equatable, Sendable {
    public let currentPageNumber: Int
    public let totalPages: Int
    public let chapterTitle: String?
    public let progressFraction: Double
    public let estimatedMinutesRemaining: Int?

    public init(
        currentPageNumber: Int,
        totalPages: Int,
        chapterTitle: String?,
        progressFraction: Double,
        estimatedMinutesRemaining: Int?
    ) {
        self.currentPageNumber = currentPageNumber
        self.totalPages = totalPages
        self.chapterTitle = chapterTitle
        self.progressFraction = progressFraction
        self.estimatedMinutesRemaining = estimatedMinutesRemaining
    }
}

public final class ReadingProgressIndex: @unchecked Sendable {
    private let document: PDFDocument
    private let lock = NSLock()
    private var cachedOutlineItems: [OutlineItem]?
    private var cachedPageWordCounts: [Int: Int] = [:]

    public init(document: PDFDocument) {
        self.document = document
    }

    public func invalidate() {
        lock.lock()
        cachedOutlineItems = nil
        cachedPageWordCounts.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    public func snapshot(
        currentPageIndex: Int,
        wordsPerMinute: Int = 220
    ) -> ReadingProgressSnapshot? {
        lock.lock()
        defer { lock.unlock() }

        let totalPages = document.pageCount
        guard totalPages > 0,
              currentPageIndex >= 0,
              currentPageIndex < totalPages,
              wordsPerMinute > 0
        else {
            return nil
        }

        let items: [OutlineItem]
        if let cached = cachedOutlineItems {
            items = cached
        } else {
            let built = ReadingProgressCalculator.sortedOutlineItems(in: document)
            cachedOutlineItems = built
            items = built
        }

        let chapterTitle = ReadingProgressCalculator.chapterTitle(
            fromSortedItems: items,
            currentPageIndex: currentPageIndex
        )
        let progressFraction =
            totalPages == 1 ? 1.0 : Double(currentPageIndex + 1) / Double(totalPages)

        let estimatedMinutesRemaining = ReadingProgressCalculator.estimateMinutesRemaining(
            totalPages: totalPages,
            currentPageIndex: currentPageIndex,
            wordsPerMinute: wordsPerMinute
        ) { pageIndex in
            if let cached = self.cachedPageWordCounts[pageIndex] {
                return cached
            }
            let count = ReadingProgressCalculator.wordCount(in: self.document, pageIndex: pageIndex)
            self.cachedPageWordCounts[pageIndex] = count
            return count
        }

        return ReadingProgressSnapshot(
            currentPageNumber: currentPageIndex + 1,
            totalPages: totalPages,
            chapterTitle: chapterTitle,
            progressFraction: progressFraction,
            estimatedMinutesRemaining: estimatedMinutesRemaining
        )
    }
}

public enum ReadingProgressCalculator {
    public static let maxOutlineDepth: Int = PDFOutlineExtractor.maxOutlineDepth
    public static let maxWordSamplePages: Int = 32

    public static func snapshot(
        for document: PDFDocument,
        currentPageIndex: Int,
        wordsPerMinute: Int = 220
    ) -> ReadingProgressSnapshot? {
        ReadingProgressIndex(document: document).snapshot(
            currentPageIndex: currentPageIndex,
            wordsPerMinute: wordsPerMinute
        )
    }

    fileprivate static func wordCount(in document: PDFDocument, pageIndex: Int) -> Int {
        guard let text = document.page(at: pageIndex)?.string else { return 0 }
        return text.split(whereSeparator: \.isWhitespace).count
    }

    fileprivate static func estimateMinutesRemaining(
        totalPages: Int,
        currentPageIndex: Int,
        wordsPerMinute: Int,
        wordCountForPage: (Int) -> Int
    ) -> Int? {
        let remainingPages = totalPages - 1 - currentPageIndex
        if remainingPages == 0 {
            return 0
        }

        let remainingWords: Double
        if remainingPages <= maxWordSamplePages {
            var totalWords = 0
            for idx in (currentPageIndex + 1)..<totalPages {
                totalWords += wordCountForPage(idx)
            }
            remainingWords = Double(totalWords)
        } else {
            // Sample the same pages wherever the reader is, so counts stay cached between page turns.
            var sampledWordSum = 0
            for i in 0..<maxWordSamplePages {
                sampledWordSum += wordCountForPage((i * (totalPages - 1)) / (maxWordSamplePages - 1))
            }
            remainingWords =
                Double(sampledWordSum)
                * (Double(remainingPages) / Double(maxWordSamplePages))
        }

        if remainingWords == 0 {
            return nil
        }
        return max(1, Int(ceil(remainingWords / Double(wordsPerMinute))))
    }

    fileprivate static func sortedOutlineItems(in document: PDFDocument) -> [OutlineItem] {
        PDFOutlineExtractor.extract(from: document).sorted { lhs, rhs in
            if lhs.pageIndex != rhs.pageIndex {
                return lhs.pageIndex < rhs.pageIndex
            }
            return lhs.preOrderIndex < rhs.preOrderIndex
        }
    }

    fileprivate static func chapterTitle(
        fromSortedItems items: [OutlineItem],
        currentPageIndex: Int
    ) -> String? {
        guard !items.isEmpty else { return nil }
        var low = 0
        var high = items.count
        while low < high {
            let mid = low + (high - low) / 2
            if items[mid].pageIndex <= currentPageIndex {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low > 0 ? items[low - 1].title : nil
    }
}
