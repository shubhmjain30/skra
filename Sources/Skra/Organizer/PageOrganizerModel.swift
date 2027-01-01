import AppKit
import PDFKit
import SkraCore

@MainActor
final class PageOrganizerModel: ObservableObject {
    @Published private(set) var arrangement: PageArrangement
    @Published var selection: Set<UUID> = []
    @Published private(set) var thumbnails: [ThumbnailKey: NSImage] = [:]
    @Published private(set) var canUndo = false
    @Published var isChoosingPDF = false
    @Published var failedImport = false
    @Published var isConfirmingCancel = false

    /// Other PDFs whose pages were inserted.
    private(set) var imports: [PDFDocument] = []
    private var history: [PageArrangement] = []
    private var lastClicked: UUID?
    private let original: BackgroundDocument
    private var importCopies: [BackgroundDocument] = []
    private let renderer = PageThumbnailRenderer()

    var onSave: ((PageArrangement, [PDFDocument]) -> Void)?
    var onSaveCopy: ((PageArrangement, [PDFDocument]) -> Void)?
    var onCancel: (() -> Void)?

    struct ThumbnailKey: Hashable {
        let file: Int?
        let page: Int
    }

    init(copy: BackgroundDocument) {
        original = copy
        arrangement = PageArrangement(pageCount: copy.document.pageCount)
    }

    func number(of page: ArrangedPage) -> Int {
        (arrangement.pages.firstIndex { $0.id == page.id } ?? 0) + 1
    }

    // MARK: - Selecting

    func click(_ id: UUID, modifiers: NSEvent.ModifierFlags) {
        let ids = arrangement.pages.map(\.id)
        if modifiers.contains(.shift), let lastClicked,
           let start = ids.firstIndex(of: lastClicked), let end = ids.firstIndex(of: id)
        {
            selection.formUnion(ids[min(start, end)...max(start, end)])
            return
        }
        if modifiers.contains(.command) {
            selection.formSymmetricDifference([id])
        } else {
            selection = [id]
        }
        lastClicked = id
    }

    func selectAll() {
        selection = Set(arrangement.pages.map(\.id))
    }

    // MARK: - Editing

    func undo() {
        guard let previous = history.popLast() else { return }
        arrangement = previous
        canUndo = !history.isEmpty
        selection.formIntersection(arrangement.pages.map(\.id))
    }

    func deleteSelection() {
        guard selection.count < arrangement.pages.count else {
            NSSound.beep()
            return
        }
        change { $0.delete(selection) }
        selection = []
    }

    func rotateSelection(by degrees: Int) {
        change { $0.rotate(selection, by: degrees) }
    }

    func nudgeSelection(later: Bool) {
        change { $0.nudge(selection, later: later) }
    }

    /// Dropping a selected page moves the whole selection.
    func drop(_ id: UUID, before target: UUID?) -> Bool {
        guard arrangement.pages.contains(where: { $0.id == id }) else { return false }
        if !selection.contains(id) { selection = [id] }
        change { $0.move(selection, before: target) }
        return true
    }

    func insertNotePage(lined: Bool) {
        insert([lined ? .lined : .blank])
    }

    /// Returns `false` if the PDF is locked or cannot be read.
    func insertPages(from url: URL) -> Bool {
        guard let document = PDFDocument(url: url), !document.isLocked, document.pageCount > 0,
              let copy = document.copy() as? PDFDocument
        else { return false }
        let file = imports.count
        imports.append(document)
        importCopies.append(BackgroundDocument(document: copy))
        insert((0..<document.pageCount).map { .imported(file: file, page: $0) })
        return true
    }

    var selectedPagesOnly: PageArrangement {
        var result = arrangement
        result.keepOnly(selection)
        return result
    }

    private func insert(_ sources: [ArrangedPage.Source]) {
        change { selection = $0.insert(sources, after: selection) }
    }

    private func change(_ edit: (inout PageArrangement) -> Void) {
        var updated = arrangement
        edit(&updated)
        guard updated != arrangement else { return }
        history.append(arrangement)
        arrangement = updated
        canUndo = true
    }

    // MARK: - Thumbnails

    static func thumbnailKey(for page: ArrangedPage) -> ThumbnailKey? {
        switch page.source {
        case .original(let index): return ThumbnailKey(file: nil, page: index)
        case .imported(let file, let index): return ThumbnailKey(file: file, page: index)
        case .blank, .lined: return nil
        }
    }

    func loadThumbnail(for page: ArrangedPage) async {
        guard let key = Self.thumbnailKey(for: page), thumbnails[key] == nil else { return }
        let document = key.file.map { importCopies[$0] } ?? original
        if let image = await renderer.render(document, page: key.page), !Task.isCancelled {
            // shortcut: every thumbnail seen is kept (about 0.25 MB each), evict if huge PDFs use too much memory.
            thumbnails[key] = NSImage(cgImage: image, size: .zero)
        }
    }
}

private actor PageThumbnailRenderer {
    func render(_ source: BackgroundDocument, page index: Int) -> CGImage? {
        guard !Task.isCancelled, let page = source.document.page(at: index),
              let size = try? PDFPageRenderer.cropGeometry(for: page).rotatedRect.size
        else { return nil }
        let scale = 280 / max(size.width, size.height)
        let image = page.thumbnail(
            of: CGSize(width: size.width * scale, height: size.height * scale), for: .cropBox
        )
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}
