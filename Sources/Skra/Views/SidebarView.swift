import AppKit
import CoreGraphics
import CoreImage
import PDFKit
import SkraCore
import SwiftUI

enum SidebarTab: String, CaseIterable, Identifiable {
    case contents
    case thumbnails
    case bookmarks
    case annotations
    case search

    var id: String { rawValue }

    var title: String {
        switch self {
        case .contents: return "Contents"
        case .thumbnails: return "Thumbnails"
        case .bookmarks: return "Bookmarks"
        case .annotations: return "Annotations"
        case .search: return "Search"
        }
    }

    var symbolName: String {
        switch self {
        case .contents: return "list.bullet.indent"
        case .thumbnails: return "square.grid.2x2"
        case .bookmarks: return "bookmark"
        case .annotations: return "note.text"
        case .search: return "magnifyingglass"
        }
    }

    static let readingTabs: [SidebarTab] = [.contents, .thumbnails, .bookmarks, .annotations]
}

/// A copy of the open document handed to one background task. PDFKit copies stay unlocked, unlike
/// a password-protected file opened again from disk.
struct BackgroundDocument: @unchecked Sendable {
    let document: PDFDocument
}

actor SidebarThumbnailRenderer {
    private let ciContext = CIContext(options: nil)
    private var cachedURL: URL?
    private var cachedDocumentGeneration: UInt64 = 0
    private var cachedDocument: PDFDocument?

    private func document(for fileURL: URL, generation: UInt64) -> PDFDocument? {
        if cachedURL == fileURL,
           cachedDocumentGeneration == generation,
           let cachedDocument
        {
            return cachedDocument
        }
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let loaded = PDFDocument(url: fileURL)
        else {
            cachedURL = nil
            cachedDocument = nil
            return nil
        }
        cachedURL = fileURL
        cachedDocumentGeneration = generation
        cachedDocument = loaded
        return loaded
    }

    func renderThumbnail(
        fileURL: URL,
        unlockedCopy: BackgroundDocument?,
        documentGeneration: UInt64,
        documentKey: String,
        pageIndex: Int,
        cropBoxOverride: CGRect?,
        theme: ColorTheme,
        darkPageOverride: Bool?,
        preservePhotos: Bool,
        targetSize: CGSize,
        colorThemeEngine: ColorThemeEngine,
        pageImageScanner: PageImageScanner
    ) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        guard let document = unlockedCopy?.document
                ?? document(for: fileURL, generation: documentGeneration),
              pageIndex >= 0,
              pageIndex < document.pageCount,
              let page = document.page(at: pageIndex)
        else {
            return nil
        }
        guard !Task.isCancelled else { return nil }

        let maxPixelSize = CGSize(
            width: max(16.0, targetSize.width * 2.0),
            height: max(16.0, targetSize.height * 2.0)
        )
        return PDFPageRenderer.renderThemedThumbnail(
            of: page,
            cropBoxOverride: cropBoxOverride,
            maxPixelSize: maxPixelSize,
            theme: theme,
            darkPageOverride: darkPageOverride,
            preservePhotos: preservePhotos,
            cacheKey: PageCacheKey(documentKey: documentKey, pageIndex: pageIndex),
            colorThemeEngine: colorThemeEngine,
            pageImageScanner: pageImageScanner,
            ciContext: ciContext
        )
    }
}

@MainActor
final class SidebarViewModel: ObservableObject {
    static let maxCachedThumbnails: Int = 128

    @Published var activeTab: SidebarTab = .contents {
        didSet {
            if activeTab != oldValue {
                if activeTab != .bookmarks {
                    clearRenameState()
                }
                onActiveTabChanged?(activeTab)
            }
        }
    }
    @Published var currentPageIndex: Int = 0
    @Published var pageCount: Int
    @Published var outlineItems: [OutlineItem] = []
    @Published var bookmarks: [BookmarkRecord] = [] {
        didSet {
            if let editingID = editingBookmarkID,
               !bookmarks.contains(where: { $0.id == editingID })
            {
                clearRenameState()
            }
        }
    }
    @Published var annotations: [ExtractedAnnotationItem] = []
    @Published var annotationQuery: String = ""
    @Published var annotationColor: HighlightColor?
    @Published var thumbnails: [Int: NSImage] = [:]
    @Published private(set) var thumbnailGeneration: UInt64 = 0

    // Search integration
    @Published var searchQuery: String = ""
    @Published var searchMatches: [SearchMatch] = []
    @Published var activeSearchMatchID: Int?
    @Published var searchIsTruncated: Bool = false
    @Published var isSearching: Bool = false
    @Published var searchError: String?

    // Bookmark inline editing
    @Published var editingBookmarkID: Int64?
    @Published var editingBookmarkDraft: String = ""

    var fileURL: URL
    /// Set for password-protected documents once they are unlocked.
    var unlockedCopy: BackgroundDocument?
    private let colorThemeEngine: ColorThemeEngine
    private let pageImageScanner: PageImageScanner
    private let thumbnailRenderer = SidebarThumbnailRenderer()
    private var documentGeneration: UInt64 = 0
    private var thumbnailLRUOrder: [Int] = []
    private var documentKey: String
    private var activeTheme: ColorTheme
    private var darkPageOverride: Bool?
    private var preservePhotos: Bool
    private var activeCropBoxes: [Int: CGRect] = [:]

    var onActiveTabChanged: ((SidebarTab) -> Void)?
    var onSelectOutlineItem: ((OutlineItem) -> Void)?
    var onSelectPage: ((Int) -> Void)?
    var onSelectBookmark: ((BookmarkRecord) -> Void)?
    var onToggleCurrentPageBookmark: (() -> Void)?
    var onRenameBookmark: ((Int64, String) -> Void)?
    var onDeleteBookmark: ((Int64) -> Void)?
    var onCancelBookmarkEdit: (() -> Void)?
    var onSelectAnnotation: ((ExtractedAnnotationItem) -> Void)?
    var onEditAnnotationNote: ((ExtractedAnnotationItem) -> Void)?
    var onDeleteAnnotation: ((ExtractedAnnotationItem) -> Void)?
    var onSelectSearchMatch: ((Int) -> Void)?

    init(
        fileURL: URL,
        documentKey: String,
        pageCount: Int,
        activeTheme: ColorTheme,
        darkPageOverride: Bool?,
        preservePhotos: Bool,
        colorThemeEngine: ColorThemeEngine,
        pageImageScanner: PageImageScanner
    ) {
        self.fileURL = fileURL
        self.documentKey = documentKey
        self.pageCount = pageCount
        self.activeTheme = activeTheme
        self.darkPageOverride = darkPageOverride
        self.preservePhotos = preservePhotos
        self.colorThemeEngine = colorThemeEngine
        self.pageImageScanner = pageImageScanner
    }

    var filteredAnnotations: [ExtractedAnnotationItem] {
        let query = annotationQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return annotations.filter { item in
            if let annotationColor,
               item.colorRGBA.map(HighlightColor.nearest) != annotationColor
            {
                return false
            }
            return query.isEmpty
                || item.excerpt.localizedCaseInsensitiveContains(query)
                || item.coveredText.localizedCaseInsensitiveContains(query)
        }
    }

    var activeOutlineItemID: String? {
        var best: OutlineItem?
        for item in outlineItems where item.pageIndex <= currentPageIndex {
            if let existing = best {
                if item.pageIndex >= existing.pageIndex {
                    best = item
                }
            } else {
                best = item
            }
        }
        return best?.id
    }

    func updateRenderingStyle(
        documentKey: String,
        theme: ColorTheme,
        darkPageOverride: Bool?,
        preservePhotos: Bool,
        cropBoxes: [Int: CGRect],
        forceDocumentReload: Bool = false
    ) {
        let changed = (self.documentKey != documentKey)
            || (activeTheme != theme)
            || (self.darkPageOverride != darkPageOverride)
            || (self.preservePhotos != preservePhotos)
            || (activeCropBoxes != cropBoxes)
            || forceDocumentReload
        guard changed else { return }

        self.documentKey = documentKey
        activeTheme = theme
        self.darkPageOverride = darkPageOverride
        self.preservePhotos = preservePhotos
        activeCropBoxes = cropBoxes
        invalidateThumbnails(reloadDocument: forceDocumentReload)
    }

    func invalidateThumbnails(reloadDocument: Bool = false) {
        if reloadDocument {
            documentGeneration &+= 1
        }
        thumbnailGeneration &+= 1
        thumbnails.removeAll()
        thumbnailLRUOrder.removeAll()
    }

    func loadThumbnail(for pageIndex: Int) async {
        guard pageIndex >= 0, pageIndex < pageCount else { return }
        if thumbnails[pageIndex] != nil {
            touchThumbnailLRU(pageIndex)
            return
        }
        guard !Task.isCancelled else { return }

        let generation = thumbnailGeneration
        let docGeneration = documentGeneration
        let url = fileURL
        let docKey = documentKey
        let theme = activeTheme
        let darkOverride = darkPageOverride
        let preserve = preservePhotos
        let cropOverride = activeCropBoxes[pageIndex]
        let targetSize = CGSize(width: 144, height: 192)
        let engine = colorThemeEngine
        let scanner = pageImageScanner
        let renderer = thumbnailRenderer

        let cgImage = await renderer.renderThumbnail(
            fileURL: url,
            unlockedCopy: unlockedCopy,
            documentGeneration: docGeneration,
            documentKey: docKey,
            pageIndex: pageIndex,
            cropBoxOverride: cropOverride,
            theme: theme,
            darkPageOverride: darkOverride,
            preservePhotos: preserve,
            targetSize: targetSize,
            colorThemeEngine: engine,
            pageImageScanner: scanner
        )

        guard !Task.isCancelled, self.thumbnailGeneration == generation else { return }
        if let cgImage {
            let size = NSSize(
                width: CGFloat(cgImage.width) / 2.0,
                height: CGFloat(cgImage.height) / 2.0
            )
            storeThumbnail(NSImage(cgImage: cgImage, size: size), for: pageIndex)
        }
    }

    private func touchThumbnailLRU(_ pageIndex: Int) {
        if let existingIndex = thumbnailLRUOrder.firstIndex(of: pageIndex) {
            thumbnailLRUOrder.remove(at: existingIndex)
        }
        thumbnailLRUOrder.append(pageIndex)
    }

    private func storeThumbnail(_ image: NSImage, for pageIndex: Int) {
        thumbnails[pageIndex] = image
        touchThumbnailLRU(pageIndex)
        while thumbnails.count > Self.maxCachedThumbnails, !thumbnailLRUOrder.isEmpty {
            let oldest = thumbnailLRUOrder.removeFirst()
            if oldest != pageIndex {
                thumbnails.removeValue(forKey: oldest)
            }
        }
    }

    func clearRenameState() {
        guard editingBookmarkID != nil || !editingBookmarkDraft.isEmpty else { return }
        editingBookmarkID = nil
        editingBookmarkDraft = ""
    }

    func beginRename(_ bookmark: BookmarkRecord) {
        editingBookmarkID = bookmark.id
        editingBookmarkDraft = bookmark.label
    }

    func commitRename() {
        guard let id = editingBookmarkID else { return }
        let draft = editingBookmarkDraft
        editingBookmarkID = nil
        editingBookmarkDraft = ""
        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onRenameBookmark?(id, draft)
        } else {
            onCancelBookmarkEdit?()
        }
    }

    func cancelRename() {
        editingBookmarkID = nil
        editingBookmarkDraft = ""
        onCancelBookmarkEdit?()
    }
}

struct SidebarView: View {
    @ObservedObject var viewModel: SidebarViewModel
    @FocusState private var focusedBookmarkID: Int64?

    private var visibleTabs: [SidebarTab] {
        if viewModel.activeTab == .search || !viewModel.searchQuery.isEmpty {
            return SidebarTab.readingTabs + [.search]
        }
        return SidebarTab.readingTabs
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            tabContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(visibleTabs) { tab in
                Button {
                    viewModel.activeTab = tab
                } label: {
                    Image(systemName: tab.symbolName)
                        .font(.system(size: 12.5, weight: viewModel.activeTab == tab ? .semibold : .regular))
                        .foregroundStyle(viewModel.activeTab == tab ? Color.accentColor : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(viewModel.activeTab == tab ? Color.accentColor.opacity(0.14) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(tab.title)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch viewModel.activeTab {
        case .contents:
            contentsTab
        case .thumbnails:
            thumbnailsTab
        case .bookmarks:
            bookmarksTab
        case .annotations:
            annotationsTab
        case .search:
            searchResultsTab
        }
    }

    // MARK: - Contents Tab

    @ViewBuilder
    private var contentsTab: some View {
        if viewModel.outlineItems.isEmpty {
            emptyState(
                symbol: "list.bullet.indent",
                title: "No Table of Contents",
                subtitle: "This PDF does not contain an outline."
            )
        } else {
            let activeID = viewModel.activeOutlineItemID
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(viewModel.outlineItems) { item in
                        let isActive = (item.id == activeID)
                        Button {
                            viewModel.onSelectOutlineItem?(item)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(item.title)
                                    .font(.system(
                                        size: item.depth == 1 ? 12.5 : 12,
                                        weight: item.depth == 1 ? .semibold : (isActive ? .medium : .regular)
                                    ))
                                    .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                    .padding(.leading, CGFloat(min(max(0, item.depth - 1), 8)) * 12)

                                Spacer(minLength: 4)

                                Text("\(item.pageIndex + 1)")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(isActive ? Color.accentColor.opacity(0.12) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 8)
            }
        }
    }

    // MARK: - Thumbnails Tab

    private var thumbnailsTab: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(0..<viewModel.pageCount, id: \.self) { pageIndex in
                        let isCurrent = (pageIndex == viewModel.currentPageIndex)
                        Button {
                            viewModel.onSelectPage?(pageIndex)
                        } label: {
                            VStack(spacing: 5) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color.primary.opacity(0.06))
                                    if let image = viewModel.thumbnails[pageIndex] {
                                        Image(nsImage: image)
                                            .resizable()
                                            .aspectRatio(contentMode: .fit)
                                            .clipShape(RoundedRectangle(cornerRadius: 5))
                                    } else {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                }
                                .frame(width: 144, height: 188)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(
                                            isCurrent ? Color.accentColor : Color.primary.opacity(0.14),
                                            lineWidth: isCurrent ? 2.5 : 0.75
                                        )
                                )
                                .shadow(color: Color.black.opacity(0.08), radius: 3, y: 1)

                                Text("\(pageIndex + 1)")
                                    .font(.system(size: 11, weight: isCurrent ? .semibold : .regular).monospacedDigit())
                                    .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(pageIndex)
                        .task(id: "\(pageIndex)-\(viewModel.thumbnailGeneration)") {
                            await viewModel.loadThumbnail(for: pageIndex)
                        }
                    }
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 10)
            }
            .onChange(of: viewModel.currentPageIndex) { _, newPage in
                if viewModel.activeTab == .thumbnails {
                    proxy.scrollTo(newPage, anchor: .center)
                }
            }
        }
    }

    // MARK: - Bookmarks Tab

    private var bookmarksTab: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Bookmarks")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    viewModel.onToggleCurrentPageBookmark?()
                } label: {
                    Label("Toggle Current", systemImage: "bookmark")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .help("Toggle Bookmark on Current Page (⌘D)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            Divider()

            if viewModel.bookmarks.isEmpty {
                emptyState(
                    symbol: "bookmark",
                    title: "No Bookmarks",
                    subtitle: "Press ⌘D or b to bookmark the current page."
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(viewModel.bookmarks) { record in
                            bookmarkRow(record)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    @ViewBuilder
    private func bookmarkRow(_ record: BookmarkRecord) -> some View {
        if viewModel.editingBookmarkID == record.id {
            HStack(spacing: 6) {
                TextField("Bookmark label", text: $viewModel.editingBookmarkDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .focused($focusedBookmarkID, equals: record.id)
                    .onAppear {
                        focusedBookmarkID = record.id
                    }
                    .onChange(of: focusedBookmarkID) { _, newFocusedID in
                        if newFocusedID == nil && viewModel.editingBookmarkID == record.id {
                            viewModel.clearRenameState()
                        }
                    }
                    .onDisappear {
                        if viewModel.editingBookmarkID == record.id {
                            viewModel.clearRenameState()
                        }
                    }
                    .onSubmit {
                        viewModel.commitRename()
                    }
                    .onExitCommand {
                        viewModel.cancelRename()
                    }

                NonFocusingIconButton(
                    systemSymbolName: "checkmark",
                    pointSize: 11,
                    weight: .semibold,
                    tintColor: .labelColor,
                    toolTip: "Save Name"
                ) {
                    viewModel.commitRename()
                }
                .frame(width: 20, height: 20)

                NonFocusingIconButton(
                    systemSymbolName: "xmark",
                    pointSize: 11,
                    weight: .regular,
                    tintColor: .secondaryLabelColor,
                    toolTip: "Cancel"
                ) {
                    viewModel.cancelRename()
                }
                .frame(width: 20, height: 20)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        } else {
            let isCurrentPage = (record.pageIndex == viewModel.currentPageIndex)
            HStack(spacing: 8) {
                Button {
                    viewModel.onSelectBookmark?(record)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(isCurrentPage ? Color.accentColor : Color.secondary)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(record.label)
                                .font(.system(size: 12.5, weight: isCurrentPage ? .semibold : .regular))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            Text("Page \(record.pageIndex + 1)")
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                NonFocusingIconButton(
                    systemSymbolName: "pencil",
                    pointSize: 11,
                    weight: .regular,
                    tintColor: .secondaryLabelColor,
                    toolTip: "Rename Bookmark"
                ) {
                    viewModel.beginRename(record)
                }
                .frame(width: 20, height: 20)

                Button {
                    viewModel.onDeleteBookmark?(record.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(3)
                }
                .buttonStyle(.plain)
                .help("Delete Bookmark")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isCurrentPage ? Color.accentColor.opacity(0.10) : Color.clear)
            )
            .contextMenu {
                Button("Jump to Bookmark") {
                    viewModel.onSelectBookmark?(record)
                }
                Button("Rename…") {
                    viewModel.beginRename(record)
                }
                Divider()
                Button("Delete", role: .destructive) {
                    viewModel.onDeleteBookmark?(record.id)
                }
            }
        }
    }

    // MARK: - Annotations Tab (Read-Only)

    @ViewBuilder
    private var annotationsTab: some View {
        if viewModel.annotations.isEmpty {
            emptyState(
                symbol: "note.text",
                title: "No Annotations",
                subtitle: "Select text to highlight it or add a note."
            )
        } else {
            HStack(spacing: 6) {
                TextField("Filter annotations", text: $viewModel.annotationQuery)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                Picker("Color", selection: $viewModel.annotationColor) {
                    Text("All").tag(HighlightColor?.none)
                    ForEach(HighlightColor.allCases) { color in
                        Text(color.rawValue.capitalized).tag(HighlightColor?.some(color))
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Filter by color")
            }
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            Divider()
            if viewModel.filteredAnnotations.isEmpty {
                emptyState(
                    symbol: "line.3.horizontal.decrease.circle",
                    title: "No Matches",
                    subtitle: "No annotations match this filter."
                )
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(viewModel.filteredAnnotations) { item in
                        Button {
                            viewModel.onSelectAnnotation?(item)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(item.colorRGBA?.swiftUIColor ?? Color.accentColor)
                                        .frame(width: 8, height: 8)
                                    Text(item.typeLabel)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("Page \(item.pageIndex + 1)")
                                        .font(.system(size: 10.5).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }

                                if !item.coveredText.isEmpty && item.coveredText != item.excerpt {
                                    Text(item.coveredText)
                                        .font(.system(size: 11.5))
                                        .italic()
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }

                                if !item.excerpt.isEmpty {
                                    Text(item.excerpt)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.primary)
                                        .lineLimit(3)
                                        .multilineTextAlignment(.leading)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(Color.primary.opacity(0.04))
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Edit Note…") { viewModel.onEditAnnotationNote?(item) }
                            Button("Delete", role: .destructive) { viewModel.onDeleteAnnotation?(item) }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            }
        }
    }

    // MARK: - Integrated Search Results Tab

    private var searchResultsTab: some View {
        VStack(spacing: 0) {
            HStack {
                if viewModel.isSearching {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Searching…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                } else if let error = viewModel.searchError {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if viewModel.searchQuery.isEmpty {
                    Text("Search Results")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                } else if viewModel.searchMatches.isEmpty {
                    Text("No matches for \"\(viewModel.searchQuery)\"")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    let countText = viewModel.searchMatches.count.formatted()
                        + (viewModel.searchIsTruncated ? "+" : "")
                    Text("\(countText) \(viewModel.searchMatches.count == 1 ? "match" : "matches")")
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            Divider()

            if viewModel.searchMatches.isEmpty {
                emptyState(
                    symbol: "magnifyingglass",
                    title: viewModel.searchQuery.isEmpty ? "No Active Search" : "No Matches",
                    subtitle: viewModel.searchQuery.isEmpty
                        ? "Press ⌘F or / to search this document."
                        : "Try a different search term or toggle case/regex."
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(viewModel.searchMatches.enumerated()), id: \.element.id) { index, match in
                                let isActive = (match.id == viewModel.activeSearchMatchID)
                                Button {
                                    viewModel.onSelectSearchMatch?(index)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("Page \(match.pageIndex + 1)")
                                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)

                                        Text(Self.highlightedSnippet(for: match))
                                            .font(.system(size: 12))
                                            .foregroundStyle(.primary)
                                            .lineLimit(3)
                                            .multilineTextAlignment(.leading)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 6)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7)
                                            .fill(isActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.035))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7)
                                            .strokeBorder(
                                                isActive ? Color.accentColor.opacity(0.45) : Color.clear,
                                                lineWidth: 0.75
                                            )
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(match.id)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 8)
                    }
                    .onChange(of: viewModel.activeSearchMatchID) { _, newID in
                        if let newID {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private func emptyState(symbol: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static func highlightedSnippet(for match: SearchMatch) -> AttributedString {
        var attributed = AttributedString(match.contextSnippet)
        if let swiftRange = Range(match.matchRangeInSnippet, in: match.contextSnippet),
           let attrRange = Range(swiftRange, in: attributed)
        {
            attributed[attrRange].font = .system(size: 12, weight: .semibold)
            attributed[attrRange].backgroundColor = Color.yellow.opacity(0.35)
        }
        return attributed
    }
}

@MainActor
private final class NonFocusingNSButton: NSButton {
    override var acceptsFirstResponder: Bool { false }
}

@MainActor
private struct NonFocusingIconButton: NSViewRepresentable {
    let systemSymbolName: String
    let pointSize: CGFloat
    let weight: NSFont.Weight
    let tintColor: NSColor
    let toolTip: String
    let action: () -> Void

    final class Coordinator: NSObject {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
        }

        @objc func handleClick(_ sender: Any?) {
            action()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeNSView(context: Context) -> NonFocusingNSButton {
        let button = NonFocusingNSButton(frame: .zero)
        button.isBordered = false
        button.bezelStyle = .inline
        button.imagePosition = .imageOnly
        button.refusesFirstResponder = true
        button.target = context.coordinator
        button.action = #selector(Coordinator.handleClick(_:))
        configure(button)
        return button
    }

    func updateNSView(_ nsView: NonFocusingNSButton, context: Context) {
        context.coordinator.action = action
        configure(nsView)
    }

    private func configure(_ button: NonFocusingNSButton) {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        button.image = NSImage(
            systemSymbolName: systemSymbolName,
            accessibilityDescription: toolTip
        )?.withSymbolConfiguration(config)
        button.contentTintColor = tintColor
        button.toolTip = toolTip
    }
}
