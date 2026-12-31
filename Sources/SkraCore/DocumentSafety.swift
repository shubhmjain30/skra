import Foundation
import PDFKit

/// Identifies one on-disk version of a file, so a save can tell whether something else replaced it.
public struct FileRevision: Equatable, Sendable {
    public let size: UInt64
    public let modifiedAt: Date
    public let fileID: UInt64

    /// Returns `nil` when the file is missing or unreadable.
    public static func current(of url: URL) -> FileRevision? {
        let path = url.resolvingSymlinksInPath().path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? NSNumber,
              let modifiedAt = attributes[.modificationDate] as? Date,
              let fileID = attributes[.systemFileNumber] as? NSNumber
        else {
            return nil
        }
        return FileRevision(
            size: size.uint64Value,
            modifiedAt: modifiedAt,
            fileID: fileID.uint64Value
        )
    }
}

/// Detects form-field edits, which PDFKit makes without telling the app.
/// Only pages that have been on screen are tracked, since those are the only ones a user can edit.
public struct FormEditTracker {
    private var baselines: [Int: [String]] = [:]

    public init() {}

    public mutating func trackPage(at pageIndex: Int, in document: PDFDocument) {
        guard baselines[pageIndex] == nil, let page = document.page(at: pageIndex) else { return }
        baselines[pageIndex] = Self.fieldValues(on: page)
    }

    public func hasChanges(in document: PDFDocument) -> Bool {
        baselines.contains { pageIndex, baseline in
            document.page(at: pageIndex).map(Self.fieldValues) != baseline
        }
    }

    /// Treats the current field values as saved.
    public mutating func markSaved(in document: PDFDocument) {
        for pageIndex in baselines.keys {
            baselines[pageIndex] = document.page(at: pageIndex).map(Self.fieldValues)
        }
    }

    private static func fieldValues(on page: PDFPage) -> [String] {
        page.annotations.filter { $0.type == "Widget" }.map {
            "\($0.fieldName ?? "")\u{0}\($0.widgetStringValue ?? "")\u{0}\($0.buttonWidgetState.rawValue)"
        }
    }
}

public extension OpenTabEntry {
    var isOnDisconnectedVolume: Bool {
        let parts = URL(fileURLWithPath: filePath).pathComponents
        guard parts.count > 3, parts[1] == "Volumes" else { return false }
        return !FileManager.default.fileExists(atPath: "/Volumes/\(parts[2])")
    }
}

public extension DocumentRecord {
    /// Whether a file with new contents at this record's path looks like an update of the same
    /// document (a re-export, say) and not an unrelated PDF that reuses the filename.
    func isLikelyEarlierVersion(ofTitle newTitle: String, pageCount newPageCount: Int) -> Bool {
        title == newTitle && abs(newPageCount - pageCount) <= max(1, pageCount / 4)
    }
}
