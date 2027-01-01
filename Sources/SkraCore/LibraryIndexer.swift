import Foundation
import PDFKit

/// Brings the library up to date with the PDFs in its watched folders.
public enum LibraryIndexer {
    /// - Parameter onProgress: called with the number of files read so far and the number to read.
    public static func update(
        _ store: LibraryStore,
        onProgress: (Int, Int) -> Void = { _, _ in },
        isCancelled: () -> Bool = { false }
    ) throws {
        // A missing folder may be on a disk that is not connected, so its files are left alone.
        let folders = try store.folders().filter { FileManager.default.fileExists(atPath: $0) }
        let known = try store.files().filter { file in
            folders.contains { LibraryStore.folder($0, contains: file.path) }
        }
        let knownByPath = Dictionary(uniqueKeysWithValues: known.map { ($0.path, $0) })

        var found = Set<String>()
        var changed: [(path: String, revision: FileRevision)] = []
        for folder in folders {
            guard !isCancelled() else { return }
            for url in pdfs(in: URL(fileURLWithPath: folder, isDirectory: true)) where found.insert(url.path).inserted {
                // Reading a file that is only in iCloud would download it.
                guard isDownloaded(url), let revision = FileRevision.current(of: url) else { continue }
                if knownByPath[url.path]?.revision != revision {
                    changed.append((url.path, revision))
                }
            }
        }

        var missing = Dictionary(grouping: known.filter { !found.contains($0.path) }, by: \.fingerprint)
        for (index, item) in changed.enumerated() {
            guard !isCancelled() else { return }
            onProgress(index, changed.count)
            try autoreleasepool {
                let url = URL(fileURLWithPath: item.path)
                // Skip files that disappear or cannot be read, and try them again next time.
                guard let fingerprint = try? FileFingerprint.compute(for: url) else { return }
                if knownByPath[item.path] == nil, let moved = missing[fingerprint]?.popLast() {
                    try store.move(moved, to: item.path, revision: item.revision)
                    return
                }
                guard let document = PDFDocument(url: url) else { return }
                try store.save(
                    path: item.path,
                    title: title(of: document, at: url),
                    fingerprint: fingerprint,
                    revision: item.revision,
                    pageTexts: (0..<document.pageCount).map { index in
                        autoreleasepool { joinHyphenatedWords(document.page(at: index)?.string ?? "") }
                    }
                )
            }
        }
        for file in missing.values.joined() {
            try store.remove(file)
        }
    }

    private static func pdfs(in folder: URL) -> [URL] {
        let files = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )
        return (files?.allObjects as? [URL] ?? []).filter { $0.pathExtension.lowercased() == "pdf" }
    }

    private static func isDownloaded(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        return values?.isUbiquitousItem != true || values?.ubiquitousItemDownloadingStatus != .notDownloaded
    }

    private static func title(of document: PDFDocument, at url: URL) -> String {
        let title = (document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? url.deletingPathExtension().lastPathComponent : title
    }

    static func joinHyphenatedWords(_ text: String) -> String {
        text.replacingOccurrences(
            of: "(?<=\\p{L})[-\u{2010}\u{00AD}]\\R(?=\\p{Ll})", with: "", options: .regularExpression
        )
    }
}
