import Foundation
import SkraCore
import Testing

@Suite("CommandPaletteEngine Tests")
struct CommandPaletteEngineTests {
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

    @Test("defaultActionItems returns every canonical actions with exact IDs, titles, and singleKeyShortcutsEnabled hint behavior")
    func canonical30ActionsAndShortcutHints() throws {
        #expect(CommandPaletteEngine.defaultLimit == 50)

        let expectedCatalog: [(CommandPaletteActionID, String, String?, String?)] = [
            (.themeLight, "Theme: Light", nil, nil),
            (.themeDark, "Theme: Dark", nil, nil),
            (.themeSepia, "Theme: Sepia", nil, nil),
            (.themeSoftPaper, "Theme: Soft Paper", nil, nil),
            (.themeUseDefault, "Theme: Use App Default", nil, nil),
            (.cycleTheme, "Cycle Color Theme", "t", nil),
            (.modeContinuous, "Layout: Continuous Scroll", "⌘1", "⌘1"),
            (.modeSingle, "Layout: Single Page", "⌘2", "⌘2"),
            (.modeBook, "Layout: Book Mode", "⌘3", "⌘3"),
            (.toggleFirstPageIsCover, "Toggle First Page Is Cover", nil, nil),
            (.toggleMarginCrop, "Trim Margins", "⇧⌘M", "⇧⌘M"),
            (.togglePreservePhotos, "Toggle Preserve Photos", nil, nil),
            (.toggleSidebar, "Toggle Sidebar", "⌥⌘S", "⌥⌘S"),
            (.showSidebarContents, "Sidebar: Table of Contents", nil, nil),
            (.showSidebarThumbnails, "Sidebar: Page Thumbnails", nil, nil),
            (.showSidebarBookmarks, "Sidebar: Bookmarks", "⌥⌘B", "⌥⌘B"),
            (.showSidebarAnnotations, "Sidebar: Annotations", nil, nil),
            (.toggleBookmark, "Toggle Bookmark", "⌘D", "⌘D"),
            (.openSearch, "Find in Document", "⌘F", "⌘F"),
            (.navigateBack, "Navigate Back", "⌘[", "⌘["),
            (.navigateForward, "Navigate Forward", "⌘]", "⌘]"),
            (.toggleFullscreen, "Toggle Distraction-Free Fullscreen", "⌃⌘F", "⌃⌘F"),
            (.zoomIn, "Zoom In", "⌘=", "⌘="),
            (.zoomOut, "Zoom Out", "⌘-", "⌘-"),
            (.zoomActualSize, "Actual Size", "⌘0", "⌘0"),
            (.zoomToFit, "Zoom to Fit", "⌘9", "⌘9"),
            (.highlightSelection, "Highlight Selection", "⌃⌘H", "⌃⌘H"),
            (.addNote, "Add Note…", "⌃⌘N", "⌃⌘N"),
            (.snipRegion, "Snip Diagram…", "⌃⌘S", "⌃⌘S"),
            (.placeSignature, "Place Signature…", nil, nil),
            (.drawSignature, "Draw New Signature…", nil, nil),
            (.exportNotes, "Export Notes…", "⌃⌘E", "⌃⌘E"),
            (.splitSideBySide, "Split View Side by Side", "⌃⌘\\", "⌃⌘\\"),
            (.splitStacked, "Split View Stacked", "⌥⌘\\", "⌥⌘\\"),
            (.pinRegion, "Pin Region…", "⌃⌘P", "⌃⌘P"),
            (.closeSplit, "Close Split View", nil, nil),
            (.recognizePage, "Recognize Text on This Page", nil, nil),
            (.recognizeDocument, "Recognize Text in Document", nil, nil),
            (.organizePages, "Organize Pages…", "⌃⌘O", "⌃⌘O"),
            (.compressScreen, "Save Compressed Copy: Screen…", nil, nil),
            (.compressBalanced, "Save Compressed Copy: Balanced…", nil, nil),
            (.compressPrint, "Save Compressed Copy: Print…", nil, nil),
            (.openLibrary, "Library…", "⇧⌘L", "⇧⌘L"),
            (.saveDocument, "Save Document", "⌘S", "⌘S"),
            (.printDocument, "Print…", "⌘P", "⌘P"),
            (.openFile, "Open PDF…", "⌘O", "⌘O"),
            (.openContinueReading, "Continue Reading", "⇧⌘O", "⇧⌘O"),
            (.openSettings, "Settings…", "⌘,", "⌘,")
        ]
        #expect(expectedCatalog.count == CommandPaletteActionID.allCases.count)

        let enabledItems = CommandPaletteEngine.defaultActionItems(preferences: AppPreferences(singleKeyShortcutsEnabled: true))
        let disabledItems = CommandPaletteEngine.defaultActionItems(preferences: AppPreferences(singleKeyShortcutsEnabled: false))
        #expect(enabledItems.count == expectedCatalog.count)
        #expect(disabledItems.count == expectedCatalog.count)
        #expect(Set(enabledItems.map(\.id)).count == expectedCatalog.count)

        let enabledByID = Dictionary(uniqueKeysWithValues: enabledItems.map { ($0.id, $0) })
        let disabledByID = Dictionary(uniqueKeysWithValues: disabledItems.map { ($0.id, $0) })

        for (actionID, title, enabledHint, disabledHint) in expectedCatalog {
            let expectedID = "action.\(actionID.rawValue)"
            let enabledItem = try #require(enabledByID[expectedID])
            #expect(enabledItem.kind == .action)
            #expect(enabledItem.title == title)
            #expect(enabledItem.payload == .action(actionID))
            #expect(enabledItem.shortcutHint == enabledHint)

            let disabledItem = try #require(disabledByID[expectedID])
            #expect(disabledItem.kind == .action)
            #expect(disabledItem.title == title)
            #expect(disabledItem.payload == .action(actionID))
            #expect(disabledItem.shortcutHint == disabledHint)
        }

        // Custom rebinding updates cycleTheme shortcutHint when enabled, hides it when disabled, and falls back to "t" on invalid override
        let reboundEnabled = CommandPaletteEngine.defaultActionItems(preferences: AppPreferences(
            singleKeyShortcutsEnabled: true,
            customKeybindings: [.cycleTheme: "c"]
        ))
        #expect(reboundEnabled.first(where: { $0.id == "action.cycle_theme" })?.shortcutHint == "c")

        let reboundDisabled = CommandPaletteEngine.defaultActionItems(preferences: AppPreferences(
            singleKeyShortcutsEnabled: false,
            customKeybindings: [.cycleTheme: "c"]
        ))
        #expect(reboundDisabled.first(where: { $0.id == "action.cycle_theme" })?.shortcutHint == nil)

        let invalidRebound = CommandPaletteEngine.defaultActionItems(preferences: AppPreferences(
            singleKeyShortcutsEnabled: true,
            customKeybindings: [.cycleTheme: " "]
        ))
        #expect(invalidRebound.first(where: { $0.id == "action.cycle_theme" })?.shortcutHint == "t")
    }

    @Test("buildItems produces deterministic IDs/subtitles/payloads and excludes currentFingerprint")
    func buildItemsFormattingAndCurrentExclusion() {
        let actions = [
            CommandPaletteItem(
                id: "action.open_search",
                kind: .action,
                title: "Find in Document",
                shortcutHint: "⌘F",
                payload: .action(.openSearch)
            )
        ]
        let outlines = [
            OutlineItem(id: "outline-0", title: "Introduction", pageIndex: 0, pointX: 72, pointY: 700, depth: 1, preOrderIndex: 0),
            OutlineItem(id: "outline-1", title: "Methods", pageIndex: 4, pointX: nil, pointY: 500, depth: 2, preOrderIndex: 1)
        ]
        let bookmarks = [
            BookmarkRecord(id: 42, fingerprint: "fp_curr", pageIndex: 9, pointY: 320.5, label: "Key Proof", createdAt: 100)
        ]
        let recents = [
            RecentDocumentSummary(
                document: DocumentRecord(fingerprint: "fp_curr", lastPath: "/Users/me/Books/current.pdf", title: "Current Book", pageCount: 50, lastOpenedAt: 200),
                readingState: nil
            ),
            RecentDocumentSummary(
                document: DocumentRecord(fingerprint: "fp_other", lastPath: "/Users/me/Papers/quantum_notes.pdf", title: "Quantum Notes", pageCount: 30, lastOpenedAt: 150),
                readingState: nil
            )
        ]

        let filtered = CommandPaletteEngine.buildItems(
            actions: actions,
            outlineItems: outlines,
            bookmarks: bookmarks,
            recentDocuments: recents,
            currentFingerprint: "fp_curr"
        )
        #expect(filtered.count == 5)
        #expect(filtered[0] == actions[0])

        #expect(filtered[1].id == "heading-outline-0")
        #expect(filtered[1].kind == .heading)
        #expect(filtered[1].title == "Introduction")
        #expect(filtered[1].subtitle == "Page 1")
        #expect(filtered[1].payload == .jumpToOutline(pageIndex: 0, pointX: 72, pointY: 700))

        #expect(filtered[2].id == "heading-outline-1")
        #expect(filtered[2].subtitle == "Page 5")
        #expect(filtered[2].payload == .jumpToOutline(pageIndex: 4, pointX: nil, pointY: 500))

        #expect(filtered[3].id == "bookmark-42")
        #expect(filtered[3].kind == .bookmark)
        #expect(filtered[3].title == "Key Proof")
        #expect(filtered[3].subtitle == "Page 10")
        #expect(filtered[3].payload == .jumpToBookmark(bookmarkID: 42, pageIndex: 9, pointY: 320.5))

        #expect(filtered[4].id == "recent-fp_other")
        #expect(filtered[4].kind == .recentDocument)
        #expect(filtered[4].title == "Quantum Notes")
        #expect(filtered[4].subtitle == "quantum_notes.pdf")
        #expect(filtered[4].payload == .openRecentDocument(fingerprint: "fp_other", filePath: "/Users/me/Papers/quantum_notes.pdf"))

        // When currentFingerprint == nil, all recent documents are included
        let unfiltered = CommandPaletteEngine.buildItems(
            actions: [],
            outlineItems: [],
            bookmarks: [],
            recentDocuments: recents,
            currentFingerprint: nil
        )
        #expect(unfiltered.map(\.id) == ["recent-fp_curr", "recent-fp_other"])
    }

    @Test("parsePageJumpQuery accepts exact grammar forms and rejects out-of-range, malformed, and non-ASCII digits")
    func parsePageJumpQueryGrammar() {
        let accepted: [(String, Int, Int)] = [
            ("1", 50, 0),
            ("42", 50, 41),
            ("  42  ", 50, 41),
            ("50", 50, 49),
            (":42", 50, 41),
            (": 42", 50, 41),
            ("  :   1 ", 50, 0),
            ("p42", 50, 41),
            ("p 42", 50, 41),
            ("P42", 50, 41),
            ("P   42", 50, 41),
            ("p.42", 50, 41),
            ("p. 42", 50, 41),
            ("P.42", 50, 41),
            ("P.   42", 50, 41),
            ("page42", 50, 41),
            ("page 42", 50, 41),
            ("PAGE 42", 50, 41),
            ("Page\t42", 50, 41)
        ]
        #expect(!accepted.isEmpty)
        for (query, pageCount, expectedIndex) in accepted {
            #expect(CommandPaletteEngine.parsePageJumpQuery(query, pageCount: pageCount) == expectedIndex)
        }

        let rejected: [(String, Int)] = [
            ("", 50),
            ("   ", 50),
            (":", 50),
            ("p", 50),
            ("p.", 50),
            ("page", 50),
            ("0", 50),
            (":0", 50),
            ("page 0", 50),
            ("-1", 50),
            ("+42", 50),
            ("42.5", 50),
            ("42a", 50),
            ("42 43", 50),
            ("pg 42", 50),
            ("pp 42", 50),
            ("p..42", 50),
            ("::42", 50),
            ("51", 50),                 // > pageCount
            ("1", 0),                   // pageCount == 0
            ("1", -5),                  // negative pageCount
            ("٤٢", 50),                 // Arabic-Indic digits
            ("４２", 50),               // Fullwidth digits
            ("४२", 50),                 // Devanagari digits
            ("99999999999999999999999999999", 50) // Int overflow
        ]
        #expect(!rejected.isEmpty)
        for (query, pageCount) in rejected {
            #expect(CommandPaletteEngine.parsePageJumpQuery(query, pageCount: pageCount) == nil)
        }
    }

    @Test("rank: validation, empty-query default ordering (actions + up to 5 recents), and bare/filtered prefixes (>, @, #, :)")
    func rankValidationEmptyDefaultAndPrefixes() throws {
        let actions = [
            CommandPaletteItem(id: "action.1", kind: .action, title: "Alpha Trim", payload: .action(.toggleMarginCrop)),
            CommandPaletteItem(id: "action.2", kind: .action, title: "Beta Find", payload: .action(.openSearch))
        ]
        let headings = [
            CommandPaletteItem(id: "heading-1", kind: .heading, title: "Alpha Heading", subtitle: "Page 2", payload: .jumpToOutline(pageIndex: 1, pointX: nil, pointY: nil)),
            CommandPaletteItem(id: "heading-2", kind: .heading, title: "Gamma Heading", subtitle: "Page 5", payload: .jumpToOutline(pageIndex: 4, pointX: nil, pointY: nil))
        ]
        let bookmarks = [
            CommandPaletteItem(id: "bookmark-1", kind: .bookmark, title: "Alpha Mark", subtitle: "Page 3", payload: .jumpToBookmark(bookmarkID: 1, pageIndex: 2, pointY: nil)),
            CommandPaletteItem(id: "bookmark-2", kind: .bookmark, title: "Delta Mark", subtitle: "Page 8", payload: .jumpToBookmark(bookmarkID: 2, pageIndex: 7, pointY: nil))
        ]
        let recents = (1...7).map { idx in
            CommandPaletteItem(
                id: "recent-fp\(idx)",
                kind: .recentDocument,
                title: "Recent Doc \(idx)",
                subtitle: "doc\(idx).pdf",
                payload: .openRecentDocument(fingerprint: "fp\(idx)", filePath: "/tmp/doc\(idx).pdf")
            )
        }
        let allItems = actions + headings + bookmarks + recents

        // Validation
        for badLimit in [0, -1, -10] {
            expectInvalidInput(field: "limit") {
                _ = try CommandPaletteEngine.rank(query: "", items: allItems, pageCount: 100, limit: badLimit)
            }
        }
        for badPageCount in [-1, -20] {
            expectInvalidInput(field: "pageCount") {
                _ = try CommandPaletteEngine.rank(query: "", items: allItems, pageCount: badPageCount)
            }
        }
        // pageCount == 0 is valid
        _ = try CommandPaletteEngine.rank(query: "", items: allItems, pageCount: 0)

        // Empty / whitespace query -> actions in input order followed by up to 5 recentDocuments in input order
        let emptyRanked = try CommandPaletteEngine.rank(query: "   \t ", items: allItems, pageCount: 100)
        #expect(emptyRanked.map(\.id) == [
            "action.1", "action.2",
            "recent-fp1", "recent-fp2", "recent-fp3", "recent-fp4", "recent-fp5"
        ])

        // Empty query respects limit cap
        let emptyLimited = try CommandPaletteEngine.rank(query: "", items: allItems, pageCount: 100, limit: 4)
        #expect(emptyLimited.map(\.id) == ["action.1", "action.2", "recent-fp1", "recent-fp2"])

        // Bare prefixes: ">", "@", "#" preserve input order of their respective kind
        let bareActions = try CommandPaletteEngine.rank(query: " > ", items: allItems, pageCount: 100)
        #expect(bareActions.map(\.id) == ["action.1", "action.2"])
        #expect(try CommandPaletteEngine.rank(query: ">", items: allItems, pageCount: 100, limit: 1).map(\.id) == ["action.1"])

        let bareHeadings = try CommandPaletteEngine.rank(query: "@", items: allItems, pageCount: 100)
        #expect(bareHeadings.map(\.id) == ["heading-1", "heading-2"])

        let bareBookmarks = try CommandPaletteEngine.rank(query: "#", items: allItems, pageCount: 100)
        #expect(bareBookmarks.map(\.id) == ["bookmark-1", "bookmark-2"])

        // Filtered prefixes restrict pool exclusively to their kind
        let filteredActions = try CommandPaletteEngine.rank(query: "> alpha", items: allItems, pageCount: 100)
        #expect(filteredActions.map(\.id) == ["action.1"])

        let filteredHeadings = try CommandPaletteEngine.rank(query: "@ alpha", items: allItems, pageCount: 100)
        #expect(filteredHeadings.map(\.id) == ["heading-1"])

        let filteredBookmarks = try CommandPaletteEngine.rank(query: "# alpha", items: allItems, pageCount: 100)
        #expect(filteredBookmarks.map(\.id) == ["bookmark-1"])

        // ":" prefix: page jump only
        let colonValid = try CommandPaletteEngine.rank(query: ": 42", items: allItems, pageCount: 100)
        #expect(colonValid == [
            CommandPaletteItem(
                id: "page-42",
                kind: .pageJump,
                title: "Go to Page 42",
                subtitle: "of 100",
                shortcutHint: nil,
                keywords: ["page", "42"],
                payload: .jumpToPage(pageIndex: 41)
            )
        ])
        #expect(try CommandPaletteEngine.rank(query: ":", items: allItems, pageCount: 100).isEmpty)
        #expect(try CommandPaletteEngine.rank(query: ":101", items: allItems, pageCount: 100).isEmpty)
        #expect(try CommandPaletteEngine.rank(query: ":alpha", items: allItems, pageCount: 100).isEmpty)
        #expect(try CommandPaletteEngine.rank(query: ":0", items: allItems, pageCount: 100).isEmpty)
    }

    @Test("rank: acronym 'tm' -> 'Trim Margins', page 42 synthesis vs out-of-range, fuzzy hierarchy, and deterministic tie-breaking")
    func rankFuzzyAcronymPageSynthesisAndTieBreaking() throws {
        // 1. Acronym "tm" ranks "Trim Margins" #1 among canonical actions
        let canonicalActions = CommandPaletteEngine.defaultActionItems()
        let tmRanked = try CommandPaletteEngine.rank(query: "tm", items: canonicalActions, pageCount: 50)
        #expect(tmRanked.first?.id == "action.toggle_margin_crop")
        #expect(tmRanked.first?.title == "Trim Margins")

        // 2. Unprefixed "page 42" / "42" synthesizes #1 pageJump when <= pageCount, omits when > pageCount
        let heading42 = CommandPaletteItem(
            id: "heading-42",
            kind: .heading,
            title: "Page 42",
            subtitle: "Page 10",
            payload: .jumpToOutline(pageIndex: 9, pointX: nil, pointY: nil)
        )
        let expectedPage42 = CommandPaletteItem(
            id: "page-42",
            kind: .pageJump,
            title: "Go to Page 42",
            subtitle: "of 50",
            shortcutHint: nil,
            keywords: ["page", "42"],
            payload: .jumpToPage(pageIndex: 41)
        )
        let inRange = try CommandPaletteEngine.rank(query: "page 42", items: [heading42], pageCount: 50)
        #expect(inRange == [expectedPage42, heading42])

        let bare42 = try CommandPaletteEngine.rank(query: "42", items: [heading42], pageCount: 50)
        #expect(bare42 == [expectedPage42, heading42])

        let p42Limited = try CommandPaletteEngine.rank(query: "p42", items: [heading42], pageCount: 50, limit: 1)
        #expect(p42Limited == [expectedPage42])

        let outOfRange = try CommandPaletteEngine.rank(query: "page 42", items: [heading42], pageCount: 20)
        #expect(outOfRange == [heading42])

        // 3. Fuzzy precedence: exact > prefix > word-boundary acronym > contiguous substring > ordered subsequence
        let tierItems = [
            CommandPaletteItem(id: "subseq", kind: .action, title: "xaxbx", payload: .action(.zoomIn)),
            CommandPaletteItem(id: "substr", kind: .action, title: "zzabzz", payload: .action(.zoomOut)),
            CommandPaletteItem(id: "acronym", kind: .action, title: "Alpha Beta", payload: .action(.openFile)),
            CommandPaletteItem(id: "prefix", kind: .action, title: "abracadabra", payload: .action(.openSearch)),
            CommandPaletteItem(id: "exact", kind: .action, title: "ab", payload: .action(.openSettings))
        ]
        let tierRanked = try CommandPaletteEngine.rank(query: "ab", items: tierItems, pageCount: 10)
        #expect(tierRanked.map(\.id) == ["exact", "prefix", "acronym", "substr", "subseq"])

        // 4. Matching against subtitle and keywords
        let metadataItems = [
            CommandPaletteItem(
                id: "kw-match",
                kind: .action,
                title: "Layout Option",
                subtitle: "View",
                keywords: ["cropside"],
                payload: .action(.toggleMarginCrop)
            ),
            CommandPaletteItem(
                id: "sub-match",
                kind: .recentDocument,
                title: "Untitled",
                subtitle: "cropside_manual.pdf",
                payload: .openRecentDocument(fingerprint: "fp_x", filePath: "/tmp/cropside_manual.pdf")
            )
        ]
        let metaRanked = try CommandPaletteEngine.rank(query: "cropside", items: metadataItems, pageCount: 10)
        #expect(metaRanked.count == 2)
        #expect(Set(metaRanked.map(\.id)) == ["kw-match", "sub-match"])

        // 5. Deterministic tie-breaking: (score DESC, kind ASC, title ASC, id ASC)
        let tieItems = [
            CommandPaletteItem(id: "recent-1", kind: .recentDocument, title: "Focus", payload: .openRecentDocument(fingerprint: "f1", filePath: "/a.pdf")),
            CommandPaletteItem(id: "bm-1", kind: .bookmark, title: "Focus", payload: .jumpToBookmark(bookmarkID: 1, pageIndex: 0, pointY: nil)),
            CommandPaletteItem(id: "head-1", kind: .heading, title: "Focus", payload: .jumpToOutline(pageIndex: 0, pointX: nil, pointY: nil)),
            CommandPaletteItem(id: "act-b", kind: .action, title: "Focus", payload: .action(.zoomIn)),
            CommandPaletteItem(id: "act-a", kind: .action, title: "Focus", payload: .action(.zoomOut))
        ]
        let tieRanked = try CommandPaletteEngine.rank(query: "focus", items: tieItems, pageCount: 10)
        #expect(tieRanked.map(\.id) == ["act-a", "act-b", "head-1", "bm-1", "recent-1"])

        // Title ASC tie-break among equal score, equal length & equal kind
        let titleTieItems = [
            CommandPaletteItem(id: "id-1", kind: .action, title: "Zoom Beta", payload: .action(.zoomOut)),
            CommandPaletteItem(id: "id-2", kind: .action, title: "Zoom Alfa", payload: .action(.zoomIn))
        ]
        let titleTieRanked = try CommandPaletteEngine.rank(query: "zoom", items: titleTieItems, pageCount: 10)
        #expect(titleTieRanked.map(\.title) == ["Zoom Alfa", "Zoom Beta"])

        // Unmatched query returns empty
        #expect(try CommandPaletteEngine.rank(query: "zzzz_nonexistent", items: canonicalActions, pageCount: 10).isEmpty)
    }
}
