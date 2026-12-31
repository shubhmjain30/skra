import Foundation
import PDFKit

public enum PDFOutlineExtractor {
    public static let maxOutlineDepth: Int = 32
    public static let maxValidCoordinateMagnitude: Double = 1e7

    /// Extracts all valid outline headings in pre-order DFS up to `maxOutlineDepth`.
    public static func extract(from document: PDFDocument) -> [OutlineItem] {
        let totalPages = document.pageCount
        guard totalPages > 0, let root = document.outlineRoot else { return [] }

        var items: [OutlineItem] = []

        func visit(_ node: PDFOutline, depth: Int) {
            guard depth <= maxOutlineDepth else { return }

            if let rawLabel = node.label {
                let trimmed = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let destination =
                        node.destination ?? (node.action as? PDFActionGoTo)?.destination
                    if let destination, let destPage = destination.page {
                        let pageIdx = document.index(for: destPage)
                        if pageIdx != NSNotFound && pageIdx >= 0 && pageIdx < totalPages {
                            let point = destination.point
                            let preOrderIndex = items.count
                            items.append(
                                OutlineItem(
                                    id: "outline-\(preOrderIndex)",
                                    title: trimmed,
                                    pageIndex: pageIdx,
                                    pointX: sanitizeCoordinate(point.x),
                                    pointY: sanitizeCoordinate(point.y),
                                    depth: depth,
                                    preOrderIndex: preOrderIndex
                                )
                            )
                        }
                    }
                }
            }

            guard depth < maxOutlineDepth else { return }
            let childCount = node.numberOfChildren
            guard childCount > 0 else { return }
            for i in 0..<childCount {
                if let child = node.child(at: i) {
                    visit(child, depth: depth + 1)
                }
            }
        }

        let topLevelCount = root.numberOfChildren
        if topLevelCount > 0 {
            for i in 0..<topLevelCount {
                if let child = root.child(at: i) {
                    visit(child, depth: 1)
                }
            }
        }

        return items
    }

    private static func sanitizeCoordinate(_ rawValue: CGFloat) -> Double? {
        let value = Double(rawValue)
        if !value.isFinite
            || abs(value) >= maxValidCoordinateMagnitude
            || CGFloat(value) == kPDFDestinationUnspecifiedValue
        {
            return nil
        }
        return value
    }
}
