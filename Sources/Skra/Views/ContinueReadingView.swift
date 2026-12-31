import AppKit
import CoreGraphics
import CoreImage
import PDFKit
import SkraCore
import SwiftUI

private actor CoverThumbnailRenderer {
    private let ciContext = CIContext(options: nil)

    func renderThumbnail(
        filePath: String,
        documentKey: String,
        theme: ColorTheme,
        darkPageOverride: Bool?,
        preservePhotos: Bool,
        colorThemeEngine: ColorThemeEngine,
        pageImageScanner: PageImageScanner
    ) -> CGImage? {
        let url = URL(fileURLWithPath: filePath)
        guard FileManager.default.fileExists(atPath: filePath),
              let document = PDFDocument(url: url),
              let page = document.page(at: 0)
        else {
            return nil
        }

        return PDFPageRenderer.renderThemedThumbnail(
            of: page,
            maxPixelSize: CGSize(width: 144, height: 192),
            theme: theme,
            darkPageOverride: darkPageOverride,
            preservePhotos: preservePhotos,
            cacheKey: PageCacheKey(documentKey: documentKey, pageIndex: 0),
            colorThemeEngine: colorThemeEngine,
            pageImageScanner: pageImageScanner,
            ciContext: ciContext
        )
    }
}

@MainActor
final class ContinueReadingViewModel: ObservableObject {
    @Published var searchQuery: String = "" {
        didSet {
            reload()
        }
    }
    @Published var items: [RecentDocumentSummary] = []
    @Published var thumbnails: [String: NSImage] = [:]
    @Published var errorMessage: String?

    private let store: SQLiteStore
    private let colorThemeEngine: ColorThemeEngine
    private let pageImageScanner: PageImageScanner
    private let renderer = CoverThumbnailRenderer()
    private var defaultTheme: ColorTheme
    private var inFlightKeys = Set<String>()
    private let isFingerprintOpen: (String) -> Bool

    let onOpenDocument: (URL) -> Void
    let onOpenFilePanel: () -> Void

    init(
        store: SQLiteStore,
        colorThemeEngine: ColorThemeEngine,
        pageImageScanner: PageImageScanner,
        defaultTheme: ColorTheme,
        isFingerprintOpen: @escaping (String) -> Bool = { _ in false },
        onOpenDocument: @escaping (URL) -> Void,
        onOpenFilePanel: @escaping () -> Void
    ) {
        self.store = store
        self.colorThemeEngine = colorThemeEngine
        self.pageImageScanner = pageImageScanner
        self.defaultTheme = defaultTheme
        self.isFingerprintOpen = isFingerprintOpen
        self.onOpenDocument = onOpenDocument
        self.onOpenFilePanel = onOpenFilePanel
        reload()
    }

    func updateDefaultTheme(_ theme: ColorTheme) {
        guard defaultTheme != theme else { return }
        defaultTheme = theme
        thumbnails.removeAll()
        inFlightKeys.removeAll()
        requestThumbnailsForVisibleItems()
    }

    func reload() {
        do {
            let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            items = try store.recentDocuments(limit: 50, query: query.isEmpty ? nil : query)
            errorMessage = nil
            requestThumbnailsForVisibleItems()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeFromRecent(fingerprint: String) {
        if isFingerprintOpen(fingerprint) {
            errorMessage = "Close the open tab for this document before removing it from Recent."
            return
        }
        do {
            try store.removeDocument(fingerprint: fingerprint)
            thumbnails = thumbnails.filter { !$0.key.hasPrefix("\(fingerprint):") }
            reload()
        } catch {
            errorMessage = "Could not remove document: \(error.localizedDescription)"
        }
    }

    func thumbnail(for summary: RecentDocumentSummary) -> NSImage? {
        thumbnails[thumbnailCacheKey(for: summary)]
    }

    func effectiveTheme(for summary: RecentDocumentSummary) -> ColorTheme {
        summary.readingState?.themeOverride ?? defaultTheme
    }

    private func thumbnailCacheKey(for summary: RecentDocumentSummary) -> String {
        let theme = effectiveTheme(for: summary)
        let darkOverride = summary.readingState?.darkPageOverride.map { $0 ? "1" : "0" } ?? "a"
        let preserve = (summary.readingState?.preservePhotos ?? true) ? "1" : "0"
        return "\(summary.document.fingerprint):\(theme.rawValue):\(darkOverride):\(preserve)"
    }

    private func requestThumbnailsForVisibleItems() {
        for summary in items {
            let key = thumbnailCacheKey(for: summary)
            if thumbnails[key] != nil || inFlightKeys.contains(key) {
                continue
            }
            inFlightKeys.insert(key)

            let filePath = summary.document.lastPath
            let documentKey = summary.document.fingerprint
            let theme = effectiveTheme(for: summary)
            let darkOverride = summary.readingState?.darkPageOverride
            let preservePhotos = summary.readingState?.preservePhotos ?? true
            let engine = colorThemeEngine
            let scanner = pageImageScanner
            let renderer = renderer

            Task { [weak self] in
                let cgImage = await renderer.renderThumbnail(
                    filePath: filePath,
                    documentKey: documentKey,
                    theme: theme,
                    darkPageOverride: darkOverride,
                    preservePhotos: preservePhotos,
                    colorThemeEngine: engine,
                    pageImageScanner: scanner
                )
                guard let self else { return }
                self.inFlightKeys.remove(key)
                if let cgImage {
                    let size = NSSize(
                        width: CGFloat(cgImage.width) / 2.0,
                        height: CGFloat(cgImage.height) / 2.0
                    )
                    self.thumbnails[key] = NSImage(cgImage: cgImage, size: size)
                }
            }
        }
    }
}

struct ContinueReadingView: View {
    @ObservedObject var viewModel: ContinueReadingViewModel

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Continue Reading")
                        .font(.system(size: 18, weight: .semibold))
                    Text("Pick up where you left off or open a PDF.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    viewModel.onOpenFilePanel()
                } label: {
                    Label("Open PDF…", systemImage: "folder")
                }
                .keyboardShortcut("o", modifiers: [.command])
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)

            // Search bar
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Filter recent PDFs by title or filename…", text: $viewModel.searchQuery)
                    .textFieldStyle(.plain)
                if !viewModel.searchQuery.isEmpty {
                    Button {
                        viewModel.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            Divider()

            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
            }

            if viewModel.items.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(viewModel.items, id: \.document.fingerprint) { summary in
                            RecentDocumentRow(
                                summary: summary,
                                thumbnail: viewModel.thumbnail(for: summary),
                                theme: viewModel.effectiveTheme(for: summary),
                                onOpen: {
                                    viewModel.onOpenDocument(URL(fileURLWithPath: summary.document.lastPath))
                                },
                                onRemove: {
                                    viewModel.removeFromRecent(fingerprint: summary.document.fingerprint)
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
        }
        .frame(minWidth: 560, minHeight: 420)
        .onAppear {
            viewModel.reload()
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "doc.richtext")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)
            Text(viewModel.searchQuery.isEmpty ? "No Recent Documents" : "No Matching Documents")
                .font(.headline)
            Text(
                viewModel.searchQuery.isEmpty
                    ? "Open a PDF to start reading with exact position resume and smart color themes."
                    : "Try a different title or filename search."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 340)

            Button("Open PDF…") {
                viewModel.onOpenFilePanel()
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
            Spacer()
        }
        .padding(24)
    }
}

private struct RecentDocumentRow: View {
    let summary: RecentDocumentSummary
    let thumbnail: NSImage?
    let theme: ColorTheme
    let onOpen: () -> Void
    let onRemove: () -> Void

    private var fileExists: Bool {
        FileManager.default.fileExists(atPath: summary.document.lastPath)
    }

    private var currentPageDisplay: Int {
        min(summary.document.pageCount, max(1, (summary.readingState?.pageIndex ?? 0) + 1))
    }

    var body: some View {
        HStack(spacing: 14) {
            // Themed cover thumbnail
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.primary.opacity(0.06))
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                } else {
                    Image(systemName: fileExists ? "doc.fill" : "exclamationmark.triangle")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 54, height: 72)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
            )

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(summary.document.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !fileExists {
                        Text("Moved or Missing")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.12), in: Capsule())
                    }
                }

                Text(URL(fileURLWithPath: summary.document.lastPath).lastPathComponent)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 10) {
                    ProgressView(value: summary.progressFraction)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 160)

                    Text("Page \(currentPageDisplay) of \(summary.document.pageCount)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)

                    Text("·")
                        .foregroundStyle(.tertiary)

                    Text("\(Int((summary.progressFraction * 100.0).rounded()))%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)

                    Text("·")
                        .foregroundStyle(.tertiary)

                    Text(theme.displayName)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Button("Open") {
                    onOpen()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    onRemove()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(5)
                }
                .buttonStyle(.plain)
                .help("Remove from Recent")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            onOpen()
        }
        .contextMenu {
            Button("Open") {
                onOpen()
            }
            Divider()
            Button("Remove from Recent", role: .destructive) {
                onRemove()
            }
        }
    }
}
