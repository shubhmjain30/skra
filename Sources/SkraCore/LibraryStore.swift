import Foundation
import SQLite3

public struct LibraryFile: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let path: String
    public let title: String
    public let pageCount: Int
    public let tags: [String]
    let fingerprint: String
    let revision: FileRevision
}

public struct LibraryHit: Identifiable, Equatable, Sendable {
    public let file: LibraryFile
    public let pageIndex: Int
    public let snippet: String
    /// The first matching text, as it appears in `snippet`.
    public let matchedText: String

    public var id: String { "\(file.id)-\(pageIndex)" }
}

/// The text index, tags and watched folders behind the library.
///
/// This has its own database so that a long search or indexing run never holds up saving a reading
/// position. Everything in it except folders and tags can be rebuilt from the PDFs.
public final class LibraryStore: @unchecked Sendable {
    /// Page rows are numbered `file id * pagesPerFile + page index`, so a file's rows are one range.
    private static let pagesPerFile: Int64 = 1_000_000

    private let lock = NSLock()
    private let db: OpaquePointer

    public init(databaseURL: URL?) throws {
        if let databaseURL {
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let code = sqlite3_open_v2(databaseURL?.path ?? ":memory:", &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            let error = SQLiteStore.makeDatabaseError(db: handle, code: code)
            sqlite3_close_v2(handle)
            throw error
        }
        db = handle
        sqlite3_busy_timeout(db, 5000)
        try SQLiteStore.execSQL(
            """
            PRAGMA journal_mode = WAL;
            CREATE TABLE IF NOT EXISTS folders (path TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS files (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                path TEXT NOT NULL UNIQUE,
                fingerprint TEXT NOT NULL,
                size INTEGER NOT NULL,
                modified_at REAL NOT NULL,
                file_id INTEGER NOT NULL,
                title TEXT NOT NULL,
                page_count INTEGER NOT NULL,
                tags TEXT NOT NULL DEFAULT ''
            );
            CREATE VIRTUAL TABLE IF NOT EXISTS pages USING fts5(
                content, tokenize = 'unicode61 remove_diacritics 2'
            );
            """,
            db: db
        )
    }

    deinit {
        sqlite3_close_v2(db)
    }

    // MARK: - Folders

    public func folders() throws -> [String] {
        try rows("SELECT path FROM folders ORDER BY path;") { SQLiteStore.readOptionalText($0, column: 0) ?? "" }
    }

    /// Stores the real path, which is the one that listing the folder returns for its files.
    public func addFolder(_ path: String) throws {
        let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.canonicalPathKey])
        try run("INSERT OR IGNORE INTO folders (path) VALUES (?1);", values.canonicalPath ?? path)
    }

    /// - Parameter path: as returned by `folders()`.
    ///
    /// Also forgets the folder's files and their tags, unless another watched folder contains them.
    public func removeFolder(_ path: String) throws {
        try run("DELETE FROM folders WHERE path = ?1;", path)
        let remaining = try folders()
        for file in try files() where !remaining.contains(where: { Self.folder($0, contains: file.path) }) {
            try remove(file)
        }
    }

    static func folder(_ folder: String, contains path: String) -> Bool {
        path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }

    // MARK: - Files

    private static let fileColumns =
        "f.id, f.path, f.title, f.page_count, f.tags, f.fingerprint, f.size, f.modified_at, f.file_id"

    public func files() throws -> [LibraryFile] {
        try rows("SELECT \(Self.fileColumns) FROM files f ORDER BY f.title COLLATE NOCASE;", read: Self.readFile)
    }

    private static func readFile(_ row: OpaquePointer) -> LibraryFile {
        LibraryFile(
            id: sqlite3_column_int64(row, 0),
            path: SQLiteStore.readOptionalText(row, column: 1) ?? "",
            title: SQLiteStore.readOptionalText(row, column: 2) ?? "",
            pageCount: Int(sqlite3_column_int64(row, 3)),
            tags: (SQLiteStore.readOptionalText(row, column: 4) ?? "").split(separator: "\n").map(String.init),
            fingerprint: SQLiteStore.readOptionalText(row, column: 5) ?? "",
            revision: FileRevision(
                size: UInt64(bitPattern: sqlite3_column_int64(row, 6)),
                modifiedAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row, 7)),
                fileID: UInt64(bitPattern: sqlite3_column_int64(row, 8))
            )
        )
    }

    /// Trims tags and drops empty and repeated ones.
    public func setTags(_ tags: [String], forFile id: Int64) throws {
        var seen = Set<String>()
        let cleaned = tags
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        try run("UPDATE files SET tags = ?1 WHERE id = ?2;", cleaned.joined(separator: "\n"), id)
    }

    func remove(_ file: LibraryFile) throws {
        try transaction {
            try deletePages(ofFile: file.id)
            try runUnlocked("DELETE FROM files WHERE id = ?1;", [file.id])
        }
    }

    /// Keeps a renamed or moved file's tags and text.
    func move(_ file: LibraryFile, to path: String, revision: FileRevision) throws {
        try run(
            "UPDATE files SET path = ?1, size = ?2, modified_at = ?3, file_id = ?4 WHERE id = ?5;",
            path, Int64(bitPattern: revision.size), revision.modifiedAt.timeIntervalSinceReferenceDate,
            Int64(bitPattern: revision.fileID), file.id
        )
    }

    /// Adds a file, or replaces what is known about the one at the same path, keeping its tags.
    func save(path: String, title: String, fingerprint: String, revision: FileRevision, pageTexts: [String]) throws {
        try transaction {
            try runUnlocked(
                """
                INSERT INTO files (path, fingerprint, size, modified_at, file_id, title, page_count)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                ON CONFLICT(path) DO UPDATE SET
                    fingerprint = excluded.fingerprint, size = excluded.size, modified_at = excluded.modified_at,
                    file_id = excluded.file_id, title = excluded.title, page_count = excluded.page_count;
                """,
                [
                    path, fingerprint, Int64(bitPattern: revision.size),
                    revision.modifiedAt.timeIntervalSinceReferenceDate, Int64(bitPattern: revision.fileID),
                    title, Int64(pageTexts.count),
                ]
            )
            let id = try rowsUnlocked("SELECT id FROM files WHERE path = ?1;", [path]) { sqlite3_column_int64($0, 0) }[0]
            try deletePages(ofFile: id)
            for (index, text) in pageTexts.enumerated() where !text.isEmpty {
                try runUnlocked(
                    "INSERT INTO pages (rowid, content) VALUES (?1, ?2);", [id * Self.pagesPerFile + Int64(index), text]
                )
            }
        }
    }

    private func deletePages(ofFile id: Int64) throws {
        try runUnlocked(
            "DELETE FROM pages WHERE rowid BETWEEN ?1 AND ?2;",
            [id * Self.pagesPerFile, (id + 1) * Self.pagesPerFile - 1]
        )
    }

    // MARK: - Search

    /// Finds pages containing every word of `query`, best matches first. Words in "quotes" must be together.
    public func search(_ query: String, limit: Int = 200) throws -> [LibraryHit] {
        guard let match = Self.matchExpression(for: query) else { return [] }
        let sql = """
        SELECT \(Self.fileColumns), p.rowid, snippet(pages, 0, char(1), char(2), '…', 16)
        FROM pages p JOIN files f ON f.id = p.rowid / \(Self.pagesPerFile)
        WHERE pages MATCH ?1 ORDER BY rank LIMIT ?2;
        """
        return try rows(sql, match, Int64(limit)) { row in
            let marked = (SQLiteStore.readOptionalText(row, column: 10) ?? "")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let first = marked.split(separator: "\u{1}", maxSplits: 1, omittingEmptySubsequences: false)
                .dropFirst().first?.prefix { $0 != "\u{2}" } ?? ""
            return LibraryHit(
                file: Self.readFile(row),
                pageIndex: Int(sqlite3_column_int64(row, 9) % Self.pagesPerFile),
                snippet: marked.filter { $0 != "\u{1}" && $0 != "\u{2}" },
                matchedText: String(first)
            )
        }
    }

    /// Turns typed text into an FTS5 query. Everything is quoted, so no character has special meaning.
    static func matchExpression(for query: String) -> String? {
        var terms: [String] = []
        for (index, part) in query.split(separator: "\"", omittingEmptySubsequences: false).enumerated() {
            if index.isMultiple(of: 2) {
                terms += part.split(whereSeparator: \.isWhitespace).map(String.init)
            } else {
                terms.append(String(part))
            }
        }
        terms = terms.filter { $0.contains { $0.isLetter || $0.isNumber } }
        guard !terms.isEmpty else { return nil }
        // The last word may still be being typed.
        return terms.map { "\"\($0)\"" }.joined(separator: " ") + (query.hasSuffix("\"") ? "" : "*")
    }

    /// Finds pages matching a regular expression. This reads every page, so it is much slower.
    public func search(regex pattern: String, limit: Int = 200, isCancelled: () -> Bool = { false }) throws -> [LibraryHit] {
        var hits: [LibraryHit] = []
        let query = SearchQuery(pattern: pattern, isRegex: true)
        for file in try files() {
            // One file at a time, so that indexing can continue in between.
            let pages = try rows(
                "SELECT rowid, content FROM pages WHERE rowid BETWEEN ?1 AND ?2;",
                file.id * Self.pagesPerFile, (file.id + 1) * Self.pagesPerFile - 1
            ) { (Int(sqlite3_column_int64($0, 0) % Self.pagesPerFile), SQLiteStore.readOptionalText($0, column: 1) ?? "") }
            for (pageIndex, text) in pages {
                if isCancelled() { return [] }
                let result = try DocumentSearchEngine.search(
                    pageTexts: [text], query: query, maxMatches: 1, isCancelled: isCancelled
                )
                guard let match = result.matches.first else { continue }
                hits.append(LibraryHit(
                    file: file, pageIndex: pageIndex, snippet: match.contextSnippet,
                    matchedText: (match.contextSnippet as NSString).substring(with: match.matchRangeInSnippet)
                ))
                if hits.count >= limit { return hits }
            }
        }
        return hits
    }

    // MARK: - SQLite

    private func transaction(_ body: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        try SQLiteStore.withTransaction(db: db, body)
    }

    private func run(_ sql: String, _ values: Any...) throws {
        lock.lock()
        defer { lock.unlock() }
        try runUnlocked(sql, values)
    }

    private func runUnlocked(_ sql: String, _ values: [Any]) throws {
        _ = try rowsUnlocked(sql, values) { _ in }
    }

    private func rows<T>(_ sql: String, _ values: Any..., read: (OpaquePointer) -> T) throws -> [T] {
        lock.lock()
        defer { lock.unlock() }
        return try rowsUnlocked(sql, values, read: read)
    }

    private func rowsUnlocked<T>(_ sql: String, _ values: [Any], read: (OpaquePointer) -> T) throws -> [T] {
        let statement = try SQLiteStore.prepare(sql, db: db)
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let text as String: try SQLiteStore.bindText(statement, index: index, value: text, db: db)
            case let number as Int64: try SQLiteStore.bindInt64(statement, index: index, value: number, db: db)
            case let number as Double: try SQLiteStore.bindDouble(statement, index: index, value: number, db: db)
            default: preconditionFailure("Unsupported SQLite value \(type(of: value))")
            }
        }
        var result: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: result.append(read(statement))
            case SQLITE_DONE: return result
            case let code: throw SQLiteStore.makeDatabaseError(db: db, code: code)
            }
        }
    }
}
