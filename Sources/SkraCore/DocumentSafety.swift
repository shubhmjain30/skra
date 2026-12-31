import Foundation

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

public extension DocumentRecord {
    /// Whether a file with new contents at this record's path looks like an update of the same
    /// document (a re-export, say) and not an unrelated PDF that reuses the filename.
    func isLikelyEarlierVersion(ofTitle newTitle: String, pageCount newPageCount: Int) -> Bool {
        title == newTitle && abs(newPageCount - pageCount) <= max(1, pageCount / 4)
    }
}
