import Foundation

public enum CommandPaletteEngine {
    public static let defaultLimit: Int = 50

    public static func defaultActionItems(
        preferences: AppPreferences = AppPreferences()
    ) -> [CommandPaletteItem] {
        let effective = ShortcutAction.effectiveBindings(overrides: preferences.customKeybindings)
        let cycleThemeHint: String? =
            preferences.singleKeyShortcutsEnabled ? effective[.cycleTheme] : nil

        return CommandPaletteActionID.allCases.map { actionID in
            let meta = actionMetadata(for: actionID, cycleThemeHint: cycleThemeHint)
            return CommandPaletteItem(
                id: "action.\(actionID.rawValue)",
                kind: .action,
                title: meta.title,
                subtitle: nil,
                shortcutHint: meta.shortcutHint,
                keywords: meta.keywords,
                payload: .action(actionID)
            )
        }
    }

    public static func buildItems(
        actions: [CommandPaletteItem],
        outlineItems: [OutlineItem],
        bookmarks: [BookmarkRecord],
        recentDocuments: [RecentDocumentSummary],
        currentFingerprint: String? = nil
    ) -> [CommandPaletteItem] {
        var result: [CommandPaletteItem] = []
        result.reserveCapacity(
            actions.count + outlineItems.count + bookmarks.count + recentDocuments.count
        )

        result.append(contentsOf: actions)

        for item in outlineItems {
            result.append(
                CommandPaletteItem(
                    id: "heading-\(item.id)",
                    kind: .heading,
                    title: item.title,
                    subtitle: "Page \(item.pageIndex + 1)",
                    shortcutHint: nil,
                    keywords: [],
                    payload: .jumpToOutline(
                        pageIndex: item.pageIndex,
                        pointX: item.pointX,
                        pointY: item.pointY
                    )
                )
            )
        }

        for record in bookmarks {
            result.append(
                CommandPaletteItem(
                    id: "bookmark-\(record.id)",
                    kind: .bookmark,
                    title: record.label,
                    subtitle: "Page \(record.pageIndex + 1)",
                    shortcutHint: nil,
                    keywords: [],
                    payload: .jumpToBookmark(
                        bookmarkID: record.id,
                        pageIndex: record.pageIndex,
                        pointY: record.pointY
                    )
                )
            )
        }

        for summary in recentDocuments {
            if let currentFingerprint, summary.document.fingerprint == currentFingerprint {
                continue
            }
            let fileName = URL(fileURLWithPath: summary.document.lastPath).lastPathComponent
            result.append(
                CommandPaletteItem(
                    id: "recent-\(summary.document.fingerprint)",
                    kind: .recentDocument,
                    title: summary.document.title,
                    subtitle: fileName,
                    shortcutHint: nil,
                    keywords: [],
                    payload: .openRecentDocument(
                        fingerprint: summary.document.fingerprint,
                        filePath: summary.document.lastPath
                    )
                )
            )
        }

        return result
    }

    public static func parsePageJumpQuery(_ query: String, pageCount: Int) -> Int? {
        guard pageCount >= 1 else { return nil }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var scalars = trimmed.unicodeScalars[...]
        guard let first = scalars.first else { return nil }

        if first == ":" {
            scalars.removeFirst()
            while let s = scalars.first, s.properties.isWhitespace {
                scalars.removeFirst()
            }
        } else if first == "p" || first == "P" {
            if String(scalars.prefix(4)).lowercased() == "page" {
                scalars.removeFirst(4)
            } else {
                scalars.removeFirst()
                if scalars.first == "." {
                    scalars.removeFirst()
                }
            }
            while let s = scalars.first, s.properties.isWhitespace {
                scalars.removeFirst()
            }
        }

        guard !scalars.isEmpty else { return nil }
        for scalar in scalars {
            guard scalar.value >= 0x30 && scalar.value <= 0x39 else {
                return nil
            }
        }

        guard let parsedNumber = Int(String(scalars)),
              parsedNumber >= 1,
              parsedNumber <= pageCount
        else {
            return nil
        }

        return parsedNumber - 1
    }

    public static func rank(
        query: String,
        items: [CommandPaletteItem],
        pageCount: Int,
        limit: Int = defaultLimit
    ) throws -> [CommandPaletteItem] {
        guard limit >= 1 else {
            throw SkraError.invalidInput(
                field: "limit",
                reason: "limit must be at least 1"
            )
        }
        guard pageCount >= 0 else {
            throw SkraError.invalidInput(
                field: "pageCount",
                reason: "pageCount must be non-negative"
            )
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            let actionItems = items.filter { $0.kind == .action }
            let recentItems = items.filter { $0.kind == .recentDocument }.prefix(5)
            return Array((actionItems + recentItems).prefix(limit))
        }

        if trimmed.hasPrefix(">") {
            let pool = items.filter { $0.kind == .action }
            let remainder = String(trimmed.dropFirst())
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if remainder.isEmpty {
                return Array(pool.prefix(limit))
            }
            return fuzzyRank(query: remainder, pool: pool, limit: limit)
        }

        if trimmed.hasPrefix("@") {
            let pool = items.filter { $0.kind == .heading }
            let remainder = String(trimmed.dropFirst())
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if remainder.isEmpty {
                return Array(pool.prefix(limit))
            }
            return fuzzyRank(query: remainder, pool: pool, limit: limit)
        }

        if trimmed.hasPrefix("#") {
            let pool = items.filter { $0.kind == .bookmark }
            let remainder = String(trimmed.dropFirst())
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if remainder.isEmpty {
                return Array(pool.prefix(limit))
            }
            return fuzzyRank(query: remainder, pool: pool, limit: limit)
        }

        if trimmed.hasPrefix(":") {
            if let pageIndex = parsePageJumpQuery(trimmed, pageCount: pageCount) {
                return [makePageJumpItem(pageIndex: pageIndex, pageCount: pageCount)]
            }
            return []
        }

        if let pageIndex = parsePageJumpQuery(trimmed, pageCount: pageCount) {
            let pageItem = makePageJumpItem(pageIndex: pageIndex, pageCount: pageCount)
            if limit == 1 {
                return [pageItem]
            }
            let remainingPool = items.filter { $0.id != pageItem.id }
            var ranked = [pageItem]
            ranked.append(
                contentsOf: fuzzyRank(query: trimmed, pool: remainingPool, limit: limit - 1)
            )
            return ranked
        }

        return fuzzyRank(query: trimmed, pool: items, limit: limit)
    }

    private static func makePageJumpItem(pageIndex: Int, pageCount: Int) -> CommandPaletteItem {
        let pageNumber = pageIndex + 1
        return CommandPaletteItem(
            id: "page-\(pageNumber)",
            kind: .pageJump,
            title: "Go to Page \(pageNumber)",
            subtitle: "of \(pageCount)",
            shortcutHint: nil,
            keywords: ["page", "\(pageNumber)"],
            payload: .jumpToPage(pageIndex: pageIndex)
        )
    }

    private static func fuzzyRank(
        query: String,
        pool: [CommandPaletteItem],
        limit: Int
    ) -> [CommandPaletteItem] {
        let normalizedQuery = query.lowercased()
        guard !normalizedQuery.isEmpty else {
            return Array(pool.prefix(limit))
        }

        var scored: [(item: CommandPaletteItem, score: Int)] = []
        scored.reserveCapacity(pool.count)
        for item in pool {
            if let score = bestScore(for: normalizedQuery, item: item) {
                scored.append((item, score))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.item.kind != rhs.item.kind {
                return lhs.item.kind < rhs.item.kind
            }
            if lhs.item.title != rhs.item.title {
                return lhs.item.title < rhs.item.title
            }
            return lhs.item.id < rhs.item.id
        }

        return Array(scored.prefix(limit).map(\.item))
    }

    private static func bestScore(for normalizedQuery: String, item: CommandPaletteItem) -> Int? {
        var best: Int? = nil
        if let titleScore = scoreText(query: normalizedQuery, text: item.title) {
            best = titleScore * 10
        }
        if let subtitle = item.subtitle,
           let subtitleScore = scoreText(query: normalizedQuery, text: subtitle)
        {
            let weighted = subtitleScore * 7
            best = max(best ?? Int.min, weighted)
        }
        for keyword in item.keywords {
            if let keywordScore = scoreText(query: normalizedQuery, text: keyword) {
                let weighted = keywordScore * 4
                best = max(best ?? Int.min, weighted)
            }
        }
        return best
    }

    private static func scoreText(query: String, text: String) -> Int? {
        let candidate = text.lowercased()
        guard !candidate.isEmpty else { return nil }

        // 1. Exact match
        if candidate == query {
            return 50_000
        }

        // 2. Prefix match
        if candidate.hasPrefix(query) {
            return 40_000
        }

        // 3. Word-boundary acronym match
        if query.count >= 2 && !query.contains(where: \.isWhitespace) {
            let words = candidate.split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            if words.count >= 2 {
                let initials = String(words.compactMap(\.first))
                if initials == query {
                    return 35_000
                }
                if initials.hasPrefix(query) {
                    return 33_000
                }
                if initials.contains(query) {
                    return 31_500
                }
                if isSubsequence(query, in: initials) {
                    return 30_500
                }
            }
        }

        // 4. Contiguous substring match
        if let firstRange = candidate.range(of: query) {
            var searchStart = firstRange.lowerBound
            var atWordBoundary = false
            while let range = candidate.range(of: query, range: searchStart..<candidate.endIndex) {
                if range.lowerBound == candidate.startIndex {
                    atWordBoundary = true
                    break
                }
                let prevIndex = candidate.index(before: range.lowerBound)
                let prevChar = candidate[prevIndex]
                if !(prevChar.isLetter || prevChar.isNumber) {
                    atWordBoundary = true
                    break
                }
                searchStart = candidate.index(after: range.lowerBound)
            }
            return atWordBoundary ? 22_000 : 20_000
        }

        // 5. Ordered subsequence match
        if isSubsequence(query, in: candidate) {
            return 10_000
        }

        return nil
    }

    private static func isSubsequence(_ needle: String, in haystack: String) -> Bool {
        var needleIndex = needle.startIndex
        for char in haystack {
            if char == needle[needleIndex] {
                needleIndex = needle.index(after: needleIndex)
                if needleIndex == needle.endIndex {
                    return true
                }
            }
        }
        return needleIndex == needle.endIndex
    }

    private static func actionMetadata(
        for actionID: CommandPaletteActionID,
        cycleThemeHint: String?
    ) -> (title: String, shortcutHint: String?, keywords: [String]) {
        switch actionID {
        case .themeLight:
            return ("Theme: Light", nil, ["color", "appearance"])
        case .themeDark:
            return ("Theme: Dark", nil, ["color", "appearance", "night"])
        case .themeSepia:
            return ("Theme: Sepia", nil, ["color", "appearance", "warm"])
        case .themeSoftPaper:
            return ("Theme: Soft Paper", nil, ["color", "appearance", "paper"])
        case .themeUseDefault:
            return ("Theme: Use App Default", nil, ["color", "appearance", "reset"])
        case .cycleTheme:
            return ("Cycle Color Theme", cycleThemeHint, ["appearance", "next"])
        case .modeContinuous:
            return ("Layout: Continuous Scroll", "⌘1", ["display", "scroll"])
        case .modeSingle:
            return ("Layout: Single Page", "⌘2", ["display", "page"])
        case .modeBook:
            return ("Layout: Book Mode", "⌘3", ["display", "spread"])
        case .toggleFirstPageIsCover:
            return ("Toggle First Page Is Cover", nil, ["book", "cover", "spread"])
        case .toggleMarginCrop:
            return ("Trim Margins", "⇧⌘M", ["crop", "margins", "whitespace"])
        case .togglePreservePhotos:
            return ("Toggle Preserve Photos", nil, ["images", "pictures"])
        case .toggleSidebar:
            return ("Toggle Sidebar", "⌥⌘S", ["panel", "drawer"])
        case .showSidebarContents:
            return ("Sidebar: Table of Contents", nil, ["toc", "outline", "chapters"])
        case .showSidebarThumbnails:
            return ("Sidebar: Page Thumbnails", nil, ["preview", "pages"])
        case .showSidebarBookmarks:
            return ("Sidebar: Bookmarks", "⌥⌘B", ["saved"])
        case .showSidebarAnnotations:
            return ("Sidebar: Annotations", nil, ["notes", "highlights"])
        case .toggleBookmark:
            return ("Toggle Bookmark", "⌘D", ["save", "mark"])
        case .openSearch:
            return ("Find in Document", "⌘F", ["search", "regex"])
        case .navigateBack:
            return ("Navigate Back", "⌘[", ["history", "previous"])
        case .navigateForward:
            return ("Navigate Forward", "⌘]", ["history", "next"])
        case .toggleFullscreen:
            return ("Toggle Distraction-Free Fullscreen", "⌃⌘F", ["zen", "fullscreen"])
        case .zoomIn:
            return ("Zoom In", "⌘=", ["magnify", "larger"])
        case .zoomOut:
            return ("Zoom Out", "⌘-", ["shrink", "smaller"])
        case .zoomActualSize:
            return ("Actual Size", "⌘0", ["100%", "reset"])
        case .zoomToFit:
            return ("Zoom to Fit", "⌘9", ["auto", "fit"])
        case .highlightSelection:
            return ("Highlight Selection", "⌃⌘H", ["annotate", "mark"])
        case .addNote:
            return ("Add Note…", "⌃⌘N", ["annotate", "comment", "sticky"])
        case .snipRegion:
            return ("Snip Diagram…", "⌃⌘S", ["annotate", "image", "crop", "copy"])
        case .placeSignature:
            return ("Place Signature…", nil, ["sign", "annotate"])
        case .drawSignature:
            return ("Draw New Signature…", nil, ["sign", "change", "annotate"])
        case .exportNotes:
            return ("Export Notes…", "⌃⌘E", ["markdown", "annotate", "highlights"])
        case .splitSideBySide:
            return ("Split View Side by Side", "⌃⌘\\", ["two", "pane", "reference"])
        case .splitStacked:
            return ("Split View Stacked", "⌥⌘\\", ["two", "pane", "reference"])
        case .pinRegion:
            return ("Pin Region…", "⌃⌘P", ["figure", "table", "reference", "pane"])
        case .closeSplit:
            return ("Close Split View", nil, ["pane", "unpin"])
        case .recognizePage:
            return ("Recognize Text on This Page", nil, ["ocr", "scan", "searchable"])
        case .recognizeDocument:
            return ("Recognize Text in Document", nil, ["ocr", "scan", "searchable", "stop"])
        case .organizePages:
            return ("Organize Pages…", "⌃⌘O", ["reorder", "rotate", "delete", "merge", "extract", "insert"])
        case .compressScreen:
            return ("Save Compressed Copy: Screen…", nil, ["smaller", "size", "reduce", "export"])
        case .compressBalanced:
            return ("Save Compressed Copy: Balanced…", nil, ["smaller", "size", "reduce", "export"])
        case .compressPrint:
            return ("Save Compressed Copy: Print…", nil, ["smaller", "size", "reduce", "export"])
        case .openLibrary:
            return ("Library…", "⇧⌘L", ["folders", "shelf", "search all", "tags"])
        case .printDocument:
            return ("Print…", "⌘P", ["paper", "printer"])
        case .saveDocument:
            return ("Save Document", "⌘S", ["write"])
        case .openFile:
            return ("Open PDF…", "⌘O", ["browse", "document"])
        case .openContinueReading:
            return ("Continue Reading", "⇧⌘O", ["recent", "library"])
        case .openSettings:
            return ("Settings…", "⌘,", ["preferences", "shortcuts", "keybindings"])
        }
    }
}
