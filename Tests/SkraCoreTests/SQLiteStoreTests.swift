import Foundation
import SQLite3
import SkraCore
import Testing

@Suite("SQLiteStore & Models Persistence Tests")
struct SQLiteStoreTests {
    private func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skra-sqlite-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func expectDatabaseFailure(_ operation: () throws -> some Any) {
        do {
            _ = try operation()
            Issue.record("Expected SkraError.databaseFailure, but operation succeeded")
        } catch let error as SkraError {
            if case .databaseFailure(_, let message) = error {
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
            sqlite3_free(errMsg)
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
        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: cStr)
    }

    @Test("Domain models Codable round-trip, RecentDocumentSummary.progressFraction, and SkraError descriptions")
    func modelsRoundTripAndSummaries() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let rgbaDefault = RGBAColor(r: 0.2, g: 0.4, b: 0.6)
        #expect(rgbaDefault.a == 1.0)
        #expect(try decoder.decode(RGBAColor.self, from: encoder.encode(rgbaDefault)) == rgbaDefault)

        let rgbaCustom = RGBAColor(r: 0.1, g: 0.2, b: 0.3, a: 0.5)
        #expect(try decoder.decode(RGBAColor.self, from: encoder.encode(rgbaCustom)) == rgbaCustom)

        let doc = DocumentRecord(
            fingerprint: String(repeating: "a", count: 64),
            lastPath: "/tmp/book.pdf",
            title: "Book",
            pageCount: 10,
            lastOpenedAt: 1_700_000_000
        )
        #expect(try decoder.decode(DocumentRecord.self, from: encoder.encode(doc)) == doc)

        let defaultState = ReadingState(fingerprint: doc.fingerprint)
        #expect(try decoder.decode(ReadingState.self, from: encoder.encode(defaultState)) == defaultState)

        let customState = ReadingState(
            fingerprint: doc.fingerprint,
            pageIndex: 4,
            pointX: 12.5,
            pointY: 420.0,
            scaleFactor: 1.5,
            autoScales: false,
            displayMode: .book,
            firstPageIsCover: false,
            marginCropEnabled: true,
            preservePhotos: false,
            themeOverride: .softPaper,
            darkPageOverride: true
        )
        #expect(try decoder.decode(ReadingState.self, from: encoder.encode(customState)) == customState)

        let tab = OpenTabEntry(windowGroup: 1, tabOrder: 2, fingerprint: doc.fingerprint, filePath: doc.lastPath)
        #expect(try decoder.decode(OpenTabEntry.self, from: encoder.encode(tab)) == tab)

        let prefs = AppPreferences(defaultTheme: .sepia, defaultDisplayMode: .single, showProgressBar: false, wordsPerMinute: 310)
        #expect(try decoder.decode(AppPreferences.self, from: encoder.encode(prefs)) == prefs)

        let singlePageDoc = DocumentRecord(fingerprint: "f1", lastPath: "/a.pdf", title: "A", pageCount: 1, lastOpenedAt: 1)
        #expect(RecentDocumentSummary(document: singlePageDoc, readingState: nil).progressFraction == 1.0)
        #expect(RecentDocumentSummary(document: doc, readingState: nil).progressFraction == 0.1)
        #expect(RecentDocumentSummary(document: doc, readingState: customState).progressFraction == 0.5)

        var overState = defaultState
        overState.pageIndex = 999
        #expect(RecentDocumentSummary(document: doc, readingState: overState).progressFraction == 1.0)

        var negativeState = defaultState
        negativeState.pageIndex = -10
        #expect(RecentDocumentSummary(document: doc, readingState: negativeState).progressFraction == 0.0)

        let errors: [SkraError] = [
            .fileNotFound(path: "/missing.pdf"),
            .fileUnreadable(path: "/bad.pdf", reason: "denied"),
            .invalidPDF(path: "/corrupt.pdf"),
            .databaseFailure(code: 19, message: "constraint"),
            .invalidInput(field: "limit", reason: "must be >= 1"),
            .saveFailed(path: "/out.pdf", reason: "disk full"),
            .renderFailed(reason: "empty cropBox")
        ]
        #expect(!errors.isEmpty)
        for err in errors {
            #expect(err.errorDescription != nil)
            #expect(!(err.errorDescription ?? "").isEmpty)
        }
    }

    @Test("Schema version is 2 on in-memory DB and disk DB enables WAL and creates parent directories")
    func initializationSchemaAndWAL() throws {
        #expect(SQLiteStore.currentSchemaVersion == 2)

        let memStore = try SQLiteStore.inMemory()
        #expect(try memStore.schemaVersion() == 2)

        try withTempDirectory { dir in
            let dbURL = dir
                .appendingPathComponent("deep/nested/folder", isDirectory: true)
                .appendingPathComponent("skra.sqlite")
            do {
                let diskStore = try SQLiteStore(databaseURL: dbURL)
                #expect(try diskStore.schemaVersion() == 2)
                let doc = DocumentRecord(
                    fingerprint: "fp_persist",
                    lastPath: "/tmp/persist.pdf",
                    title: "Persist",
                    pageCount: 5,
                    lastOpenedAt: 100
                )
                try diskStore.upsertDocument(doc)
            }

            let journalMode = querySingleString(at: dbURL, sql: "PRAGMA journal_mode;")?.lowercased()
            #expect(journalMode == "wal")

            let reopened = try SQLiteStore(databaseURL: dbURL)
            #expect(try reopened.schemaVersion() == 2)
            #expect(try reopened.document(fingerprint: "fp_persist")?.title == "Persist")
        }
    }

    @Test("DocumentRecord upsert, path normalization, byPath tie-breaking, and validation boundaries")
    func documentCRUDNormalizationAndValidation() throws {
        let store = try SQLiteStore.inMemory()

        #expect(try store.document(fingerprint: "nonexistent") == nil)
        #expect(try store.document(byPath: "/tmp/nonexistent.pdf") == nil)
        try store.removeDocument(fingerprint: "nonexistent")

        let unnormalizedPath = "/tmp/skra-dir/sub/.././paper.pdf"
        let normalizedPath = URL(fileURLWithPath: unnormalizedPath).standardizedFileURL.path

        let doc1 = DocumentRecord(
            fingerprint: "fp_b",
            lastPath: unnormalizedPath,
            title: "Paper v1",
            pageCount: 12,
            lastOpenedAt: 500
        )
        try store.upsertDocument(doc1)

        let loaded = try #require(try store.document(fingerprint: "fp_b"))
        #expect(loaded.lastPath == normalizedPath)
        #expect(loaded.title == "Paper v1")
        #expect(loaded.pageCount == 12)
        #expect(loaded.lastOpenedAt == 500)

        #expect(try store.document(byPath: unnormalizedPath)?.fingerprint == "fp_b")
        #expect(try store.document(byPath: normalizedPath)?.fingerprint == "fp_b")

        let doc2 = DocumentRecord(
            fingerprint: "fp_c",
            lastPath: normalizedPath,
            title: "Paper v2",
            pageCount: 14,
            lastOpenedAt: 600
        )
        try store.upsertDocument(doc2)
        #expect(try store.document(byPath: normalizedPath)?.fingerprint == "fp_c")

        let docTie = DocumentRecord(
            fingerprint: "fp_a",
            lastPath: normalizedPath,
            title: "Paper Tie",
            pageCount: 14,
            lastOpenedAt: 600
        )
        try store.upsertDocument(docTie)
        #expect(try store.document(byPath: normalizedPath)?.fingerprint == "fp_a")

        try store.upsertDocument(DocumentRecord(
            fingerprint: "fp_zero_ts",
            lastPath: "/tmp/zero.pdf",
            title: "Zero TS",
            pageCount: 1,
            lastOpenedAt: 0
        ))
        #expect(try store.document(fingerprint: "fp_zero_ts")?.lastOpenedAt == 0)

        expectInvalidInput(field: "fingerprint") {
            try store.upsertDocument(DocumentRecord(fingerprint: "   \n\t ", lastPath: "/a.pdf", title: "T", pageCount: 1, lastOpenedAt: 1))
        }
        expectInvalidInput(field: "lastPath") {
            try store.upsertDocument(DocumentRecord(fingerprint: "fp_x", lastPath: "  ", title: "T", pageCount: 1, lastOpenedAt: 1))
        }
        expectInvalidInput(field: "title") {
            try store.upsertDocument(DocumentRecord(fingerprint: "fp_x", lastPath: "/a.pdf", title: "", pageCount: 1, lastOpenedAt: 1))
        }
        expectInvalidInput(field: "pageCount") {
            try store.upsertDocument(DocumentRecord(fingerprint: "fp_x", lastPath: "/a.pdf", title: "T", pageCount: 0, lastOpenedAt: 1))
        }
        expectInvalidInput(field: "pageCount") {
            try store.upsertDocument(DocumentRecord(fingerprint: "fp_x", lastPath: "/a.pdf", title: "T", pageCount: -3, lastOpenedAt: 1))
        }
        expectInvalidInput(field: "lastOpenedAt") {
            try store.upsertDocument(DocumentRecord(fingerprint: "fp_x", lastPath: "/a.pdf", title: "T", pageCount: 1, lastOpenedAt: -1))
        }
        expectInvalidInput(field: "fingerprint") {
            try store.document(fingerprint: "")
        }
        expectInvalidInput(field: "path") {
            try store.document(byPath: "   ")
        }
        expectInvalidInput(field: "fingerprint") {
            try store.removeDocument(fingerprint: "\t\n")
        }
    }

    @Test("ReadingState round-trip, 2x2 overrides, cascade preservation on upsertDocument, and cascade deletion on removeDocument")
    func readingStateRoundTripAndCascadeSafety() throws {
        let store = try SQLiteStore.inMemory()
        let fp = "fp_doc_state"

        expectDatabaseFailure {
            try store.saveReadingState(ReadingState(fingerprint: fp))
        }

        let initialDoc = DocumentRecord(
            fingerprint: fp,
            lastPath: "/Users/reader/Downloads/book.pdf",
            title: "Distributed Systems",
            pageCount: 300,
            lastOpenedAt: 1_000
        )
        try store.upsertDocument(initialDoc)
        #expect(try store.readingState(fingerprint: fp) == nil)

        let defaultState = ReadingState(fingerprint: fp)
        try store.saveReadingState(defaultState)
        #expect(try store.readingState(fingerprint: fp) == defaultState)

        let themeOptions: [ColorTheme?] = [nil] + ColorTheme.allCases.map { Optional($0) }
        let darkOverrides: [Bool?] = [nil, true, false]
        #expect(!themeOptions.isEmpty && !darkOverrides.isEmpty)

        for mode in DisplayMode.allCases {
            for cover in [true, false] {
                for themeOpt in themeOptions {
                    for darkOpt in darkOverrides {
                        let candidate = ReadingState(
                            fingerprint: fp,
                            pageIndex: 27,
                            pointX: -14.25,
                            pointY: 512.75,
                            scaleFactor: 1.35,
                            autoScales: false,
                            displayMode: mode,
                            firstPageIsCover: cover,
                            marginCropEnabled: true,
                            preservePhotos: false,
                            themeOverride: themeOpt,
                            darkPageOverride: darkOpt
                        )
                        try store.saveReadingState(candidate)
                        let roundTripped = try #require(try store.readingState(fingerprint: fp))
                        #expect(roundTripped == candidate)
                    }
                }
            }
        }

        let pinnedState = ReadingState(
            fingerprint: fp,
            pageIndex: 144,
            pointX: 32.0,
            pointY: 640.5,
            scaleFactor: 1.8,
            autoScales: false,
            displayMode: .book,
            firstPageIsCover: true,
            marginCropEnabled: true,
            preservePhotos: true,
            themeOverride: .dark,
            darkPageOverride: false
        )
        try store.saveReadingState(pinnedState)

        let movedDoc = DocumentRecord(
            fingerprint: fp,
            lastPath: "/Users/reader/Library/Books/renamed-book.pdf",
            title: "Distributed Systems (2nd Ed)",
            pageCount: 300,
            lastOpenedAt: 2_500
        )
        try store.upsertDocument(movedDoc)

        #expect(try store.document(fingerprint: fp) == movedDoc)
        #expect(try store.readingState(fingerprint: fp) == pinnedState)

        try store.removeDocument(fingerprint: fp)
        #expect(try store.document(fingerprint: fp) == nil)
        #expect(try store.readingState(fingerprint: fp) == nil)
    }

    @Test("saveReadingState validates camelCase field names for invalid numeric and string inputs")
    func readingStateValidationErrors() throws {
        let store = try SQLiteStore.inMemory()
        try store.upsertDocument(DocumentRecord(
            fingerprint: "fp_valid",
            lastPath: "/tmp/valid.pdf",
            title: "Valid",
            pageCount: 10,
            lastOpenedAt: 10
        ))

        expectInvalidInput(field: "fingerprint") {
            try store.saveReadingState(ReadingState(fingerprint: "   "))
        }
        expectInvalidInput(field: "fingerprint") {
            try store.readingState(fingerprint: "")
        }
        expectInvalidInput(field: "pageIndex") {
            try store.saveReadingState(ReadingState(fingerprint: "fp_valid", pageIndex: -1))
        }
        for badCoord in [Double.nan, Double.infinity, -Double.infinity] {
            expectInvalidInput(field: "pointX") {
                try store.saveReadingState(ReadingState(fingerprint: "fp_valid", pointX: badCoord))
            }
            expectInvalidInput(field: "pointY") {
                try store.saveReadingState(ReadingState(fingerprint: "fp_valid", pointY: badCoord))
            }
        }
        for badScale in [0.0, -0.5, Double.nan, Double.infinity, -Double.infinity] {
            expectInvalidInput(field: "scaleFactor") {
                try store.saveReadingState(ReadingState(fingerprint: "fp_valid", scaleFactor: badScale))
            }
        }
    }

    @Test("recentDocuments orders newest-first, filters title/filename without parent dirs, applies limit post-filter, and neutralizes SQL wildcards/injection")
    func recentDocumentsSearchOrderingAndSafety() throws {
        let store = try SQLiteStore.inMemory()

        let docs = [
            DocumentRecord(
                fingerprint: "fp_2",
                lastPath: "/Users/alice/SecretParentFolder/alpha_notes.pdf",
                title: "Linear Algebra",
                pageCount: 100,
                lastOpenedAt: 300
            ),
            DocumentRecord(
                fingerprint: "fp_1",
                lastPath: "/Users/alice/Books/quantum-computing.pdf",
                title: "Quantum Mechanics",
                pageCount: 200,
                lastOpenedAt: 300
            ),
            DocumentRecord(
                fingerprint: "fp_3",
                lastPath: "/Users/alice/Books/100%_complete_guide.pdf",
                title: "100% Complete_Guide",
                pageCount: 50,
                lastOpenedAt: 200
            ),
            DocumentRecord(
                fingerprint: "fp_4",
                lastPath: "/Users/alice/Books/older-quantum.pdf",
                title: "Advanced Quantum Field Theory",
                pageCount: 400,
                lastOpenedAt: 100
            )
        ]
        for d in docs {
            try store.upsertDocument(d)
        }
        try store.saveReadingState(ReadingState(fingerprint: "fp_1", pageIndex: 49))

        let all = try store.recentDocuments(limit: 50, query: nil)
        #expect(all.map(\.document.fingerprint) == ["fp_1", "fp_2", "fp_3", "fp_4"])
        #expect(all[0].readingState?.pageIndex == 49)
        #expect(all[1].readingState == nil)

        let whitespaceAll = try store.recentDocuments(limit: 50, query: "   \t\n ")
        #expect(whitespaceAll.count == 4)

        let parentMatch = try store.recentDocuments(limit: 50, query: "SecretParentFolder")
        #expect(parentMatch.isEmpty)

        let filenameMatch = try store.recentDocuments(limit: 50, query: "  ALPHA_NOTES.PDF ")
        #expect(filenameMatch.map(\.document.fingerprint) == ["fp_2"])

        let quantumLimited = try store.recentDocuments(limit: 2, query: "QUANTUM")
        #expect(quantumLimited.map(\.document.fingerprint) == ["fp_1", "fp_4"])
        let quantumTop1 = try store.recentDocuments(limit: 1, query: "quantum")
        #expect(quantumTop1.map(\.document.fingerprint) == ["fp_1"])

        let percentMatches = try store.recentDocuments(limit: 50, query: "%")
        #expect(percentMatches.map(\.document.fingerprint) == ["fp_3"])

        let underscoreMatches = try store.recentDocuments(limit: 50, query: "_Guide")
        #expect(underscoreMatches.map(\.document.fingerprint) == ["fp_3"])

        let injectionMatches = try store.recentDocuments(limit: 50, query: "' OR 1=1 --")
        #expect(injectionMatches.isEmpty)
        #expect(try store.recentDocuments().count == 4)

        expectInvalidInput(field: "limit") {
            try store.recentDocuments(limit: 0)
        }
        expectInvalidInput(field: "limit") {
            try store.recentDocuments(limit: -5)
        }
    }

    @Test("saveOpenTabs sorts on load, replaces atomically, rejects duplicate keys and invalid fields without mutating prior state")
    func openTabsAtomicReplacementAndRollback() throws {
        let store = try SQLiteStore.inMemory()
        #expect(try store.loadOpenTabs().isEmpty)

        let initialTabs = [
            OpenTabEntry(windowGroup: 1, tabOrder: 0, fingerprint: "fp_w1_t0", filePath: "/tmp/w1t0.pdf"),
            OpenTabEntry(windowGroup: 0, tabOrder: 1, fingerprint: "fp_w0_t1", filePath: "/tmp/w0t1.pdf"),
            OpenTabEntry(windowGroup: 0, tabOrder: 0, fingerprint: "fp_w0_t0", filePath: "/tmp/w0t0.pdf")
        ]
        try store.saveOpenTabs(initialTabs)

        let sortedLoaded = try store.loadOpenTabs()
        #expect(sortedLoaded == [
            OpenTabEntry(windowGroup: 0, tabOrder: 0, fingerprint: "fp_w0_t0", filePath: "/tmp/w0t0.pdf"),
            OpenTabEntry(windowGroup: 0, tabOrder: 1, fingerprint: "fp_w0_t1", filePath: "/tmp/w0t1.pdf"),
            OpenTabEntry(windowGroup: 1, tabOrder: 0, fingerprint: "fp_w1_t0", filePath: "/tmp/w1t0.pdf")
        ])

        expectInvalidInput(field: "windowGroup") {
            try store.saveOpenTabs([OpenTabEntry(windowGroup: -1, tabOrder: 0, fingerprint: "fp", filePath: "/a.pdf")])
        }
        expectInvalidInput(field: "tabOrder") {
            try store.saveOpenTabs([OpenTabEntry(windowGroup: 0, tabOrder: -1, fingerprint: "fp", filePath: "/a.pdf")])
        }
        expectInvalidInput(field: "fingerprint") {
            try store.saveOpenTabs([OpenTabEntry(windowGroup: 0, tabOrder: 0, fingerprint: "  ", filePath: "/a.pdf")])
        }
        expectInvalidInput(field: "filePath") {
            try store.saveOpenTabs([OpenTabEntry(windowGroup: 0, tabOrder: 0, fingerprint: "fp", filePath: "")])
        }
        expectInvalidInput(field: "tabs") {
            try store.saveOpenTabs([
                OpenTabEntry(windowGroup: 0, tabOrder: 1, fingerprint: "fp_a", filePath: "/a.pdf"),
                OpenTabEntry(windowGroup: 0, tabOrder: 1, fingerprint: "fp_b", filePath: "/b.pdf")
            ])
        }
        #expect(try store.loadOpenTabs() == sortedLoaded)

        try store.saveOpenTabs([])
        #expect(try store.loadOpenTabs().isEmpty)
    }

    @Test("AppPreferences defaults, updates, WPM bounds [50, 1000], and corrupt enum DB rejection")
    func preferencesAndCorruptEnumHandling() throws {
        try withTempDirectory { dir in
            let dbURL = dir.appendingPathComponent("prefs.sqlite")
            let store = try SQLiteStore(databaseURL: dbURL)

            #expect(try store.loadPreferences() == AppPreferences())

            let minPrefs = AppPreferences(defaultTheme: .dark, defaultDisplayMode: .book, showProgressBar: false, wordsPerMinute: 50)
            try store.savePreferences(minPrefs)
            #expect(try store.loadPreferences() == minPrefs)

            let maxPrefs = AppPreferences(defaultTheme: .sepia, defaultDisplayMode: .single, showProgressBar: true, wordsPerMinute: 1000)
            try store.savePreferences(maxPrefs)
            #expect(try store.loadPreferences() == maxPrefs)

            for badWPM in [-100, 0, 49, 1001, 5000] {
                expectInvalidInput(field: "wordsPerMinute") {
                    try store.savePreferences(AppPreferences(wordsPerMinute: badWPM))
                }
            }
            #expect(try store.loadPreferences() == maxPrefs)

            try store.upsertDocument(DocumentRecord(
                fingerprint: "fp_corrupt",
                lastPath: "/tmp/corrupt.pdf",
                title: "Corrupt",
                pageCount: 5,
                lastOpenedAt: 10
            ))
            try store.saveReadingState(ReadingState(fingerprint: "fp_corrupt", themeOverride: .dark))

            try executeRawSQL(at: dbURL, sql: "UPDATE app_preferences SET default_theme = 'invalid_theme';")
            expectDatabaseFailure {
                _ = try store.loadPreferences()
            }

            try executeRawSQL(at: dbURL, sql: "UPDATE app_preferences SET default_theme = 'dark', default_display_mode = 'invalid_mode';")
            expectDatabaseFailure {
                _ = try store.loadPreferences()
            }

            try executeRawSQL(at: dbURL, sql: "UPDATE reading_state SET display_mode = 'invalid_layout' WHERE fingerprint = 'fp_corrupt';")
            expectDatabaseFailure {
                _ = try store.readingState(fingerprint: "fp_corrupt")
            }

            try executeRawSQL(at: dbURL, sql: "UPDATE reading_state SET display_mode = 'book', theme_override = 'neon' WHERE fingerprint = 'fp_corrupt';")
            expectDatabaseFailure {
                _ = try store.readingState(fingerprint: "fp_corrupt")
            }
        }
    }

    @Test("Concurrent reads and writes across Swift tasks serialize cleanly via internal lock")
    func concurrentAccessThreadSafety() async throws {
        let store = try SQLiteStore.inMemory()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<24 {
                group.addTask {
                    let fp = "fp_concurrent_\(i)"
                    try store.upsertDocument(DocumentRecord(
                        fingerprint: fp,
                        lastPath: "/tmp/doc_\(i).pdf",
                        title: "Concurrent Document \(i)",
                        pageCount: i + 1,
                        lastOpenedAt: Int64(1_000 + i)
                    ))
                    try store.saveReadingState(ReadingState(
                        fingerprint: fp,
                        pageIndex: i,
                        pointX: Double(i),
                        pointY: Double(i * 10),
                        scaleFactor: 1.25
                    ))
                    _ = try store.recentDocuments(limit: 10, query: "Concurrent")
                    _ = try store.loadPreferences()
                }
            }
            try await group.waitForAll()
        }

        let all = try store.recentDocuments(limit: 50)
        #expect(all.count == 24)
    }

    @Test("migrateDocumentFingerprint atomically migrates state, respects deleteOldIfUnused, and rolls back on invalid input")
    func migrateDocumentFingerprintAtomicAndSafe() throws {
        let store = try SQLiteStore.inMemory()

        // 1. deleteOldIfUnused == true removes old document & cascades old reading_state
        let oldDoc1 = DocumentRecord(
            fingerprint: "fp_old_1",
            lastPath: "/tmp/manual.pdf",
            title: "Manual",
            pageCount: 40,
            lastOpenedAt: 1_000
        )
        let oldState1 = ReadingState(
            fingerprint: "fp_old_1",
            pageIndex: 12,
            pointX: 10,
            pointY: 500,
            scaleFactor: 1.4,
            autoScales: false,
            displayMode: .book,
            themeOverride: .dark
        )
        try store.upsertDocument(oldDoc1)
        try store.saveReadingState(oldState1)

        let newDoc1 = DocumentRecord(
            fingerprint: "fp_new_1",
            lastPath: "/tmp/manual.pdf",
            title: "Manual",
            pageCount: 42,
            lastOpenedAt: 2_000
        )
        let newState1 = ReadingState(
            fingerprint: "fp_new_1",
            pageIndex: 12,
            pointX: 10,
            pointY: 500,
            scaleFactor: 1.4,
            autoScales: false,
            displayMode: .book,
            themeOverride: .dark
        )
        try store.migrateDocumentFingerprint(
            from: "fp_old_1",
            to: newDoc1,
            state: newState1,
            deleteOldIfUnused: true
        )

        #expect(try store.document(fingerprint: "fp_old_1") == nil)
        #expect(try store.readingState(fingerprint: "fp_old_1") == nil)
        #expect(try store.document(fingerprint: "fp_new_1") == newDoc1)
        #expect(try store.readingState(fingerprint: "fp_new_1") == newState1)

        // 2. deleteOldIfUnused == false keeps old document & state intact alongside new fingerprint
        let oldDoc2 = DocumentRecord(
            fingerprint: "fp_old_2",
            lastPath: "/tmp/shared.pdf",
            title: "Shared Copy",
            pageCount: 20,
            lastOpenedAt: 3_000
        )
        let oldState2 = ReadingState(fingerprint: "fp_old_2", pageIndex: 5, pointY: 320)
        try store.upsertDocument(oldDoc2)
        try store.saveReadingState(oldState2)

        let newDoc2 = DocumentRecord(
            fingerprint: "fp_new_2",
            lastPath: "/tmp/shared.pdf",
            title: "Shared Copy",
            pageCount: 20,
            lastOpenedAt: 4_000
        )
        let newState2 = ReadingState(fingerprint: "fp_new_2", pageIndex: 6, pointY: 410)
        try store.migrateDocumentFingerprint(
            from: "fp_old_2",
            to: newDoc2,
            state: newState2,
            deleteOldIfUnused: false
        )

        #expect(try store.document(fingerprint: "fp_old_2") == oldDoc2)
        #expect(try store.readingState(fingerprint: "fp_old_2") == oldState2)
        #expect(try store.document(fingerprint: "fp_new_2") == newDoc2)
        #expect(try store.readingState(fingerprint: "fp_new_2") == newState2)

        // 3. Migrating to the same fingerprint with deleteOldIfUnused == true updates in place without deleting
        let updatedSameDoc = DocumentRecord(
            fingerprint: "fp_new_2",
            lastPath: "/tmp/shared.pdf",
            title: "Shared Copy Updated",
            pageCount: 21,
            lastOpenedAt: 5_000
        )
        let updatedSameState = ReadingState(fingerprint: "fp_new_2", pageIndex: 7, pointY: 420)
        try store.migrateDocumentFingerprint(
            from: "fp_new_2",
            to: updatedSameDoc,
            state: updatedSameState,
            deleteOldIfUnused: true
        )
        #expect(try store.document(fingerprint: "fp_new_2") == updatedSameDoc)
        #expect(try store.readingState(fingerprint: "fp_new_2") == updatedSameState)

        // 4. Validation errors reject atomically without mutating prior rows
        expectInvalidInput(field: "oldFingerprint") {
            try store.migrateDocumentFingerprint(
                from: "   ",
                to: newDoc2,
                state: newState2,
                deleteOldIfUnused: true
            )
        }
        expectInvalidInput(field: "state") {
            try store.migrateDocumentFingerprint(
                from: "fp_old_2",
                to: DocumentRecord(
                    fingerprint: "fp_mismatched",
                    lastPath: "/tmp/m.pdf",
                    title: "M",
                    pageCount: 1,
                    lastOpenedAt: 1
                ),
                state: ReadingState(fingerprint: "fp_other"),
                deleteOldIfUnused: true
            )
        }
        #expect(try store.document(fingerprint: "fp_old_2") == oldDoc2)
        #expect(try store.document(fingerprint: "fp_mismatched") == nil)
    }

    @Test("SQLite text decoding uses sqlite3_column_bytes for embedded NUL-byte safe round-trip")
    func nulByteSafeTextRoundTrip() throws {
        let store = try SQLiteStore.inMemory()
        let titleWithNul = "Intro\0HiddenSuffix"
        let doc = DocumentRecord(
            fingerprint: "fp_nul_test",
            lastPath: "/tmp/nul_test.pdf",
            title: titleWithNul,
            pageCount: 3,
            lastOpenedAt: 9_999
        )
        try store.upsertDocument(doc)

        let loaded = try #require(try store.document(fingerprint: "fp_nul_test"))
        #expect(loaded.title == titleWithNul)
        #expect(loaded.title.utf8.count == titleWithNul.utf8.count)

        let recent = try store.recentDocuments(limit: 10)
        #expect(recent.first?.document.title == titleWithNul)
    }
}
