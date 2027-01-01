import CoreGraphics
import Foundation
import PDFKit

public struct ArrangedPage: Identifiable, Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case original(Int)
        case blank
        case lined
        /// A page of `imports[file]`, as passed to `PDFDocument.apply`.
        case imported(file: Int, page: Int)
    }

    public let id: UUID
    public let source: Source
    /// Clockwise degrees added to the page's own rotation.
    public var rotation: Int

    public init(_ source: Source) {
        id = UUID()
        self.source = source
        rotation = 0
    }
}

/// A planned order of pages. Nothing changes in the document until it is applied.
public struct PageArrangement: Equatable, Sendable {
    public private(set) var pages: [ArrangedPage]
    public let originalPageCount: Int

    public init(pageCount: Int) {
        originalPageCount = pageCount
        pages = (0..<pageCount).map { ArrangedPage(.original($0)) }
    }

    public var isUnchanged: Bool {
        pages.count == originalPageCount
            && pages.enumerated().allSatisfy { $1.source == .original($0) && $1.rotation == 0 }
    }

    /// Where each remaining original page ends up.
    public var newIndices: [Int: Int] {
        var result: [Int: Int] = [:]
        for (index, page) in pages.enumerated() {
            if case .original(let original) = page.source { result[original] = index }
        }
        return result
    }

    public var deletedPageCount: Int { originalPageCount - newIndices.count }

    /// Does nothing if it would leave no pages, which a PDF must have.
    public mutating func delete(_ ids: Set<UUID>) {
        let remaining = pages.filter { !ids.contains($0.id) }
        if !remaining.isEmpty { pages = remaining }
    }

    public mutating func keepOnly(_ ids: Set<UUID>) {
        delete(Set(pages.map(\.id)).subtracting(ids))
    }

    public mutating func rotate(_ ids: Set<UUID>, by degrees: Int) {
        for index in pages.indices where ids.contains(pages[index].id) {
            pages[index].rotation = ((pages[index].rotation + degrees) % 360 + 360) % 360
        }
    }

    /// Moves pages together, in their current order, before `target`, or to the end for `nil`.
    public mutating func move(_ ids: Set<UUID>, before target: UUID?) {
        let moving = pages.filter { ids.contains($0.id) }
        // Dropping a group on one of its own pages gathers it there.
        var anchor: UUID?
        if let target, let start = pages.firstIndex(where: { $0.id == target }) {
            anchor = pages[start...].first { !ids.contains($0.id) }?.id
        }
        pages.removeAll { ids.contains($0.id) }
        let index = pages.firstIndex { $0.id == anchor } ?? pages.count
        pages.insert(contentsOf: moving, at: index)
    }

    /// Moves pages one place earlier or later as a group.
    public mutating func nudge(_ ids: Set<UUID>, later: Bool) {
        let positions = pages.indices.filter { ids.contains(pages[$0].id) }
        guard let first = positions.first, let last = positions.last else { return }
        if later {
            guard last + 1 < pages.count else { return }
            move(ids, before: last + 2 < pages.count ? pages[last + 2].id : nil)
        } else {
            guard first > 0 else { return }
            move(ids, before: pages[first - 1].id)
        }
    }

    /// Inserts after the last of `ids`, or at the end when it is empty. Returns the new pages' ids.
    @discardableResult
    public mutating func insert(_ sources: [ArrangedPage.Source], after ids: Set<UUID>) -> Set<UUID> {
        let added = sources.map(ArrangedPage.init)
        let index = pages.lastIndex { ids.contains($0.id) }.map { $0 + 1 } ?? pages.count
        pages.insert(contentsOf: added, at: index)
        return Set(added.map(\.id))
    }
}

public extension PDFDocument {
    /// Rearranges the document's pages. Outline entries for deleted pages are removed.
    /// Keep `imports` alive as long as this document: PDFKit still reads their pages from them.
    func apply(_ arrangement: PageArrangement, imports: [PDFDocument] = []) throws {
        let originals = (0..<pageCount).map { page(at: $0) }
        var target: [PDFPage] = []
        for (position, arranged) in arrangement.pages.enumerated() {
            let page: PDFPage?
            switch arranged.source {
            case .original(let index):
                page = originals.indices.contains(index) ? originals[index] : nil
            case .imported(let file, let index):
                page = imports.indices.contains(file) ? imports[file].page(at: index)?.copy() as? PDFPage : nil
            case .blank, .lined:
                let neighbor = target.last ?? arrangement.pages[position...].lazy.compactMap { next -> PDFPage? in
                    if case .original(let index) = next.source { return originals[index] }
                    return nil
                }.first
                page = Self.notePage(matching: neighbor, lined: arranged.source == .lined)
            }
            guard let page else {
                throw SkraError.invalidInput(field: "arrangement", reason: "Page \(position + 1) could not be loaded")
            }
            page.rotation = (page.rotation + arranged.rotation) % 360
            target.append(page)
        }

        // PDFKit loses track of destinations on pages that are moved, so note them first.
        var outlineTargets: [(item: PDFOutline, page: PDFPage, point: CGPoint)] = []
        forEachOutlineItem { item in
            if let destination = item.destination, let page = destination.page {
                outlineTargets.append((item, page, destination.point))
            }
        }
        var linkTargets: [(link: PDFAnnotation, page: PDFPage, point: CGPoint)] = []
        for page in target {
            for link in page.annotations where link.type == "Link" {
                if let destination = (link.action as? PDFActionGoTo)?.destination ?? link.destination,
                   let page = destination.page, page.document === self
                {
                    linkTargets.append((link, page, destination.point))
                }
            }
        }

        // One page at a time: emptying the document would lose every destination.
        var moved = Set<ObjectIdentifier>()
        for (index, page) in target.enumerated() where self.page(at: index) !== page {
            let current = self.index(for: page)
            if current != NSNotFound, current < pageCount, self.page(at: current) === page {
                removePage(at: current)
                moved.insert(ObjectIdentifier(page))
            }
            insert(page, at: index)
        }

        for (link, page, point) in linkTargets where moved.contains(ObjectIdentifier(page)) {
            link.action = PDFActionGoTo(destination: PDFDestination(page: page, at: point))
        }
        // Entries come children first, so a heading can take over from an entry under it.
        let kept = Set(target.map(ObjectIdentifier.init))
        for (item, page, point) in outlineTargets {
            if kept.contains(ObjectIdentifier(page)) {
                item.destination = PDFDestination(page: page, at: point)
            } else if item.numberOfChildren == 0 {
                item.removeFromParent()
            } else if let first = item.child(at: 0)?.destination {
                item.destination = first
            }
        }
        while pageCount > target.count {
            removePage(at: pageCount - 1)
        }
    }

    private static func notePage(matching neighbor: PDFPage?, lined: Bool) -> PDFPage? {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        if let neighbor {
            let size = neighbor.bounds(for: .cropBox).applying(neighbor.transform(for: .cropBox)).standardized.size
            box.size = size
        }
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil)
        else { return nil }
        context.beginPDFPage(nil)
        if lined {
            context.setStrokeColor(CGColor(gray: 0.75, alpha: 1))
            context.setLineWidth(0.5)
            let margin = box.width * 0.08
            for y in stride(from: box.height - 72, through: 48, by: -24) {
                context.move(to: CGPoint(x: margin, y: y))
                context.addLine(to: CGPoint(x: box.width - margin, y: y))
            }
            context.strokePath()
        }
        context.endPDFPage()
        context.closePDF()
        return PDFDocument(data: data as Data)?.page(at: 0)?.copy() as? PDFPage
    }
}
