import Foundation
import SQLite3
import SkraCore
import Testing

@Suite("SQLiteStore v2 Migration, Bookmarks, Jump Marks & Preferences Tests")
struct SQLiteStoreV2Tests {
    private func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skra-sqlite-v2-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    private func expectInvalidInput(
        field expectedField: String,
        _ operation: () throws -> some Any
    ) {
        do {
            _ = try operation()
            Issue.record("Expected SkraError.invalidInput(field: \(expectedField)), but operation succeeded")
        } catch let error as SkraError {
            if case .invalidInput(let field, let reason) = error {
                #expect(field == expectedField)
                #expect(!reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Issue.record("Expected SkraError.invalidInput(field: \(expectedField)), got \(error)")
            }
        } catch {
            Issue.record("Expected SkraError, got unexpected error: \(error)")
        }
    }

    private func expectDatabaseFailure(
        code expectedCode: Int32? = nil,
        _ operation: () throws -> some Any
    ) {
        do {
            _ = try operation()
            Issue.record("Expected SkraError.databaseFailure, but operation succeeded")
        } catch let error as SkraError {
            if case .databaseFailure(let code, let message) = error {
                if let expectedCode {
                    #expect(code == expectedCode)
                }
                #expect(!message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Issue.record("Expected SkraError.databaseFailure, got \(error)")
            }
        } catch {
            Issue.record("Expected SkraError.databaseFailure, got unexpected error: \(error)")
        }
    }

    private func executeRawSQL(at dbURL: URL, sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(dbURL.path, &db) == SQLITE_OK, let handle = db else {
            if let db { sqlite3_close_v2(db) }
            Issue.record("Failed to open raw SQLite DB at \(dbURL.path)")
            return
        }
        defer { sqlite3_close_v2(handle) }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errMsg)
        if let errMsg {
            let msg = String(cString: errMsg)
            sqlite3_free(errMsg)
            Issue.record("Raw SQL failed (\(rc)): \(msg)")
        }
        #expect(rc == SQLITE_OK)
    }

    private func querySingleString(at dbURL: URL, sql: String) -> String? {
        var db: OpaquePointer?
        guard sqlite3_open(dbURL.path, &db) == SQLITE_OK, let handle = db else {
            if let db { sqlite3_close_v2(db) }
            return nil
        }
        defer { sqlite3_close_v2(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return nil
        }
        guard sqlite3_column_type(stmt, 0) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, 0)
        else {
            return nil
        }
        let byteCount = Int(sqlite3_column_bytes(stmt, 0))
        let data = Data(bytes: cStr, count: byteCount)
        return String(decoding: data, as: UTF8.self)
    }

    private func seedDocument(
        in store: SQLiteStore,
        fingerprint: String,
        path: String = "/tmp/sample.pdf",
        title: String = "Sample Book",
        pageCount: Int = 20,
        lastOpenedAt: Int64 = 1_000
    ) throws -> DocumentRecord {
        let doc = DocumentRecord(
            fingerprint: fingerprint,
            lastPath: path,
            title: title,
            pageCount: pageCount,
            lastOpenedAt: lastOpenedAt
        )
        try store.upsertDocument(doc)
        return doc
    }

    @Test("Fresh store initializes at schema version 2 and rejects future schema versions > 2")
    func schemaVersionAndFutureVersionRejection() throws {
        #expect(SQLiteStore.currentSchemaVersion == 2)

        let memStore = try SQLiteStore.inMemory()
        #expect(try memStore.schemaVersion() == 2)

        try withTempDirectory { dir in
            let dbURL = dir.appendingPathComponent("future.sqlite")
            try executeRawSQL(at: dbURL, sql: "PRAGMA user_version = 3;")
            expectDatabaseFailure {
                _ = try SQLiteStore(databaseURL: dbURL)
            }
        }
    }

    @Test("Raw SQLite v1 -> v2 migration preserves all v1 tables/rows and initializes v2 defaults and tables")
    func rawV1ToV2MigrationPreservesRows() throws {
        try withTempDirectory { dir in
            let dbURL = dir.appendingPathComponent("legacy_v1.sqlite")
            let v1SQL = """
                PRAGMA foreign_keys = ON;
                CREATE TABLE documents (
                    fingerprint TEXT PRIMARY KEY,
                    last_path TEXT NOT NULL,
                    title TEXT NOT NULL,
                    page_count INTEGER NOT NULL CHECK(page_count >= 1),
                    last_opened_at INTEGER NOT NULL
                );
                CREATE INDEX idx_documents_last_path ON documents(last_path);
                CREATE INDEX idx_documents_last_opened ON documents(last_opened_at DESC, fingerprint ASC);

                CREATE TABLE reading_state (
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

                CREATE TABLE open_tabs (
                    window_group INTEGER NOT NULL,
                    tab_order INTEGER NOT NULL,
                    fingerprint TEXT NOT NULL,
                    file_path TEXT NOT NULL,
                    PRIMARY KEY (window_group, tab_order)
                );

                CREATE TABLE app_preferences (
                    id INTEGER PRIMARY KEY CHECK(id = 1),
                    default_theme TEXT NOT NULL,
                    default_display_mode TEXT NOT NULL,
                    show_progress_bar INTEGER NOT NULL,
                    words_per_minute INTEGER NOT NULL
                );

                INSERT INTO documents (fingerprint, last_path, title, page_count, last_opened_at)
                VALUES ('fp_v1_doc', '/tmp/legacy.pdf', 'Legacy Paper', 48, 1700001234);

                INSERT INTO reading_state (
                    fingerprint, page_index, point_x, point_y, scale_factor, auto_scales,
                    display_mode, first_page_is_cover, margin_crop_enabled, preserve_photos,
                    theme_override, dark_page_override
                ) VALUES ('fp_v1_doc', 14, 12.5, 440.25, 1.35, 0, 'book', 0, 1, 0, 'sepia', 1);

                INSERT INTO open_tabs (window_group, tab_order, fingerprint, file_path)
                VALUES (0, 0, 'fp_v1_doc', '/tmp/legacy.pdf');

                INSERT INTO app_preferences (id, default_theme, default_display_mode, show_progress_bar, words_per_minute)
                VALUES (1, 'soft_paper', 'single', 0, 290);

                PRAGMA user_version = 1;
                """
            try executeRawSQL(at: dbURL, sql: v1SQL)

            do {
                let store = try SQLiteStore(databaseURL: dbURL)
                #expect(try store.schemaVersion() == 2)

                let doc = try #require(try store.document(fingerprint: "fp_v1_doc"))
                #expect(doc == DocumentRecord(
                    fingerprint: "fp_v1_doc",
                    lastPath: "/tmp/legacy.pdf",
                    title: "Legacy Paper",
                    pageCount: 48,
                    lastOpenedAt: 1_700_001_234
                ))

                let state = try #require(try store.readingState(fingerprint: "fp_v1_doc"))
                #expect(state == ReadingState(
                    fingerprint: "fp_v1_doc",
                    pageIndex: 14,
                    pointX: 12.5,
                    pointY: 440.25,
                    scaleFactor: 1.35,
                    autoScales: false,
                    displayMode: .book,
                    firstPageIsCover: false,
                    marginCropEnabled: true,
                    preservePhotos: false,
                    themeOverride: .sepia,
                    darkPageOverride: true
                ))

                #expect(try store.loadOpenTabs() == [
                    OpenTabEntry(windowGroup: 0, tabOrder: 0, fingerprint: "fp_v1_doc", filePath: "/tmp/legacy.pdf")
                ])

                let prefs = try store.loadPreferences()
                #expect(prefs == AppPreferences(
                    defaultTheme: .softPaper,
                    defaultDisplayMode: .single,
                    showProgressBar: false,
                    wordsPerMinute: 290,
                    singleKeyShortcutsEnabled: true,
                    customKeybindings: [:]
                ))

                let bm = try store.addBookmark(
                    fingerprint: "fp_v1_doc",
                    pageIndex: 14,
                    pointY: 440.25,
                    label: "Post-upgrade bookmark",
                    createdAt: 1_700_002_000
                )
                #expect(bm.id >= 1)
                let mark = JumpMarkRecord(
                    fingerprint: "fp_v1_doc",
                    markKey: "a",
                    pageIndex: 14,
                    pointX: 12.5,
                    pointY: 440.25,
                    updatedAt: 1_700_002_001
                )
                try store.setJumpMark(mark)
            }

            // Reopen migrated DB to verify persistence and idempotent v2 opening
            let reopened = try SQLiteStore(databaseURL: dbURL)
            #expect(try reopened.schemaVersion() == 2)
            #expect(try reopened.bookmarks(fingerprint: "fp_v1_doc").count == 1)
            #expect(try reopened.jumpMark(fingerprint: "fp_v1_doc", markKey: "a")?.pageIndex == 14)
        }
    }

    @Test("Bookmark CRUD: ordering, verbatim labels, NUL/SQL safety, validation field names, toggleBookmark, and FK cascade")
    func bookmarkCRUDToggleValidationAndCascade() throws {
        let store = try SQLiteStore.inMemory()
        _ = try seedDocument(in: store, fingerprint: "fp_doc1", path: "/tmp/doc1.pdf", title: "Doc 1", pageCount: 30)
        _ = try seedDocument(in: store, fingerprint: "fp_doc2", path: "/tmp/doc2.pdf", title: "Doc 2", pageCount: 10)

        // Foreign key enforcement for non-existent document
        expectDatabaseFailure {
            _ = try store.addBookmark(
                fingerprint: "fp_missing",
                pageIndex: 0,
                pointY: nil,
                label: "Orphan",
                createdAt: 10
            )
        }
        expectDatabaseFailure {
            _ = try store.toggleBookmark(
                fingerprint: "fp_missing",
                pageIndex: 0,
                pointY: nil,
                defaultLabel: "Orphan",
                createdAt: 10
            )
        }

        // Empty list for valid document with no bookmarks
        #expect(try store.bookmarks(fingerprint: "fp_doc1").isEmpty)
        #expect(try store.bookmarks(fingerprint: "fp_unknown_valid").isEmpty)

        // Add bookmarks with verbatim labels (leading/trailing spaces, embedded NUL, SQL payload, nil & finite pointY)
        let verbatimLabel = "  Chapter 5: Theorem\t "
        let nulLabel = "Intro\0HiddenSuffix"
        let sqlLabel = "'; DROP TABLE bookmarks; --"

        let bPage5First = try store.addBookmark(
            fingerprint: "fp_doc1",
            pageIndex: 5,
            pointY: 320.5,
            label: verbatimLabel,
            createdAt: 0
        )
        let bPage2 = try store.addBookmark(
            fingerprint: "fp_doc1",
            pageIndex: 2,
            pointY: nil,
            label: nulLabel,
            createdAt: 100
        )
        let bPage5Second = try store.addBookmark(
            fingerprint: "fp_doc1",
            pageIndex: 5,
            pointY: -12.25,
            label: sqlLabel,
            createdAt: 200
        )
        let bOtherDoc = try store.addBookmark(
            fingerprint: "fp_doc2",
            pageIndex: 0,
            pointY: 0.0,
            label: "Doc2 Mark",
            createdAt: 50
        )

        #expect(bPage5First.label == verbatimLabel)
        #expect(bPage2.label == nulLabel)
        #expect(bPage2.label.utf8.count == nulLabel.utf8.count)
        #expect(bPage5Second.label == sqlLabel)
        #expect(bPage5First.createdAt == 0)

        // Ordered by page_index ASC, id ASC
        let listed = try store.bookmarks(fingerprint: "fp_doc1")
        #expect(listed == [bPage2, bPage5First, bPage5Second])
        #expect(try store.bookmarks(fingerprint: "fp_doc2") == [bOtherDoc])

        // updateBookmarkLabel preserves verbatim label and returns true/false accurately
        let updatedVerbatim = "\t  Revised Title \0 v2  "
        let didUpdate = try store.updateBookmarkLabel(id: bPage2.id, label: updatedVerbatim)
        #expect(didUpdate == true)
        let afterUpdate = try store.bookmarks(fingerprint: "fp_doc1")
        #expect(afterUpdate.first?.label == updatedVerbatim)
        #expect(afterUpdate.first?.label.utf8.count == updatedVerbatim.utf8.count)

        let missingUpdate = try store.updateBookmarkLabel(id: 999_999, label: "Nope")
        #expect(missingUpdate == false)

        // removeBookmark removes target and is idempotent on missing IDs
        try store.removeBookmark(id: bPage2.id)
        try store.removeBookmark(id: bPage2.id)
        try store.removeBookmark(id: 999_999)
        #expect(try store.bookmarks(fingerprint: "fp_doc1") == [bPage5First, bPage5Second])

        // toggleBookmark deletes ALL bookmarks on page 5 when >= 1 exist, leaving other pages untouched
        let bPage9 = try store.addBookmark(
            fingerprint: "fp_doc1",
            pageIndex: 9,
            pointY: 100.0,
            label: "Keep Page 9",
            createdAt: 250
        )
        let toggledOff = try store.toggleBookmark(
            fingerprint: "fp_doc1",
            pageIndex: 5,
            pointY: 10.0,
            defaultLabel: "Unused",
            createdAt: 300
        )
        #expect(toggledOff == nil)
        #expect(try store.bookmarks(fingerprint: "fp_doc1") == [bPage9])

        // toggleBookmark with defaultLabel == nil creates "Page \(pageIndex + 1)"
        let toggledOnDefault = try #require(try store.toggleBookmark(
            fingerprint: "fp_doc1",
            pageIndex: 0,
            pointY: nil,
            defaultLabel: nil,
            createdAt: 350
        ))
        #expect(toggledOnDefault.pageIndex == 0)
        #expect(toggledOnDefault.pointY == nil)
        #expect(toggledOnDefault.label == "Page 1")
        #expect(toggledOnDefault.createdAt == 350)

        // toggleBookmark with explicit defaultLabel stores it verbatim
        let toggledOnCustom = try #require(try store.toggleBookmark(
            fingerprint: "fp_doc1",
            pageIndex: 4,
            pointY: 512.0,
            defaultLabel: "  Custom Page 5  ",
            createdAt: 360
        ))
        #expect(toggledOnCustom.label == "  Custom Page 5  ")
        #expect(toggledOnCustom.pointY == 512.0)

        // Validation field names across all 5 bookmark methods
        expectInvalidInput(field: "fingerprint") {
            _ = try store.addBookmark(fingerprint: "  \t ", pageIndex: 0, pointY: nil, label: "A", createdAt: 0)
        }
        expectInvalidInput(field: "pageIndex") {
            _ = try store.addBookmark(fingerprint: "fp_doc1", pageIndex: -1, pointY: nil, label: "A", createdAt: 0)
        }
        for badY in [Double.nan, Double.infinity, -Double.infinity] {
            expectInvalidInput(field: "pointY") {
                _ = try store.addBookmark(fingerprint: "fp_doc1", pageIndex: 0, pointY: badY, label: "A", createdAt: 0)
            }
        }
        expectInvalidInput(field: "label") {
            _ = try store.addBookmark(fingerprint: "fp_doc1", pageIndex: 0, pointY: nil, label: " \n\t ", createdAt: 0)
        }
        expectInvalidInput(field: "createdAt") {
            _ = try store.addBookmark(fingerprint: "fp_doc1", pageIndex: 0, pointY: nil, label: "A", createdAt: -1)
        }

        expectInvalidInput(field: "fingerprint") {
            _ = try store.bookmarks(fingerprint: "")
        }

        for badID: Int64 in [0, -1, -100] {
            expectInvalidInput(field: "id") {
                _ = try store.updateBookmarkLabel(id: badID, label: "Valid")
            }
            expectInvalidInput(field: "id") {
                try store.removeBookmark(id: badID)
            }
        }
        expectInvalidInput(field: "label") {
            _ = try store.updateBookmarkLabel(id: bPage9.id, label: "   ")
        }

        expectInvalidInput(field: "fingerprint") {
            _ = try store.toggleBookmark(fingerprint: "", pageIndex: 0, pointY: nil, defaultLabel: nil, createdAt: 0)
        }
        expectInvalidInput(field: "pageIndex") {
            _ = try store.toggleBookmark(fingerprint: "fp_doc1", pageIndex: -1, pointY: nil, defaultLabel: nil, createdAt: 0)
        }
        for badY in [Double.nan, Double.infinity, -Double.infinity] {
            expectInvalidInput(field: "pointY") {
                _ = try store.toggleBookmark(fingerprint: "fp_doc1", pageIndex: 1, pointY: badY, defaultLabel: nil, createdAt: 0)
            }
        }
        expectInvalidInput(field: "label") {
            _ = try store.toggleBookmark(fingerprint: "fp_doc1", pageIndex: 1, pointY: nil, defaultLabel: "  ", createdAt: 0)
        }
        expectInvalidInput(field: "label") {
            // Even when a bookmark already exists on page 9, invalid blank defaultLabel must fail without deleting it
            _ = try store.toggleBookmark(fingerprint: "fp_doc1", pageIndex: 9, pointY: nil, defaultLabel: "", createdAt: 0)
        }
        expectInvalidInput(field: "createdAt") {
            _ = try store.toggleBookmark(fingerprint: "fp_doc1", pageIndex: 1, pointY: nil, defaultLabel: nil, createdAt: -5)
        }
        // Page 9 bookmark must still exist after failed validation
        #expect(try store.bookmarks(fingerprint: "fp_doc1").contains(bPage9))

        // Cascade delete on removeDocument
        try store.removeDocument(fingerprint: "fp_doc1")
        #expect(try store.bookmarks(fingerprint: "fp_doc1").isEmpty)
        #expect(try store.bookmarks(fingerprint: "fp_doc2") == [bOtherDoc])
    }

    @Test("Jump mark CRUD: ordering, upsert, validation field names, and FK cascade")
    func jumpMarkCRUDValidationAndCascade() throws {
        let store = try SQLiteStore.inMemory()
        _ = try seedDocument(in: store, fingerprint: "fp_jm1", path: "/tmp/jm1.pdf", title: "JM 1", pageCount: 25)
        _ = try seedDocument(in: store, fingerprint: "fp_jm2", path: "/tmp/jm2.pdf", title: "JM 2", pageCount: 15)

        // FK failure for missing document
        expectDatabaseFailure {
            try store.setJumpMark(JumpMarkRecord(
                fingerprint: "fp_missing",
                markKey: "a",
                pageIndex: 0,
                pointX: 0,
                pointY: 0,
                updatedAt: 1
            ))
        }

        #expect(try store.jumpMark(fingerprint: "fp_jm1", markKey: "a") == nil)
        #expect(try store.jumpMarks(fingerprint: "fp_jm1").isEmpty)

        // Insert out-of-order keys including boundary letters "a" and "z"
        let markZ = JumpMarkRecord(fingerprint: "fp_jm1", markKey: "z", pageIndex: 20, pointX: 10.5, pointY: 700.0, updatedAt: 100)
        let markA = JumpMarkRecord(fingerprint: "fp_jm1", markKey: "a", pageIndex: 0, pointX: 0.0, pointY: 0.0, updatedAt: 0)
        let markM = JumpMarkRecord(fingerprint: "fp_jm1", markKey: "m", pageIndex: 12, pointX: -4.5, pointY: 310.25, updatedAt: 200)
        let markDoc2 = JumpMarkRecord(fingerprint: "fp_jm2", markKey: "a", pageIndex: 3, pointX: 1.0, pointY: 2.0, updatedAt: 300)

        try store.setJumpMark(markZ)
        try store.setJumpMark(markA)
        try store.setJumpMark(markM)
        try store.setJumpMark(markDoc2)

        #expect(try store.jumpMark(fingerprint: "fp_jm1", markKey: "m") == markM)
        #expect(try store.jumpMarks(fingerprint: "fp_jm1") == [markA, markM, markZ])
        #expect(try store.jumpMarks(fingerprint: "fp_jm2") == [markDoc2])

        // Upsert existing (fingerprint, markKey)
        let updatedM = JumpMarkRecord(fingerprint: "fp_jm1", markKey: "m", pageIndex: 18, pointX: 44.0, pointY: 510.0, updatedAt: 500)
        try store.setJumpMark(updatedM)
        #expect(try store.jumpMark(fingerprint: "fp_jm1", markKey: "m") == updatedM)
        #expect(try store.jumpMarks(fingerprint: "fp_jm1") == [markA, updatedM, markZ])

        // removeJumpMark deletes target and is idempotent
        try store.removeJumpMark(fingerprint: "fp_jm1", markKey: "m")
        try store.removeJumpMark(fingerprint: "fp_jm1", markKey: "m")
        #expect(try store.jumpMark(fingerprint: "fp_jm1", markKey: "m") == nil)
        #expect(try store.jumpMarks(fingerprint: "fp_jm1") == [markA, markZ])

        // Validation rules
        expectInvalidInput(field: "fingerprint") {
            try store.setJumpMark(JumpMarkRecord(fingerprint: "  ", markKey: "a", pageIndex: 0, pointX: 0, pointY: 0, updatedAt: 0))
        }
        expectInvalidInput(field: "fingerprint") {
            _ = try store.jumpMark(fingerprint: "", markKey: "a")
        }
        expectInvalidInput(field: "fingerprint") {
            _ = try store.jumpMarks(fingerprint: "\t")
        }
        expectInvalidInput(field: "fingerprint") {
            try store.removeJumpMark(fingerprint: " ", markKey: "a")
        }

        let invalidKeys = ["", " ", "A", "Z", "0", "1", "ab", "'", "`", "{", "é", "a\u{0301}"]
        #expect(!invalidKeys.isEmpty)
        for badKey in invalidKeys {
            expectInvalidInput(field: "markKey") {
                try store.setJumpMark(JumpMarkRecord(fingerprint: "fp_jm1", markKey: badKey, pageIndex: 0, pointX: 0, pointY: 0, updatedAt: 0))
            }
            expectInvalidInput(field: "markKey") {
                _ = try store.jumpMark(fingerprint: "fp_jm1", markKey: badKey)
            }
            expectInvalidInput(field: "markKey") {
                try store.removeJumpMark(fingerprint: "fp_jm1", markKey: badKey)
            }
        }

        expectInvalidInput(field: "pageIndex") {
            try store.setJumpMark(JumpMarkRecord(fingerprint: "fp_jm1", markKey: "b", pageIndex: -1, pointX: 0, pointY: 0, updatedAt: 0))
        }
        for badVal in [Double.nan, Double.infinity, -Double.infinity] {
            expectInvalidInput(field: "pointX") {
                try store.setJumpMark(JumpMarkRecord(fingerprint: "fp_jm1", markKey: "b", pageIndex: 0, pointX: badVal, pointY: 0, updatedAt: 0))
            }
            expectInvalidInput(field: "pointY") {
                try store.setJumpMark(JumpMarkRecord(fingerprint: "fp_jm1", markKey: "b", pageIndex: 0, pointX: 0, pointY: badVal, updatedAt: 0))
            }
        }
        expectInvalidInput(field: "updatedAt") {
            try store.setJumpMark(JumpMarkRecord(fingerprint: "fp_jm1", markKey: "b", pageIndex: 0, pointX: 0, pointY: 0, updatedAt: -1))
        }

        // Cascade delete on removeDocument
        try store.removeDocument(fingerprint: "fp_jm1")
        #expect(try store.jumpMarks(fingerprint: "fp_jm1").isEmpty)
        #expect(try store.jumpMarks(fingerprint: "fp_jm2") == [markDoc2])
    }

    @Test("migrateDocumentFingerprint: same-fingerprint in-place clamp AND cross-fingerprint null-safe pointY dedup + deleteOldIfUnused true/false")
    func migrateDocumentFingerprintBookmarksAndJumpMarks() throws {
        let store = try SQLiteStore.inMemory()

        // --- Scenario A: Same-fingerprint in-place clamp (pageCount shrinks 15 -> 5, maxPageIndex = 4) ---
        _ = try seedDocument(in: store, fingerprint: "fp_same", path: "/tmp/same.pdf", title: "Same", pageCount: 15, lastOpenedAt: 100)
        let sameBmLow = try store.addBookmark(fingerprint: "fp_same", pageIndex: 2, pointY: nil, label: "Low", createdAt: 10)
        let sameBmHigh = try store.addBookmark(fingerprint: "fp_same", pageIndex: 12, pointY: 250.0, label: "High", createdAt: 20)
        try store.setJumpMark(JumpMarkRecord(fingerprint: "fp_same", markKey: "a", pageIndex: 1, pointX: 5, pointY: 10, updatedAt: 10))
        try store.setJumpMark(JumpMarkRecord(fingerprint: "fp_same", markKey: "b", pageIndex: 14, pointX: 6, pointY: 20, updatedAt: 20))

        let shrunkSameDoc = DocumentRecord(fingerprint: "fp_same", lastPath: "/tmp/same.pdf", title: "Same Shrunk", pageCount: 5, lastOpenedAt: 200)
        try store.migrateDocumentFingerprint(
            from: "fp_same",
            to: shrunkSameDoc,
            state: ReadingState(fingerprint: "fp_same", pageIndex: 4),
            deleteOldIfUnused: true
        )

        let sameBookmarks = try store.bookmarks(fingerprint: "fp_same")
        #expect(sameBookmarks.count == 2)
        #expect(sameBookmarks[0] == sameBmLow)
        #expect(sameBookmarks[1].id == sameBmHigh.id)
        #expect(sameBookmarks[1].pageIndex == 4)
        #expect(sameBookmarks[1].pointY == 250.0)
        #expect(sameBookmarks[1].label == "High")

        let sameMarks = try store.jumpMarks(fingerprint: "fp_same")
        #expect(sameMarks == [
            JumpMarkRecord(fingerprint: "fp_same", markKey: "a", pageIndex: 1, pointX: 5, pointY: 10, updatedAt: 10),
            JumpMarkRecord(fingerprint: "fp_same", markKey: "b", pageIndex: 4, pointX: 6, pointY: 20, updatedAt: 20)
        ])

        // --- Scenario B: Cross-fingerprint with deleteOldIfUnused == false, clamping, null-safe pointY == nil dedup, and jump-mark ON CONFLICT DO NOTHING ---
        _ = try seedDocument(in: store, fingerprint: "fp_old_keep", path: "/tmp/book.pdf", title: "Book", pageCount: 20, lastOpenedAt: 300)
        _ = try store.addBookmark(fingerprint: "fp_old_keep", pageIndex: 3, pointY: nil, label: "NullY", createdAt: 301)
        _ = try store.addBookmark(fingerprint: "fp_old_keep", pageIndex: 18, pointY: nil, label: "ClampedNullY", createdAt: 302)
        _ = try store.addBookmark(fingerprint: "fp_old_keep", pageIndex: 19, pointY: 120.0, label: "ClampedFiniteY", createdAt: 303)
        _ = try store.addBookmark(fingerprint: "fp_old_keep", pageIndex: 3, pointY: 50.0, label: "NullY", createdAt: 301) // Distinct pointY vs nil!

        try store.setJumpMark(JumpMarkRecord(fingerprint: "fp_old_keep", markKey: "a", pageIndex: 17, pointX: 11, pointY: 22, updatedAt: 310))
        try store.setJumpMark(JumpMarkRecord(fingerprint: "fp_old_keep", markKey: "c", pageIndex: 2, pointX: 33, pointY: 44, updatedAt: 311))

        // Pre-populate destination with a conflicting jump mark "a" to test ON CONFLICT DO NOTHING
        let newKeepDoc = DocumentRecord(fingerprint: "fp_new_keep", lastPath: "/tmp/book.pdf", title: "Book v2", pageCount: 10, lastOpenedAt: 400)
        try store.upsertDocument(newKeepDoc)
        let preExistingDestMarkA = JumpMarkRecord(fingerprint: "fp_new_keep", markKey: "a", pageIndex: 4, pointX: 99, pointY: 88, updatedAt: 999)
        try store.setJumpMark(preExistingDestMarkA)

        // First migration (deleteOldIfUnused: false)
        try store.migrateDocumentFingerprint(
            from: "fp_old_keep",
            to: newKeepDoc,
            state: ReadingState(fingerprint: "fp_new_keep", pageIndex: 5),
            deleteOldIfUnused: false
        )

        // Old fingerprint still retains all its bookmarks and jump marks
        #expect(try store.bookmarks(fingerprint: "fp_old_keep").count == 4)
        #expect(try store.jumpMarks(fingerprint: "fp_old_keep").count == 2)

        // Destination has 4 migrated bookmarks with pages clamped to maxPageIndex = 9
        let firstMigratedBms = try store.bookmarks(fingerprint: "fp_new_keep")
        #expect(firstMigratedBms.count == 4)
        #expect(firstMigratedBms.map(\.pageIndex) == [3, 3, 9, 9])
        #expect(firstMigratedBms.map(\.pointY) == [nil, 50.0, nil, 120.0])
        #expect(firstMigratedBms.map(\.label) == ["NullY", "NullY", "ClampedNullY", "ClampedFiniteY"])

        // Destination jump mark "a" was preserved (DO NOTHING), while "c" was copied
        #expect(try store.jumpMarks(fingerprint: "fp_new_keep") == [
            preExistingDestMarkA,
            JumpMarkRecord(fingerprint: "fp_new_keep", markKey: "c", pageIndex: 2, pointX: 33, pointY: 44, updatedAt: 311)
        ])

        // Second identical migration must NOT duplicate pointY == nil or finite pointY bookmarks!
        try store.migrateDocumentFingerprint(
            from: "fp_old_keep",
            to: newKeepDoc,
            state: ReadingState(fingerprint: "fp_new_keep", pageIndex: 5),
            deleteOldIfUnused: false
        )
        let secondMigratedBms = try store.bookmarks(fingerprint: "fp_new_keep")
        #expect(secondMigratedBms == firstMigratedBms)

        // --- Scenario C: Cross-fingerprint with deleteOldIfUnused == true ---
        _ = try seedDocument(in: store, fingerprint: "fp_old_del", path: "/tmp/del.pdf", title: "Del", pageCount: 12, lastOpenedAt: 500)
        _ = try store.addBookmark(fingerprint: "fp_old_del", pageIndex: 11, pointY: nil, label: "End", createdAt: 501)
        try store.setJumpMark(JumpMarkRecord(fingerprint: "fp_old_del", markKey: "k", pageIndex: 11, pointX: 7, pointY: 8, updatedAt: 502))

        let newDelDoc = DocumentRecord(fingerprint: "fp_new_del", lastPath: "/tmp/del.pdf", title: "Del v2", pageCount: 6, lastOpenedAt: 600)
        try store.migrateDocumentFingerprint(
            from: "fp_old_del",
            to: newDelDoc,
            state: ReadingState(fingerprint: "fp_new_del", pageIndex: 5),
            deleteOldIfUnused: true
        )

        #expect(try store.document(fingerprint: "fp_old_del") == nil)
        #expect(try store.bookmarks(fingerprint: "fp_old_del").isEmpty)
        #expect(try store.jumpMarks(fingerprint: "fp_old_del").isEmpty)

        let newDelBms = try store.bookmarks(fingerprint: "fp_new_del")
        #expect(newDelBms.count == 1)
        #expect(newDelBms[0].pageIndex == 5)
        #expect(newDelBms[0].pointY == nil)
        #expect(newDelBms[0].label == "End")
        #expect(try store.jumpMarks(fingerprint: "fp_new_del") == [
            JumpMarkRecord(fingerprint: "fp_new_del", markKey: "k", pageIndex: 5, pointX: 7, pointY: 8, updatedAt: 502)
        ])
    }

    @Test("AppPreferences 2x2 scope (singleKeyShortcutsEnabled true/false x valid/invalid customKeybindings) and corrupt keybindings_json")
    func preferences2x2ScopeAndCorruptKeybindingsJSON() throws {
        // Codable round-trips for new Milestone 2 models
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let bm = BookmarkRecord(id: 7, fingerprint: "fp", pageIndex: 3, pointY: nil, label: "  Note ", createdAt: 10)
        #expect(try decoder.decode(BookmarkRecord.self, from: encoder.encode(bm)) == bm)

        let jm = JumpMarkRecord(fingerprint: "fp", markKey: "q", pageIndex: 2, pointX: 1.5, pointY: 2.5, updatedAt: 99)
        #expect(try decoder.decode(JumpMarkRecord.self, from: encoder.encode(jm)) == jm)

        let loc = NavigationLocation(pageIndex: 4, pointX: 12.0, pointY: 34.5)
        #expect(try decoder.decode(NavigationLocation.self, from: encoder.encode(loc)) == loc)

        let defaultPrefs = AppPreferences()
        #expect(defaultPrefs.singleKeyShortcutsEnabled == true)
        #expect(defaultPrefs.customKeybindings.isEmpty)
        #expect(try decoder.decode(AppPreferences.self, from: encoder.encode(defaultPrefs)) == defaultPrefs)

        try withTempDirectory { dir in
            let dbURL = dir.appendingPathComponent("prefs_v2.sqlite")
            let store = try SQLiteStore(databaseURL: dbURL)

            // Default preferences on empty DB
            #expect(try store.loadPreferences() == AppPreferences())

            // (1) singleKeyShortcutsEnabled == true + valid customKeybindings (including swapping two defaults)
            let enabledValid = AppPreferences(
                defaultTheme: .dark,
                defaultDisplayMode: .book,
                showProgressBar: false,
                wordsPerMinute: 260,
                singleKeyShortcutsEnabled: true,
                customKeybindings: [.scrollDown: "k", .scrollUp: "j", .search: "?"]
            )
            try store.savePreferences(enabledValid)
            #expect(try store.loadPreferences() == enabledValid)
            #expect(try decoder.decode(AppPreferences.self, from: encoder.encode(enabledValid)) == enabledValid)

            // (2) singleKeyShortcutsEnabled == false + valid customKeybindings -> preserved losslessly
            let disabledValid = AppPreferences(
                defaultTheme: .sepia,
                defaultDisplayMode: .continuous,
                showProgressBar: true,
                wordsPerMinute: 220,
                singleKeyShortcutsEnabled: false,
                customKeybindings: [.cycleTheme: "c", .toggleBookmark: "B"]
            )
            try store.savePreferences(disabledValid)
            let reloadedDisabled = try store.loadPreferences()
            #expect(reloadedDisabled == disabledValid)
            #expect(reloadedDisabled.singleKeyShortcutsEnabled == false)
            #expect(reloadedDisabled.customKeybindings == [.cycleTheme: "c", .toggleBookmark: "B"])

            // (3) & (4) Invalid/conflicting customKeybindings MUST be rejected under BOTH enabled == true AND enabled == false
            let invalidMaps: [[ShortcutAction: String]] = [
                [.scrollDown: " "],             // Space (0x20)
                [.scrollDown: ""],              // Empty
                [.scrollDown: "jj"],            // Multi-char
                [.scrollDown: "\t"],            // Control/whitespace
                [.scrollDown: "é"],             // Non-ASCII
                [.scrollDown: "k"],             // Conflicts with scrollUp's default "k"
                [.scrollDown: "x", .scrollUp: "x"] // Two overrides colliding
            ]
            #expect(!invalidMaps.isEmpty)
            for enabled in [true, false] {
                for badMap in invalidMaps {
                    expectInvalidInput(field: "customKeybindings") {
                        try store.savePreferences(AppPreferences(
                            singleKeyShortcutsEnabled: enabled,
                            customKeybindings: badMap
                        ))
                    }
                }
            }
            // Previously saved valid preferences remain intact after rejected saves
            #expect(try store.loadPreferences() == disabledValid)

            // Saving empty customKeybindings persists cleanly (NULL in SQL) and loads back as [:]
            let clearedBindings = AppPreferences(singleKeyShortcutsEnabled: false, customKeybindings: [:])
            try store.savePreferences(clearedBindings)
            #expect(try store.loadPreferences() == clearedBindings)
            #expect(querySingleString(at: dbURL, sql: "SELECT keybindings_json FROM app_preferences WHERE id = 1;") == nil)

            // Corrupt keybindings_json payloads MUST fail loudly with SQLITE_CORRUPT
            let corruptPayloads = [
                "{not valid json",
                "[\"j\", \"k\"]",
                "12345",
                "\"scroll_down\"",
                "{\"unknown_action\":\"x\"}",
                "{\"scroll_down\":123}",
                "{\"scroll_down\":\" \"}",
                "{\"scroll_down\":\"jj\"}",
                "{\"scroll_down\":\"é\"}",
                "{\"scroll_down\":\"k\"}" // Conflicts with default scrollUp = "k"
            ]
            #expect(!corruptPayloads.isEmpty)
            for payload in corruptPayloads {
                let escaped = payload.replacingOccurrences(of: "'", with: "''")
                try executeRawSQL(
                    at: dbURL,
                    sql: "UPDATE app_preferences SET keybindings_json = '\(escaped)' WHERE id = 1;"
                )
                expectDatabaseFailure(code: SQLITE_CORRUPT) {
                    _ = try store.loadPreferences()
                }
            }
        }
    }
}
