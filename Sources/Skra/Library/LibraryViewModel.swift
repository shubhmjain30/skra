import AppKit
import SkraCore

@MainActor
final class LibraryViewModel: ObservableObject {
    enum Sort: String, CaseIterable, Identifiable {
        case lastOpened = "Last Opened"
        case title = "Title"
        case progress = "Progress"

        var id: String { rawValue }
    }

    struct Entry: Identifiable {
        let file: LibraryFile
        let lastOpenedAt: Int64?
        /// From 0 to 1, or `nil` if the file was never opened in Skra.
        let progress: Double?

        var id: Int64 { file.id }
    }

    @Published private(set) var folders: [String] = []
    @Published private(set) var entries: [Entry] = []
    @Published private(set) var hits: [LibraryHit] = []
    @Published private(set) var status: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var isSearching = false
    @Published var sort: Sort = .lastOpened
    @Published var query = "" { didSet { scheduleSearch() } }
    @Published var isRegex = false { didSet { scheduleSearch() } }
    @Published var isEditingTags = false
    @Published var tagDraft = ""

    private var taggedFile: LibraryFile?
    private let library: LibraryStore
    private let store: SQLiteStore
    private var indexTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?

    /// The page and text to show are `nil` when opening a file from the shelf.
    let onOpen: (URL, LibraryHit?) -> Void

    init(library: LibraryStore, store: SQLiteStore, onOpen: @escaping (URL, LibraryHit?) -> Void) {
        self.library = library
        self.store = store
        self.onOpen = onOpen
        reload()
    }

    /// Files whose title, name or tags match the query, or all of them without one.
    var visibleEntries: [Entry] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = text.isEmpty ? entries : entries.filter { entry in
            ([entry.file.title, (entry.file.path as NSString).lastPathComponent] + entry.file.tags)
                .contains { $0.localizedCaseInsensitiveContains(text) }
        }
        switch sort {
        case .title: return matching
        case .lastOpened: return matching.sorted { ($0.lastOpenedAt ?? 0) > ($1.lastOpenedAt ?? 0) }
        case .progress: return matching.sorted { ($0.progress ?? -1) > ($1.progress ?? -1) }
        }
    }

    func reload() {
        do {
            folders = try library.folders()
            let recents = Dictionary(
                try store.recentDocuments(limit: 100_000).map { ($0.document.lastPath, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            entries = try library.files().map { file in
                let recent = recents[URL(fileURLWithPath: file.path).standardizedFileURL.path]
                let progress = recent?.readingState.map {
                    min(1, Double($0.pageIndex + 1) / Double(max(1, recent?.document.pageCount ?? 1)))
                }
                return Entry(file: file, lastOpenedAt: recent?.document.lastOpenedAt, progress: progress)
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Folders

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Add Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        addFolder(url)
    }

    func addFolder(_ url: URL) {
        perform { try library.addFolder(url.path) }
        update()
    }

    func removeFolder(_ path: String) {
        let alert = NSAlert()
        alert.messageText = "Stop watching “\((path as NSString).lastPathComponent)”?"
        alert.informativeText = "Your PDFs are not touched, but tags on its files are forgotten."
        alert.addButton(withTitle: "Stop Watching")
        alert.addButton(withTitle: "Cancel")
        guard NSAlert.present(alert) == .alertFirstButtonReturn else { return }
        indexTask?.cancel()
        perform { try library.removeFolder(path) }
        scheduleSearch()
        // Picks up again if the cancelled run was still reading another folder.
        update()
    }

    private func perform(_ change: () throws -> Void) {
        do {
            try change()
            reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Indexing

    /// Looks for new, changed and deleted PDFs in the watched folders.
    /// shortcut: runs at launch, when the library opens and when Skra is activated; use FSEvents if that is too late.
    func update() {
        let previous = indexTask
        guard !folders.isEmpty else { return }
        if let previous, !previous.isCancelled { return }
        let library = library
        indexTask = Task { [weak self] in
            await previous?.value
            let (progress, report) = AsyncStream.makeStream(
                of: (Int, Int).self, bufferingPolicy: .bufferingNewest(1)
            )
            let work = Task.detached(priority: .utility) { () -> Result<Void, Error> in
                defer { report.finish() }
                return Result {
                    try LibraryIndexer.update(
                        library, onProgress: { report.yield(($0, $1)) }, isCancelled: { Task.isCancelled }
                    )
                }
            }
            let result = await withTaskCancellationHandler {
                for await (done, total) in progress {
                    self?.status = "Indexing \(done + 1) of \(total)…"
                }
                return await work.value
            } onCancel: {
                work.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            self.indexTask = nil
            self.status = nil
            self.reload()
            if case .failure(let error) = result {
                self.errorMessage = error.localizedDescription
            }
            self.scheduleSearch()
        }
    }

    var isIndexing: Bool { indexTask != nil }

    // MARK: - Tags

    func editTags(of file: LibraryFile) {
        taggedFile = file
        tagDraft = file.tags.joined(separator: ", ")
        isEditingTags = true
    }

    func saveTags() {
        guard let taggedFile else { return }
        perform {
            try library.setTags(tagDraft.components(separatedBy: ","), forFile: taggedFile.id)
        }
    }

    // MARK: - Search

    private func scheduleSearch() {
        searchTask?.cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > 1 else {
            hits = []
            isSearching = false
            return
        }
        isSearching = true
        let library = library
        let isRegex = isRegex
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) {
                Result {
                    isRegex
                        ? try library.search(regex: text, isCancelled: { Task.isCancelled })
                        : try library.search(text)
                }
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled else { return }
            self.isSearching = false
            switch result {
            case .success(let hits):
                self.hits = hits
                self.errorMessage = nil
            case .failure(let error):
                self.hits = []
                if case SkraError.invalidInput(_, let reason) = error {
                    self.errorMessage = reason
                } else {
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }
}
