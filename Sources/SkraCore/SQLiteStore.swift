import Foundation
import SQLite3

public final class SQLiteStore: @unchecked Sendable {
    public static let currentSchemaVersion: Int = 2

    private static var sqliteTransient: sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }

    private struct TabKey: Hashable {
        let windowGroup: Int
        let tabOrder: Int
    }

    private let lock = NSLock()
    private var db: OpaquePointer?

    /// Opens or creates a SQLite database at `databaseURL` (creating parent directories if needed).
    /// Enables WAL mode (for disk DBs), `PRAGMA foreign_keys = ON`, `sqlite3_busy_timeout(db, 5000)`,
    /// and migrates schema to `currentSchemaVersion`.
    public init(databaseURL: URL) throws {
        guard databaseURL.isFileURL else {
            throw SkraError.invalidInput(field: "databaseURL", reason: "Database URL must be a file URL")
        }

        let parentDirectory = databaseURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parentDirectory,
                withIntermediateDirectories: true
            )
        } catch {
            throw SkraError.databaseFailure(
                code: SQLITE_CANTOPEN,
                message: "Could not create parent directory \(parentDirectory.path): \(error.localizedDescription)"
            )
        }

        self.db = try Self.openAndInitialize(path: databaseURL.path, enableWAL: true)
    }

    private init(inMemoryPath: String) throws {
        self.db = try Self.openAndInitialize(path: inMemoryPath, enableWAL: false)
    }

    /// Creates an isolated in-memory SQLite database with the full schema initialized.
    public static func inMemory() throws -> SQLiteStore {
        try SQLiteStore(inMemoryPath: ":memory:")
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    public func schemaVersion() throws -> Int {
        try withLock { db in
            try Self.queryUserVersion(db: db)
        }
    }

    public func upsertDocument(_ document: DocumentRecord) throws {
        let normalizedPath = try Self.validateDocument(document)

        try withLock { db in
            try Self.upsertDocumentUnlocked(document, normalizedPath: normalizedPath, db: db)
        }
    }

    public func document(fingerprint: String) throws -> DocumentRecord? {
        try Self.validateNonBlank(fingerprint, field: "fingerprint")

        return try withLock { db in
            let sql = """
            SELECT fingerprint, last_path, title, page_count, last_opened_at
            FROM documents
            WHERE fingerprint = ?1
            LIMIT 1;
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            try Self.bindText(stmt, index: 1, value: fingerprint, db: db)

            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                return try Self.decodeDocument(from: stmt, startColumn: 0)
            }
            if rc == SQLITE_DONE {
                return nil
            }
            throw Self.makeDatabaseError(db: db, code: rc)
        }
    }

    public func document(byPath path: String) throws -> DocumentRecord? {
        try Self.validateNonBlank(path, field: "path")
        let normalizedPath = Self.normalizePath(path)

        return try withLock { db in
            let sql = """
            SELECT fingerprint, last_path, title, page_count, last_opened_at
            FROM documents
            WHERE last_path = ?1
            ORDER BY last_opened_at DESC, fingerprint ASC
            LIMIT 1;
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            try Self.bindText(stmt, index: 1, value: normalizedPath, db: db)

            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                return try Self.decodeDocument(from: stmt, startColumn: 0)
            }
            if rc == SQLITE_DONE {
                return nil
            }
            throw Self.makeDatabaseError(db: db, code: rc)
        }
    }

    public func removeDocument(fingerprint: String) throws {
        try Self.validateNonBlank(fingerprint, field: "fingerprint")

        try withLock { db in
            try Self.removeDocumentUnlocked(fingerprint: fingerprint, db: db)
        }
    }

    public func saveReadingState(_ state: ReadingState) throws {
        try Self.validateReadingState(state)

        try withLock { db in
            try Self.saveReadingStateUnlocked(state, db: db)
        }
    }

    /// Atomically upserts `newDocument`, saves `state`, migrates or clamps `bookmarks` and `jump_marks`,
    /// and optionally deletes `oldFingerprint` when `deleteOldIfUnused && oldFingerprint != newDocument.fingerprint`.
    public func migrateDocumentFingerprint(
        from oldFingerprint: String,
        to newDocument: DocumentRecord,
        state: ReadingState,
        deleteOldIfUnused: Bool
    ) throws {
        try Self.validateNonBlank(oldFingerprint, field: "oldFingerprint")
        let normalizedPath = try Self.validateDocument(newDocument)
        try Self.validateReadingState(state)
        guard state.fingerprint == newDocument.fingerprint else {
            throw SkraError.invalidInput(
                field: "state",
                reason: "state.fingerprint must match newDocument.fingerprint"
            )
        }

        let maxPageIndex = newDocument.pageCount - 1

        try withLock { db in
            try Self.withTransaction(db: db) {
                try Self.upsertDocumentUnlocked(newDocument, normalizedPath: normalizedPath, db: db)
                try Self.saveReadingStateUnlocked(state, db: db)

                if oldFingerprint == newDocument.fingerprint {
                    try Self.clampDocumentAnnotationsInPlaceUnlocked(
                        fingerprint: newDocument.fingerprint,
                        maxPageIndex: maxPageIndex,
                        db: db
                    )
                } else {
                    try Self.migrateBookmarksUnlocked(
                        from: oldFingerprint,
                        to: newDocument.fingerprint,
                        maxPageIndex: maxPageIndex,
                        db: db
                    )
                    try Self.migrateJumpMarksUnlocked(
                        from: oldFingerprint,
                        to: newDocument.fingerprint,
                        maxPageIndex: maxPageIndex,
                        db: db
                    )
                    if deleteOldIfUnused {
                        try Self.removeDocumentUnlocked(fingerprint: oldFingerprint, db: db)
                    }
                }
            }
        }
    }

    public func readingState(fingerprint: String) throws -> ReadingState? {
        try Self.validateNonBlank(fingerprint, field: "fingerprint")

        return try withLock { db in
            let sql = """
            SELECT
                fingerprint,
                page_index,
                point_x,
                point_y,
                scale_factor,
                auto_scales,
                display_mode,
                first_page_is_cover,
                margin_crop_enabled,
                preserve_photos,
                theme_override,
                dark_page_override
            FROM reading_state
            WHERE fingerprint = ?1
            LIMIT 1;
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            try Self.bindText(stmt, index: 1, value: fingerprint, db: db)

            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                return try Self.decodeReadingState(from: stmt, startColumn: 0)
            }
            if rc == SQLITE_DONE {
                return nil
            }
            throw Self.makeDatabaseError(db: db, code: rc)
        }
    }

    public func recentDocuments(limit: Int = 50, query: String? = nil) throws -> [RecentDocumentSummary] {
        guard limit >= 1 else {
            throw SkraError.invalidInput(field: "limit", reason: "limit must be at least 1")
        }

        let trimmedQuery: String? = {
            guard let raw = query?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            return raw
        }()

        return try withLock { db in
            let baseSQL = """
            SELECT
                d.fingerprint,
                d.last_path,
                d.title,
                d.page_count,
                d.last_opened_at,
                r.fingerprint,
                r.page_index,
                r.point_x,
                r.point_y,
                r.scale_factor,
                r.auto_scales,
                r.display_mode,
                r.first_page_is_cover,
                r.margin_crop_enabled,
                r.preserve_photos,
                r.theme_override,
                r.dark_page_override
            FROM documents d
            LEFT JOIN reading_state r ON r.fingerprint = d.fingerprint
            WHERE NOT EXISTS (
                SELECT 1 FROM documents newer
                WHERE newer.last_path = d.last_path
                  AND (newer.last_opened_at > d.last_opened_at
                       OR (newer.last_opened_at = d.last_opened_at AND newer.fingerprint < d.fingerprint))
            )
            ORDER BY d.last_opened_at DESC, d.fingerprint ASC
            """
            let sql = trimmedQuery == nil ? "\(baseSQL)\nLIMIT ?1;" : "\(baseSQL);"

            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            if trimmedQuery == nil {
                try Self.bindInt64(stmt, index: 1, value: Int64(limit), db: db)
            }

            var results: [RecentDocumentSummary] = []
            results.reserveCapacity(min(limit, 64))

            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE {
                    break
                }
                guard rc == SQLITE_ROW else {
                    throw Self.makeDatabaseError(db: db, code: rc)
                }

                let document = try Self.decodeDocument(from: stmt, startColumn: 0)

                if let activeQuery = trimmedQuery {
                    let fileName = URL(fileURLWithPath: document.lastPath).lastPathComponent
                    let matchesTitle = document.title.localizedCaseInsensitiveContains(activeQuery)
                    let matchesFileName = fileName.localizedCaseInsensitiveContains(activeQuery)
                    if !matchesTitle && !matchesFileName {
                        continue
                    }
                }

                let state: ReadingState?
                if sqlite3_column_type(stmt, 5) == SQLITE_NULL {
                    state = nil
                } else {
                    state = try Self.decodeReadingState(from: stmt, startColumn: 5)
                }

                results.append(RecentDocumentSummary(document: document, readingState: state))
                if results.count >= limit {
                    break
                }
            }

            return results
        }
    }

    public func saveOpenTabs(_ tabs: [OpenTabEntry]) throws {
        var seenKeys = Set<TabKey>()
        seenKeys.reserveCapacity(tabs.count)

        for entry in tabs {
            guard entry.windowGroup >= 0 else {
                throw SkraError.invalidInput(field: "windowGroup", reason: "windowGroup must be non-negative")
            }
            guard entry.tabOrder >= 0 else {
                throw SkraError.invalidInput(field: "tabOrder", reason: "tabOrder must be non-negative")
            }
            try Self.validateNonBlank(entry.fingerprint, field: "fingerprint")
            try Self.validateNonBlank(entry.filePath, field: "filePath")

            let key = TabKey(windowGroup: entry.windowGroup, tabOrder: entry.tabOrder)
            guard seenKeys.insert(key).inserted else {
                throw SkraError.invalidInput(
                    field: "tabs",
                    reason: "Duplicate (windowGroup, tabOrder) pair (\(entry.windowGroup), \(entry.tabOrder))"
                )
            }
        }

        try withLock { db in
            try Self.withTransaction(db: db) {
                try Self.execSQL("DELETE FROM open_tabs;", db: db)

                guard !tabs.isEmpty else {
                    return
                }

                let insertSQL = """
                INSERT INTO open_tabs (window_group, tab_order, fingerprint, file_path)
                VALUES (?1, ?2, ?3, ?4);
                """
                let stmt = try Self.prepare(insertSQL, db: db)
                defer { sqlite3_finalize(stmt) }

                for entry in tabs {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)

                    try Self.bindInt64(stmt, index: 1, value: Int64(entry.windowGroup), db: db)
                    try Self.bindInt64(stmt, index: 2, value: Int64(entry.tabOrder), db: db)
                    try Self.bindText(stmt, index: 3, value: entry.fingerprint, db: db)
                    try Self.bindText(stmt, index: 4, value: entry.filePath, db: db)

                    try Self.stepDone(stmt, db: db)
                }
            }
        }
    }

    public func loadOpenTabs() throws -> [OpenTabEntry] {
        try withLock { db in
            let sql = """
            SELECT window_group, tab_order, fingerprint, file_path
            FROM open_tabs
            ORDER BY window_group ASC, tab_order ASC;
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            var entries: [OpenTabEntry] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE {
                    break
                }
                guard rc == SQLITE_ROW else {
                    throw Self.makeDatabaseError(db: db, code: rc)
                }

                let windowGroup = Int(sqlite3_column_int64(stmt, 0))
                let tabOrder = Int(sqlite3_column_int64(stmt, 1))
                let fingerprint = try Self.readNonNullText(stmt, column: 2, name: "fingerprint")
                let filePath = try Self.readNonNullText(stmt, column: 3, name: "file_path")

                entries.append(
                    OpenTabEntry(
                        windowGroup: windowGroup,
                        tabOrder: tabOrder,
                        fingerprint: fingerprint,
                        filePath: filePath
                    )
                )
            }

            return entries
        }
    }

    public func addBookmark(
        fingerprint: String,
        pageIndex: Int,
        pointY: Double? = nil,
        label: String,
        createdAt: Int64
    ) throws -> BookmarkRecord {
        try Self.validateNonBlank(fingerprint, field: "fingerprint")
        guard pageIndex >= 0 else {
            throw SkraError.invalidInput(field: "pageIndex", reason: "pageIndex must be non-negative")
        }
        if let pointY {
            guard pointY.isFinite else {
                throw SkraError.invalidInput(field: "pointY", reason: "pointY must be finite")
            }
        }
        try Self.validateNonBlank(label, field: "label")
        guard createdAt >= 0 else {
            throw SkraError.invalidInput(field: "createdAt", reason: "createdAt must be non-negative")
        }

        return try withLock { db in
            let sql = """
            INSERT INTO bookmarks (fingerprint, page_index, point_y, label, created_at)
            VALUES (?1, ?2, ?3, ?4, ?5);
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            try Self.bindText(stmt, index: 1, value: fingerprint, db: db)
            try Self.bindInt64(stmt, index: 2, value: Int64(pageIndex), db: db)
            if let pointY {
                try Self.bindDouble(stmt, index: 3, value: pointY, db: db)
            } else {
                try Self.bindNull(stmt, index: 3, db: db)
            }
            try Self.bindText(stmt, index: 4, value: label, db: db)
            try Self.bindInt64(stmt, index: 5, value: createdAt, db: db)

            try Self.stepDone(stmt, db: db)
            let insertedID = sqlite3_last_insert_rowid(db)

            return BookmarkRecord(
                id: insertedID,
                fingerprint: fingerprint,
                pageIndex: pageIndex,
                pointY: pointY,
                label: label,
                createdAt: createdAt
            )
        }
    }

    public func bookmarks(fingerprint: String) throws -> [BookmarkRecord] {
        try Self.validateNonBlank(fingerprint, field: "fingerprint")

        return try withLock { db in
            let sql = """
            SELECT id, fingerprint, page_index, point_y, label, created_at
            FROM bookmarks
            WHERE fingerprint = ?1
            ORDER BY page_index ASC, id ASC;
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            try Self.bindText(stmt, index: 1, value: fingerprint, db: db)

            var records: [BookmarkRecord] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE {
                    break
                }
                guard rc == SQLITE_ROW else {
                    throw Self.makeDatabaseError(db: db, code: rc)
                }
                records.append(try Self.decodeBookmark(from: stmt, startColumn: 0))
            }
            return records
        }
    }

    @discardableResult
    public func updateBookmarkLabel(id: Int64, label: String) throws -> Bool {
        guard id >= 1 else {
            throw SkraError.invalidInput(field: "id", reason: "id must be at least 1")
        }
        try Self.validateNonBlank(label, field: "label")

        return try withLock { db in
            let sql = """
            UPDATE bookmarks
            SET label = ?1
            WHERE id = ?2;
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            try Self.bindText(stmt, index: 1, value: label, db: db)
            try Self.bindInt64(stmt, index: 2, value: id, db: db)

            try Self.stepDone(stmt, db: db)
            return sqlite3_changes(db) > 0
        }
    }

    public func removeBookmark(id: Int64) throws {
        guard id >= 1 else {
            throw SkraError.invalidInput(field: "id", reason: "id must be at least 1")
        }

        try withLock { db in
            let sql = "DELETE FROM bookmarks WHERE id = ?1;"
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            try Self.bindInt64(stmt, index: 1, value: id, db: db)
            try Self.stepDone(stmt, db: db)
        }
    }

    public func toggleBookmark(
        fingerprint: String,
        pageIndex: Int,
        pointY: Double? = nil,
        defaultLabel: String? = nil,
        createdAt: Int64
    ) throws -> BookmarkRecord? {
        try Self.validateNonBlank(fingerprint, field: "fingerprint")
        guard pageIndex >= 0 else {
            throw SkraError.invalidInput(field: "pageIndex", reason: "pageIndex must be non-negative")
        }
        if let pointY {
            guard pointY.isFinite else {
                throw SkraError.invalidInput(field: "pointY", reason: "pointY must be finite")
            }
        }
        if let defaultLabel {
            try Self.validateNonBlank(defaultLabel, field: "label")
        }
        guard createdAt >= 0 else {
            throw SkraError.invalidInput(field: "createdAt", reason: "createdAt must be non-negative")
        }

        let resolvedLabel = defaultLabel ?? "Page \(pageIndex + 1)"

        return try withLock { db in
            try Self.withTransaction(db: db) {
                let deleteSQL = """
                DELETE FROM bookmarks
                WHERE fingerprint = ?1 AND page_index = ?2;
                """
                let deleteStmt = try Self.prepare(deleteSQL, db: db)
                defer { sqlite3_finalize(deleteStmt) }

                try Self.bindText(deleteStmt, index: 1, value: fingerprint, db: db)
                try Self.bindInt64(deleteStmt, index: 2, value: Int64(pageIndex), db: db)
                try Self.stepDone(deleteStmt, db: db)

                if sqlite3_changes(db) > 0 {
                    return nil
                }

                let insertSQL = """
                INSERT INTO bookmarks (fingerprint, page_index, point_y, label, created_at)
                VALUES (?1, ?2, ?3, ?4, ?5);
                """
                let insertStmt = try Self.prepare(insertSQL, db: db)
                defer { sqlite3_finalize(insertStmt) }

                try Self.bindText(insertStmt, index: 1, value: fingerprint, db: db)
                try Self.bindInt64(insertStmt, index: 2, value: Int64(pageIndex), db: db)
                if let pointY {
                    try Self.bindDouble(insertStmt, index: 3, value: pointY, db: db)
                } else {
                    try Self.bindNull(insertStmt, index: 3, db: db)
                }
                try Self.bindText(insertStmt, index: 4, value: resolvedLabel, db: db)
                try Self.bindInt64(insertStmt, index: 5, value: createdAt, db: db)
                try Self.stepDone(insertStmt, db: db)

                let insertedID = sqlite3_last_insert_rowid(db)
                return BookmarkRecord(
                    id: insertedID,
                    fingerprint: fingerprint,
                    pageIndex: pageIndex,
                    pointY: pointY,
                    label: resolvedLabel,
                    createdAt: createdAt
                )
            }
        }
    }

    public func setJumpMark(_ mark: JumpMarkRecord) throws {
        try Self.validateNonBlank(mark.fingerprint, field: "fingerprint")
        try Self.validateMarkKey(mark.markKey)
        guard mark.pageIndex >= 0 else {
            throw SkraError.invalidInput(field: "pageIndex", reason: "pageIndex must be non-negative")
        }
        guard mark.pointX.isFinite else {
            throw SkraError.invalidInput(field: "pointX", reason: "pointX must be finite")
        }
        guard mark.pointY.isFinite else {
            throw SkraError.invalidInput(field: "pointY", reason: "pointY must be finite")
        }
        guard mark.updatedAt >= 0 else {
            throw SkraError.invalidInput(field: "updatedAt", reason: "updatedAt must be non-negative")
        }

        try withLock { db in
            let sql = """
            INSERT INTO jump_marks (
                fingerprint,
                mark_key,
                page_index,
                point_x,
                point_y,
                updated_at
            )
            VALUES (?1, ?2, ?3, ?4, ?5, ?6)
            ON CONFLICT(fingerprint, mark_key) DO UPDATE SET
                page_index = excluded.page_index,
                point_x = excluded.point_x,
                point_y = excluded.point_y,
                updated_at = excluded.updated_at;
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            try Self.bindText(stmt, index: 1, value: mark.fingerprint, db: db)
            try Self.bindText(stmt, index: 2, value: mark.markKey, db: db)
            try Self.bindInt64(stmt, index: 3, value: Int64(mark.pageIndex), db: db)
            try Self.bindDouble(stmt, index: 4, value: mark.pointX, db: db)
            try Self.bindDouble(stmt, index: 5, value: mark.pointY, db: db)
            try Self.bindInt64(stmt, index: 6, value: mark.updatedAt, db: db)

            try Self.stepDone(stmt, db: db)
        }
    }

    public func jumpMark(fingerprint: String, markKey: String) throws -> JumpMarkRecord? {
        try Self.validateNonBlank(fingerprint, field: "fingerprint")
        try Self.validateMarkKey(markKey)

        return try withLock { db in
            let sql = """
            SELECT fingerprint, mark_key, page_index, point_x, point_y, updated_at
            FROM jump_marks
            WHERE fingerprint = ?1 AND mark_key = ?2
            LIMIT 1;
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            try Self.bindText(stmt, index: 1, value: fingerprint, db: db)
            try Self.bindText(stmt, index: 2, value: markKey, db: db)

            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                return try Self.decodeJumpMark(from: stmt, startColumn: 0)
            }
            if rc == SQLITE_DONE {
                return nil
            }
            throw Self.makeDatabaseError(db: db, code: rc)
        }
    }

    public func jumpMarks(fingerprint: String) throws -> [JumpMarkRecord] {
        try Self.validateNonBlank(fingerprint, field: "fingerprint")

        return try withLock { db in
            let sql = """
            SELECT fingerprint, mark_key, page_index, point_x, point_y, updated_at
            FROM jump_marks
            WHERE fingerprint = ?1
            ORDER BY mark_key ASC;
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            try Self.bindText(stmt, index: 1, value: fingerprint, db: db)

            var records: [JumpMarkRecord] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE {
                    break
                }
                guard rc == SQLITE_ROW else {
                    throw Self.makeDatabaseError(db: db, code: rc)
                }
                records.append(try Self.decodeJumpMark(from: stmt, startColumn: 0))
            }
            return records
        }
    }

    public func removeJumpMark(fingerprint: String, markKey: String) throws {
        try Self.validateNonBlank(fingerprint, field: "fingerprint")
        try Self.validateMarkKey(markKey)

        try withLock { db in
            let sql = """
            DELETE FROM jump_marks
            WHERE fingerprint = ?1 AND mark_key = ?2;
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            try Self.bindText(stmt, index: 1, value: fingerprint, db: db)
            try Self.bindText(stmt, index: 2, value: markKey, db: db)

            try Self.stepDone(stmt, db: db)
        }
    }

    /// Moves bookmarks and jump marks to their pages' new positions, and drops those on deleted pages.
    public func movePages(fingerprint: String, newIndices: [Int: Int]) throws {
        try Self.validateNonBlank(fingerprint, field: "fingerprint")

        try withLock { db in
            try Self.withTransaction(db: db) {
                for table in ["bookmarks", "jump_marks"] {
                    var rows: [(id: Int64, pageIndex: Int)] = []
                    let select = try Self.prepare(
                        "SELECT rowid, page_index FROM \(table) WHERE fingerprint = ?1;", db: db
                    )
                    defer { sqlite3_finalize(select) }
                    try Self.bindText(select, index: 1, value: fingerprint, db: db)
                    while sqlite3_step(select) == SQLITE_ROW {
                        rows.append((sqlite3_column_int64(select, 0), Int(sqlite3_column_int64(select, 1))))
                    }
                    for row in rows {
                        let newIndex = newIndices[row.pageIndex]
                        let sql = newIndex == nil
                            ? "DELETE FROM \(table) WHERE rowid = ?1;"
                            : "UPDATE \(table) SET page_index = ?2 WHERE rowid = ?1;"
                        let change = try Self.prepare(sql, db: db)
                        defer { sqlite3_finalize(change) }
                        try Self.bindInt64(change, index: 1, value: row.id, db: db)
                        if let newIndex {
                            try Self.bindInt64(change, index: 2, value: Int64(newIndex), db: db)
                        }
                        try Self.stepDone(change, db: db)
                    }
                }
            }
        }
    }

    public func savePreferences(_ prefs: AppPreferences) throws {
        guard (50...1000).contains(prefs.wordsPerMinute) else {
            throw SkraError.invalidInput(
                field: "wordsPerMinute",
                reason: "wordsPerMinute must be in 50...1000"
            )
        }
        try ShortcutAction.validateBindings(prefs.customKeybindings)
        let keybindingsJSON = try Self.encodeKeybindingsJSON(prefs.customKeybindings)

        try withLock { db in
            let sql = """
            INSERT INTO app_preferences (
                id,
                default_theme,
                default_display_mode,
                show_progress_bar,
                words_per_minute,
                single_key_shortcuts_enabled,
                keybindings_json
            )
            VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6)
            ON CONFLICT(id) DO UPDATE SET
                default_theme = excluded.default_theme,
                default_display_mode = excluded.default_display_mode,
                show_progress_bar = excluded.show_progress_bar,
                words_per_minute = excluded.words_per_minute,
                single_key_shortcuts_enabled = excluded.single_key_shortcuts_enabled,
                keybindings_json = excluded.keybindings_json;
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            try Self.bindText(stmt, index: 1, value: prefs.defaultTheme.rawValue, db: db)
            try Self.bindText(stmt, index: 2, value: prefs.defaultDisplayMode.rawValue, db: db)
            try Self.bindInt64(stmt, index: 3, value: prefs.showProgressBar ? 1 : 0, db: db)
            try Self.bindInt64(stmt, index: 4, value: Int64(prefs.wordsPerMinute), db: db)
            try Self.bindInt64(stmt, index: 5, value: prefs.singleKeyShortcutsEnabled ? 1 : 0, db: db)
            if let keybindingsJSON {
                try Self.bindText(stmt, index: 6, value: keybindingsJSON, db: db)
            } else {
                try Self.bindNull(stmt, index: 6, db: db)
            }

            try Self.stepDone(stmt, db: db)
        }
    }

    public func loadPreferences() throws -> AppPreferences {
        try withLock { db in
            let sql = """
            SELECT
                default_theme,
                default_display_mode,
                show_progress_bar,
                words_per_minute,
                single_key_shortcuts_enabled,
                keybindings_json
            FROM app_preferences
            WHERE id = 1
            LIMIT 1;
            """
            let stmt = try Self.prepare(sql, db: db)
            defer { sqlite3_finalize(stmt) }

            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE {
                return AppPreferences()
            }
            guard rc == SQLITE_ROW else {
                throw Self.makeDatabaseError(db: db, code: rc)
            }

            let rawTheme = try Self.readNonNullText(stmt, column: 0, name: "default_theme")
            guard let defaultTheme = ColorTheme(rawValue: rawTheme) else {
                throw SkraError.databaseFailure(
                    code: SQLITE_CORRUPT,
                    message: "Corrupt default_theme enum value: \(rawTheme)"
                )
            }

            let rawDisplayMode = try Self.readNonNullText(stmt, column: 1, name: "default_display_mode")
            guard let defaultDisplayMode = DisplayMode(rawValue: rawDisplayMode) else {
                throw SkraError.databaseFailure(
                    code: SQLITE_CORRUPT,
                    message: "Corrupt default_display_mode enum value: \(rawDisplayMode)"
                )
            }

            let showProgressBar = sqlite3_column_int(stmt, 2) != 0
            let wordsPerMinute = Int(sqlite3_column_int64(stmt, 3))
            let singleKeyShortcutsEnabled = sqlite3_column_int(stmt, 4) != 0

            let customKeybindings: [ShortcutAction: String]
            let keybindingsColType = sqlite3_column_type(stmt, 5)
            if keybindingsColType == SQLITE_NULL {
                customKeybindings = [:]
            } else if keybindingsColType == SQLITE_TEXT,
                      let rawJSON = Self.readOptionalText(stmt, column: 5) {
                customKeybindings = try Self.decodeKeybindingsJSON(rawJSON)
            } else {
                throw SkraError.databaseFailure(
                    code: SQLITE_CORRUPT,
                    message: "Corrupt non-text keybindings_json column type: \(keybindingsColType)"
                )
            }

            return AppPreferences(
                defaultTheme: defaultTheme,
                defaultDisplayMode: defaultDisplayMode,
                showProgressBar: showProgressBar,
                wordsPerMinute: wordsPerMinute,
                singleKeyShortcutsEnabled: singleKeyShortcutsEnabled,
                customKeybindings: customKeybindings
            )
        }
    }

    // MARK: - Private Setup & Migration

    private static func openAndInitialize(path: String, enableWAL: Bool) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let openRC = sqlite3_open_v2(path, &handle, flags, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            let error = makeDatabaseError(db: handle, code: openRC)
            if let handle {
                sqlite3_close_v2(handle)
            }
            throw error
        }

        do {
            let busyRC = sqlite3_busy_timeout(db, 5000)
            guard busyRC == SQLITE_OK else {
                throw makeDatabaseError(db: db, code: busyRC)
            }

            if enableWAL {
                try execSQL("PRAGMA journal_mode = WAL;", db: db)
            }
            try execSQL("PRAGMA foreign_keys = ON;", db: db)

            try migrateIfNeeded(db: db)
            return db
        } catch {
            sqlite3_close_v2(db)
            throw error
        }
    }

    private static func migrateIfNeeded(db: OpaquePointer) throws {
        let existingVersion = try queryUserVersion(db: db)
        if existingVersion == currentSchemaVersion {
            return
        }
        if existingVersion > currentSchemaVersion {
            throw SkraError.databaseFailure(
                code: SQLITE_ERROR,
                message: "Unsupported schema version \(existingVersion); expected <= \(currentSchemaVersion)"
            )
        }

        try withTransaction(db: db) {
            if existingVersion < 1 {
                try execSQL(
                    """
                    CREATE TABLE IF NOT EXISTS documents (
                        fingerprint TEXT PRIMARY KEY,
                        last_path TEXT NOT NULL,
                        title TEXT NOT NULL,
                        page_count INTEGER NOT NULL CHECK(page_count >= 1),
                        last_opened_at INTEGER NOT NULL
                    );

                    CREATE INDEX IF NOT EXISTS idx_documents_last_path
                        ON documents(last_path);

                    CREATE INDEX IF NOT EXISTS idx_documents_last_opened
                        ON documents(last_opened_at DESC, fingerprint ASC);

                    CREATE TABLE IF NOT EXISTS reading_state (
                        fingerprint TEXT PRIMARY KEY REFERENCES documents(fingerprint) ON DELETE CASCADE,
                        page_index INTEGER NOT NULL,
                        point_x REAL NOT NULL,
                        point_y REAL NOT NULL,
                        scale_factor REAL NOT NULL,
                        auto_scales INTEGER NOT NULL,
                        display_mode TEXT NOT NULL,
                        first_page_is_cover INTEGER NOT NULL,
                        margin_crop_enabled INTEGER NOT NULL,
                        preserve_photos INTEGER NOT NULL,
                        theme_override TEXT,
                        dark_page_override INTEGER
                    );

                    CREATE TABLE IF NOT EXISTS open_tabs (
                        window_group INTEGER NOT NULL,
                        tab_order INTEGER NOT NULL,
                        fingerprint TEXT NOT NULL,
                        file_path TEXT NOT NULL,
                        PRIMARY KEY (window_group, tab_order)
                    );

                    CREATE TABLE IF NOT EXISTS app_preferences (
                        id INTEGER PRIMARY KEY CHECK(id = 1),
                        default_theme TEXT NOT NULL,
                        default_display_mode TEXT NOT NULL,
                        show_progress_bar INTEGER NOT NULL,
                        words_per_minute INTEGER NOT NULL
                    );

                    PRAGMA user_version = 1;
                    """,
                    db: db
                )
            }

            if existingVersion < 2 {
                try execSQL(
                    """
                    CREATE TABLE IF NOT EXISTS bookmarks (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        fingerprint TEXT NOT NULL REFERENCES documents(fingerprint) ON DELETE CASCADE,
                        page_index INTEGER NOT NULL CHECK(page_index >= 0),
                        point_y REAL,
                        label TEXT NOT NULL,
                        created_at INTEGER NOT NULL CHECK(created_at >= 0)
                    );

                    CREATE INDEX IF NOT EXISTS idx_bookmarks_fingerprint_page
                        ON bookmarks(fingerprint, page_index ASC, id ASC);

                    CREATE TABLE IF NOT EXISTS jump_marks (
                        fingerprint TEXT NOT NULL REFERENCES documents(fingerprint) ON DELETE CASCADE,
                        mark_key TEXT NOT NULL,
                        page_index INTEGER NOT NULL CHECK(page_index >= 0),
                        point_x REAL NOT NULL,
                        point_y REAL NOT NULL,
                        updated_at INTEGER NOT NULL CHECK(updated_at >= 0),
                        PRIMARY KEY (fingerprint, mark_key)
                    );

                    ALTER TABLE app_preferences
                        ADD COLUMN single_key_shortcuts_enabled INTEGER NOT NULL DEFAULT 1;

                    ALTER TABLE app_preferences
                        ADD COLUMN keybindings_json TEXT;

                    PRAGMA user_version = 2;
                    """,
                    db: db
                )
            }
        }
    }

    private static func queryUserVersion(db: OpaquePointer) throws -> Int {
        let stmt = try prepare("PRAGMA user_version;", db: db)
        defer { sqlite3_finalize(stmt) }

        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else {
            throw makeDatabaseError(db: db, code: rc)
        }
        return Int(sqlite3_column_int(stmt, 0))
    }

    // MARK: - Private Locking & SQLite Helpers

    private func withLock<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let db else {
            throw SkraError.databaseFailure(code: SQLITE_MISUSE, message: "Database connection is closed")
        }
        return try body(db)
    }

    private static func withTransaction<T>(db: OpaquePointer, _ body: () throws -> T) throws -> T {
        try execSQL("BEGIN IMMEDIATE;", db: db)
        do {
            let result = try body()
            try execSQL("COMMIT;", db: db)
            return result
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    private static func execSQL(_ sql: String, db: OpaquePointer) throws {
        var errMsgPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsgPtr)
        if rc != SQLITE_OK {
            let message: String
            if let errMsgPtr {
                message = String(cString: errMsgPtr)
                sqlite3_free(errMsgPtr)
            } else {
                message = String(cString: sqlite3_errmsg(db))
            }
            throw SkraError.databaseFailure(code: rc, message: message)
        }
        if let errMsgPtr {
            sqlite3_free(errMsgPtr)
        }
    }

    private static func prepare(_ sql: String, db: OpaquePointer) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            if let stmt {
                sqlite3_finalize(stmt)
            }
            throw makeDatabaseError(db: db, code: rc)
        }
        return prepared
    }

    private static func stepDone(_ stmt: OpaquePointer, db: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw makeDatabaseError(db: db, code: rc)
        }
    }

    private static func validateDocument(_ document: DocumentRecord) throws -> String {
        try validateNonBlank(document.fingerprint, field: "fingerprint")
        try validateNonBlank(document.lastPath, field: "lastPath")
        try validateNonBlank(document.title, field: "title")
        guard document.pageCount >= 1 else {
            throw SkraError.invalidInput(field: "pageCount", reason: "pageCount must be at least 1")
        }
        guard document.lastOpenedAt >= 0 else {
            throw SkraError.invalidInput(field: "lastOpenedAt", reason: "lastOpenedAt must be non-negative")
        }
        return normalizePath(document.lastPath)
    }

    private static func validateReadingState(_ state: ReadingState) throws {
        try validateNonBlank(state.fingerprint, field: "fingerprint")
        guard state.pageIndex >= 0 else {
            throw SkraError.invalidInput(field: "pageIndex", reason: "pageIndex must be non-negative")
        }
        guard state.pointX.isFinite else {
            throw SkraError.invalidInput(field: "pointX", reason: "pointX must be finite")
        }
        guard state.pointY.isFinite else {
            throw SkraError.invalidInput(field: "pointY", reason: "pointY must be finite")
        }
        guard state.scaleFactor.isFinite && state.scaleFactor > 0 else {
            throw SkraError.invalidInput(
                field: "scaleFactor",
                reason: "scaleFactor must be finite and greater than 0"
            )
        }
    }

    private static func upsertDocumentUnlocked(
        _ document: DocumentRecord,
        normalizedPath: String,
        db: OpaquePointer
    ) throws {
        let sql = """
        INSERT INTO documents (fingerprint, last_path, title, page_count, last_opened_at)
        VALUES (?1, ?2, ?3, ?4, ?5)
        ON CONFLICT(fingerprint) DO UPDATE SET
            last_path = excluded.last_path,
            title = excluded.title,
            page_count = excluded.page_count,
            last_opened_at = excluded.last_opened_at;
        """
        let stmt = try prepare(sql, db: db)
        defer { sqlite3_finalize(stmt) }

        try bindText(stmt, index: 1, value: document.fingerprint, db: db)
        try bindText(stmt, index: 2, value: normalizedPath, db: db)
        try bindText(stmt, index: 3, value: document.title, db: db)
        try bindInt64(stmt, index: 4, value: Int64(document.pageCount), db: db)
        try bindInt64(stmt, index: 5, value: document.lastOpenedAt, db: db)

        try stepDone(stmt, db: db)
    }

    private static func removeDocumentUnlocked(fingerprint: String, db: OpaquePointer) throws {
        let sql = "DELETE FROM documents WHERE fingerprint = ?1;"
        let stmt = try prepare(sql, db: db)
        defer { sqlite3_finalize(stmt) }

        try bindText(stmt, index: 1, value: fingerprint, db: db)
        try stepDone(stmt, db: db)
    }

    private static func saveReadingStateUnlocked(_ state: ReadingState, db: OpaquePointer) throws {
        let sql = """
        INSERT INTO reading_state (
            fingerprint,
            page_index,
            point_x,
            point_y,
            scale_factor,
            auto_scales,
            display_mode,
            first_page_is_cover,
            margin_crop_enabled,
            preserve_photos,
            theme_override,
            dark_page_override
        )
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
        ON CONFLICT(fingerprint) DO UPDATE SET
            page_index = excluded.page_index,
            point_x = excluded.point_x,
            point_y = excluded.point_y,
            scale_factor = excluded.scale_factor,
            auto_scales = excluded.auto_scales,
            display_mode = excluded.display_mode,
            first_page_is_cover = excluded.first_page_is_cover,
            margin_crop_enabled = excluded.margin_crop_enabled,
            preserve_photos = excluded.preserve_photos,
            theme_override = excluded.theme_override,
            dark_page_override = excluded.dark_page_override;
        """
        let stmt = try prepare(sql, db: db)
        defer { sqlite3_finalize(stmt) }

        try bindText(stmt, index: 1, value: state.fingerprint, db: db)
        try bindInt64(stmt, index: 2, value: Int64(state.pageIndex), db: db)
        try bindDouble(stmt, index: 3, value: state.pointX, db: db)
        try bindDouble(stmt, index: 4, value: state.pointY, db: db)
        try bindDouble(stmt, index: 5, value: state.scaleFactor, db: db)
        try bindInt64(stmt, index: 6, value: state.autoScales ? 1 : 0, db: db)
        try bindText(stmt, index: 7, value: state.displayMode.rawValue, db: db)
        try bindInt64(stmt, index: 8, value: state.firstPageIsCover ? 1 : 0, db: db)
        try bindInt64(stmt, index: 9, value: state.marginCropEnabled ? 1 : 0, db: db)
        try bindInt64(stmt, index: 10, value: state.preservePhotos ? 1 : 0, db: db)

        if let themeOverride = state.themeOverride {
            try bindText(stmt, index: 11, value: themeOverride.rawValue, db: db)
        } else {
            try bindNull(stmt, index: 11, db: db)
        }

        if let darkPageOverride = state.darkPageOverride {
            try bindInt64(stmt, index: 12, value: darkPageOverride ? 1 : 0, db: db)
        } else {
            try bindNull(stmt, index: 12, db: db)
        }

        try stepDone(stmt, db: db)
    }

    private static func bindText(_ stmt: OpaquePointer, index: Int32, value: String, db: OpaquePointer) throws {
        let utf8 = Array(value.utf8)
        let rc: Int32 = utf8.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress {
                let cPtr = UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self)
                return sqlite3_bind_text(stmt, index, cPtr, Int32(buffer.count), sqliteTransient)
            }
            return "".withCString { emptyPtr in
                sqlite3_bind_text(stmt, index, emptyPtr, 0, sqliteTransient)
            }
        }
        guard rc == SQLITE_OK else {
            throw makeDatabaseError(db: db, code: rc)
        }
    }

    private static func bindInt64(_ stmt: OpaquePointer, index: Int32, value: Int64, db: OpaquePointer) throws {
        let rc = sqlite3_bind_int64(stmt, index, value)
        guard rc == SQLITE_OK else {
            throw makeDatabaseError(db: db, code: rc)
        }
    }

    private static func bindDouble(_ stmt: OpaquePointer, index: Int32, value: Double, db: OpaquePointer) throws {
        let rc = sqlite3_bind_double(stmt, index, value)
        guard rc == SQLITE_OK else {
            throw makeDatabaseError(db: db, code: rc)
        }
    }

    private static func bindNull(_ stmt: OpaquePointer, index: Int32, db: OpaquePointer) throws {
        let rc = sqlite3_bind_null(stmt, index)
        guard rc == SQLITE_OK else {
            throw makeDatabaseError(db: db, code: rc)
        }
    }

    private static func readOptionalText(_ stmt: OpaquePointer, column: Int32) -> String? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL,
              let rawPtr = sqlite3_column_text(stmt, column) else {
            return nil
        }
        let byteCount = Int(sqlite3_column_bytes(stmt, column))
        guard byteCount > 0 else {
            return ""
        }
        let buffer = UnsafeBufferPointer(start: rawPtr, count: byteCount)
        return String(decoding: buffer, as: UTF8.self)
    }

    private static func readNonNullText(_ stmt: OpaquePointer, column: Int32, name: String) throws -> String {
        guard let text = readOptionalText(stmt, column: column) else {
            throw SkraError.databaseFailure(
                code: SQLITE_CORRUPT,
                message: "Unexpected NULL value in column \(name)"
            )
        }
        return text
    }

    private static func decodeDocument(from stmt: OpaquePointer, startColumn: Int32) throws -> DocumentRecord {
        let fingerprint = try readNonNullText(stmt, column: startColumn, name: "fingerprint")
        let lastPath = try readNonNullText(stmt, column: startColumn + 1, name: "last_path")
        let title = try readNonNullText(stmt, column: startColumn + 2, name: "title")
        let pageCount = Int(sqlite3_column_int64(stmt, startColumn + 3))
        let lastOpenedAt = sqlite3_column_int64(stmt, startColumn + 4)

        return DocumentRecord(
            fingerprint: fingerprint,
            lastPath: lastPath,
            title: title,
            pageCount: pageCount,
            lastOpenedAt: lastOpenedAt
        )
    }

    private static func decodeReadingState(from stmt: OpaquePointer, startColumn: Int32) throws -> ReadingState {
        let fingerprint = try readNonNullText(stmt, column: startColumn, name: "fingerprint")
        let pageIndex = Int(sqlite3_column_int64(stmt, startColumn + 1))
        let pointX = sqlite3_column_double(stmt, startColumn + 2)
        let pointY = sqlite3_column_double(stmt, startColumn + 3)
        let scaleFactor = sqlite3_column_double(stmt, startColumn + 4)
        let autoScales = sqlite3_column_int(stmt, startColumn + 5) != 0

        let rawDisplayMode = try readNonNullText(stmt, column: startColumn + 6, name: "display_mode")
        guard let displayMode = DisplayMode(rawValue: rawDisplayMode) else {
            throw SkraError.databaseFailure(
                code: SQLITE_CORRUPT,
                message: "Corrupt display_mode enum value: \(rawDisplayMode)"
            )
        }

        let firstPageIsCover = sqlite3_column_int(stmt, startColumn + 7) != 0
        let marginCropEnabled = sqlite3_column_int(stmt, startColumn + 8) != 0
        let preservePhotos = sqlite3_column_int(stmt, startColumn + 9) != 0

        let themeOverride: ColorTheme?
        if let rawTheme = readOptionalText(stmt, column: startColumn + 10) {
            guard let parsedTheme = ColorTheme(rawValue: rawTheme) else {
                throw SkraError.databaseFailure(
                    code: SQLITE_CORRUPT,
                    message: "Corrupt theme_override enum value: \(rawTheme)"
                )
            }
            themeOverride = parsedTheme
        } else {
            themeOverride = nil
        }

        let darkPageOverride: Bool?
        if sqlite3_column_type(stmt, startColumn + 11) == SQLITE_NULL {
            darkPageOverride = nil
        } else {
            darkPageOverride = sqlite3_column_int(stmt, startColumn + 11) != 0
        }

        return ReadingState(
            fingerprint: fingerprint,
            pageIndex: pageIndex,
            pointX: pointX,
            pointY: pointY,
            scaleFactor: scaleFactor,
            autoScales: autoScales,
            displayMode: displayMode,
            firstPageIsCover: firstPageIsCover,
            marginCropEnabled: marginCropEnabled,
            preservePhotos: preservePhotos,
            themeOverride: themeOverride,
            darkPageOverride: darkPageOverride
        )
    }

    private static func clampDocumentAnnotationsInPlaceUnlocked(
        fingerprint: String,
        maxPageIndex: Int,
        db: OpaquePointer
    ) throws {
        let clampBookmarksSQL = """
        UPDATE bookmarks
        SET page_index = ?1
        WHERE fingerprint = ?2 AND page_index > ?1;
        """
        let bookmarksStmt = try prepare(clampBookmarksSQL, db: db)
        defer { sqlite3_finalize(bookmarksStmt) }

        try bindInt64(bookmarksStmt, index: 1, value: Int64(maxPageIndex), db: db)
        try bindText(bookmarksStmt, index: 2, value: fingerprint, db: db)
        try stepDone(bookmarksStmt, db: db)

        let clampJumpMarksSQL = """
        UPDATE jump_marks
        SET page_index = ?1
        WHERE fingerprint = ?2 AND page_index > ?1;
        """
        let jumpMarksStmt = try prepare(clampJumpMarksSQL, db: db)
        defer { sqlite3_finalize(jumpMarksStmt) }

        try bindInt64(jumpMarksStmt, index: 1, value: Int64(maxPageIndex), db: db)
        try bindText(jumpMarksStmt, index: 2, value: fingerprint, db: db)
        try stepDone(jumpMarksStmt, db: db)
    }

    private static func migrateBookmarksUnlocked(
        from oldFingerprint: String,
        to newFingerprint: String,
        maxPageIndex: Int,
        db: OpaquePointer
    ) throws {
        let selectSQL = """
        SELECT id, fingerprint, page_index, point_y, label, created_at
        FROM bookmarks
        WHERE fingerprint = ?1
        ORDER BY id ASC;
        """
        var oldBookmarks: [BookmarkRecord] = []
        do {
            let selectStmt = try prepare(selectSQL, db: db)
            defer { sqlite3_finalize(selectStmt) }

            try bindText(selectStmt, index: 1, value: oldFingerprint, db: db)
            while true {
                let rc = sqlite3_step(selectStmt)
                if rc == SQLITE_DONE {
                    break
                }
                guard rc == SQLITE_ROW else {
                    throw makeDatabaseError(db: db, code: rc)
                }
                oldBookmarks.append(try decodeBookmark(from: selectStmt, startColumn: 0))
            }
        }

        guard !oldBookmarks.isEmpty else {
            return
        }

        let existsSQL = """
        SELECT 1
        FROM bookmarks
        WHERE fingerprint = ?1
          AND page_index = ?2
          AND point_y IS ?3
          AND label = ?4
          AND created_at = ?5
        LIMIT 1;
        """
        let existsStmt = try prepare(existsSQL, db: db)
        defer { sqlite3_finalize(existsStmt) }

        let insertSQL = """
        INSERT INTO bookmarks (fingerprint, page_index, point_y, label, created_at)
        VALUES (?1, ?2, ?3, ?4, ?5);
        """
        let insertStmt = try prepare(insertSQL, db: db)
        defer { sqlite3_finalize(insertStmt) }

        for row in oldBookmarks {
            let clampedPage = min(max(0, row.pageIndex), maxPageIndex)

            sqlite3_reset(existsStmt)
            sqlite3_clear_bindings(existsStmt)
            try bindText(existsStmt, index: 1, value: newFingerprint, db: db)
            try bindInt64(existsStmt, index: 2, value: Int64(clampedPage), db: db)
            if let pointY = row.pointY {
                try bindDouble(existsStmt, index: 3, value: pointY, db: db)
            } else {
                try bindNull(existsStmt, index: 3, db: db)
            }
            try bindText(existsStmt, index: 4, value: row.label, db: db)
            try bindInt64(existsStmt, index: 5, value: row.createdAt, db: db)

            let existsRC = sqlite3_step(existsStmt)
            if existsRC == SQLITE_ROW {
                continue
            }
            guard existsRC == SQLITE_DONE else {
                throw makeDatabaseError(db: db, code: existsRC)
            }

            sqlite3_reset(insertStmt)
            sqlite3_clear_bindings(insertStmt)
            try bindText(insertStmt, index: 1, value: newFingerprint, db: db)
            try bindInt64(insertStmt, index: 2, value: Int64(clampedPage), db: db)
            if let pointY = row.pointY {
                try bindDouble(insertStmt, index: 3, value: pointY, db: db)
            } else {
                try bindNull(insertStmt, index: 3, db: db)
            }
            try bindText(insertStmt, index: 4, value: row.label, db: db)
            try bindInt64(insertStmt, index: 5, value: row.createdAt, db: db)
            try stepDone(insertStmt, db: db)
        }
    }

    private static func migrateJumpMarksUnlocked(
        from oldFingerprint: String,
        to newFingerprint: String,
        maxPageIndex: Int,
        db: OpaquePointer
    ) throws {
        let sql = """
        INSERT INTO jump_marks (
            fingerprint,
            mark_key,
            page_index,
            point_x,
            point_y,
            updated_at
        )
        SELECT
            ?1,
            mark_key,
            MIN(MAX(0, page_index), ?2),
            point_x,
            point_y,
            updated_at
        FROM jump_marks
        WHERE fingerprint = ?3
        ON CONFLICT(fingerprint, mark_key) DO NOTHING;
        """
        let stmt = try prepare(sql, db: db)
        defer { sqlite3_finalize(stmt) }

        try bindText(stmt, index: 1, value: newFingerprint, db: db)
        try bindInt64(stmt, index: 2, value: Int64(maxPageIndex), db: db)
        try bindText(stmt, index: 3, value: oldFingerprint, db: db)

        try stepDone(stmt, db: db)
    }

    private static func decodeBookmark(from stmt: OpaquePointer, startColumn: Int32) throws -> BookmarkRecord {
        let id = sqlite3_column_int64(stmt, startColumn)
        let fingerprint = try readNonNullText(stmt, column: startColumn + 1, name: "fingerprint")
        let pageIndex = Int(sqlite3_column_int64(stmt, startColumn + 2))
        let pointY: Double?
        if sqlite3_column_type(stmt, startColumn + 3) == SQLITE_NULL {
            pointY = nil
        } else {
            pointY = sqlite3_column_double(stmt, startColumn + 3)
        }
        let label = try readNonNullText(stmt, column: startColumn + 4, name: "label")
        let createdAt = sqlite3_column_int64(stmt, startColumn + 5)

        return BookmarkRecord(
            id: id,
            fingerprint: fingerprint,
            pageIndex: pageIndex,
            pointY: pointY,
            label: label,
            createdAt: createdAt
        )
    }

    private static func decodeJumpMark(from stmt: OpaquePointer, startColumn: Int32) throws -> JumpMarkRecord {
        let fingerprint = try readNonNullText(stmt, column: startColumn, name: "fingerprint")
        let markKey = try readNonNullText(stmt, column: startColumn + 1, name: "mark_key")
        let pageIndex = Int(sqlite3_column_int64(stmt, startColumn + 2))
        let pointX = sqlite3_column_double(stmt, startColumn + 3)
        let pointY = sqlite3_column_double(stmt, startColumn + 4)
        let updatedAt = sqlite3_column_int64(stmt, startColumn + 5)

        return JumpMarkRecord(
            fingerprint: fingerprint,
            markKey: markKey,
            pageIndex: pageIndex,
            pointX: pointX,
            pointY: pointY,
            updatedAt: updatedAt
        )
    }

    private static func encodeKeybindingsJSON(_ bindings: [ShortcutAction: String]) throws -> String? {
        guard !bindings.isEmpty else {
            return nil
        }
        var rawDict: [String: String] = [:]
        rawDict.reserveCapacity(bindings.count)
        for (action, key) in bindings {
            rawDict[action.rawValue] = key
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            let data = try encoder.encode(rawDict)
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw SkraError.invalidInput(
                field: "customKeybindings",
                reason: "Could not encode customKeybindings as JSON: \(error.localizedDescription)"
            )
        }
    }

    private static func decodeKeybindingsJSON(_ rawJSON: String) throws -> [ShortcutAction: String] {
        let rawDict: [String: String]
        do {
            rawDict = try JSONDecoder().decode([String: String].self, from: Data(rawJSON.utf8))
        } catch {
            throw SkraError.databaseFailure(
                code: SQLITE_CORRUPT,
                message: "Corrupt keybindings_json payload: \(error.localizedDescription)"
            )
        }

        var parsed: [ShortcutAction: String] = [:]
        parsed.reserveCapacity(rawDict.count)
        for (rawAction, key) in rawDict {
            guard let action = ShortcutAction(rawValue: rawAction) else {
                throw SkraError.databaseFailure(
                    code: SQLITE_CORRUPT,
                    message: "Unknown shortcut action in keybindings_json: \(rawAction)"
                )
            }
            parsed[action] = key
        }

        do {
            try ShortcutAction.validateBindings(parsed)
        } catch {
            throw SkraError.databaseFailure(
                code: SQLITE_CORRUPT,
                message: "Invalid or conflicting bindings in keybindings_json: \(error.localizedDescription)"
            )
        }

        return parsed
    }

    private static func validateMarkKey(_ markKey: String) throws {
        guard markKey.unicodeScalars.count == 1,
              let scalar = markKey.unicodeScalars.first,
              scalar.value >= 0x61 && scalar.value <= 0x7A
        else {
            throw SkraError.invalidInput(
                field: "markKey",
                reason: "markKey must be a single lowercase ASCII letter a-z"
            )
        }
    }

    private static func validateNonBlank(_ value: String, field: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SkraError.invalidInput(field: field, reason: "\(field) must not be empty or whitespace")
        }
    }

    private static func normalizePath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func makeDatabaseError(db: OpaquePointer?, code: Int32) -> SkraError {
        let message: String
        if let db, let errMsg = sqlite3_errmsg(db) {
            message = String(cString: errMsg)
        } else if let errStr = sqlite3_errstr(code) {
            message = String(cString: errStr)
        } else {
            message = "Unknown SQLite error"
        }
        return .databaseFailure(code: code, message: message)
    }
}
