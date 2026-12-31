import Foundation

public extension DocumentRecord {
    /// Whether a file with new contents at this record's path looks like an update of the same
    /// document (a re-export, say) and not an unrelated PDF that reuses the filename.
    func isLikelyEarlierVersion(ofTitle newTitle: String, pageCount newPageCount: Int) -> Bool {
        title == newTitle && abs(newPageCount - pageCount) <= max(1, pageCount / 4)
    }
}
