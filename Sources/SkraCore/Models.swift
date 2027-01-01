import Foundation

public enum SkraError: Error, LocalizedError, Equatable, Sendable {
    case fileNotFound(path: String)
    case fileUnreadable(path: String, reason: String)
    case invalidPDF(path: String)
    case databaseFailure(code: Int32, message: String)
    case invalidInput(field: String, reason: String)
    case saveFailed(path: String, reason: String)
    case renderFailed(reason: String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "File not found at path: \(path)"
        case .fileUnreadable(let path, let reason):
            return "Could not read file at path \(path): \(reason)"
        case .invalidPDF(let path):
            return "Invalid PDF document at path: \(path)"
        case .databaseFailure(let code, let message):
            return "SQLite database failure (\(code)): \(message)"
        case .invalidInput(let field, let reason):
            return "Invalid input for \(field): \(reason)"
        case .saveFailed(let path, let reason):
            return "Failed to save PDF to \(path): \(reason)"
        case .renderFailed(let reason):
            return "Rendering failed: \(reason)"
        }
    }
}

public enum DisplayMode: String, Codable, CaseIterable, Equatable, Sendable {
    case continuous = "continuous"
    case single = "single"
    case book = "book"
}

public enum ColorTheme: String, Codable, CaseIterable, Equatable, Sendable {
    case light = "light"
    case dark = "dark"
    case sepia = "sepia"
    case softPaper = "soft_paper"
}

public struct RGBAColor: Codable, Equatable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double
    public let a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }
}

public struct DocumentRecord: Codable, Equatable, Sendable {
    public let fingerprint: String
    public let lastPath: String
    public let title: String
    public let pageCount: Int
    public let lastOpenedAt: Int64

    public init(
        fingerprint: String,
        lastPath: String,
        title: String,
        pageCount: Int,
        lastOpenedAt: Int64
    ) {
        self.fingerprint = fingerprint
        self.lastPath = lastPath
        self.title = title
        self.pageCount = pageCount
        self.lastOpenedAt = lastOpenedAt
    }
}

public struct ReadingState: Codable, Equatable, Sendable {
    public let fingerprint: String
    public var pageIndex: Int
    public var pointX: Double
    public var pointY: Double
    public var scaleFactor: Double
    public var autoScales: Bool
    public var displayMode: DisplayMode
    public var firstPageIsCover: Bool
    public var marginCropEnabled: Bool
    public var preservePhotos: Bool
    public var themeOverride: ColorTheme?
    public var darkPageOverride: Bool?

    public init(
        fingerprint: String,
        pageIndex: Int = 0,
        pointX: Double = 0,
        pointY: Double = 0,
        scaleFactor: Double = 1.0,
        autoScales: Bool = true,
        displayMode: DisplayMode = .continuous,
        firstPageIsCover: Bool = true,
        marginCropEnabled: Bool = false,
        preservePhotos: Bool = true,
        themeOverride: ColorTheme? = nil,
        darkPageOverride: Bool? = nil
    ) {
        self.fingerprint = fingerprint
        self.pageIndex = pageIndex
        self.pointX = pointX
        self.pointY = pointY
        self.scaleFactor = scaleFactor
        self.autoScales = autoScales
        self.displayMode = displayMode
        self.firstPageIsCover = firstPageIsCover
        self.marginCropEnabled = marginCropEnabled
        self.preservePhotos = preservePhotos
        self.themeOverride = themeOverride
        self.darkPageOverride = darkPageOverride
    }
}

public struct RecentDocumentSummary: Equatable, Sendable {
    public let document: DocumentRecord
    public let readingState: ReadingState?

    public init(document: DocumentRecord, readingState: ReadingState?) {
        self.document = document
        self.readingState = readingState
    }

    public var progressFraction: Double {
        if document.pageCount <= 1 {
            return 1.0
        }
        let pageIndex = readingState?.pageIndex ?? 0
        let raw = Double(pageIndex + 1) / Double(document.pageCount)
        return min(1.0, max(0.0, raw))
    }
}

public struct OpenTabEntry: Codable, Equatable, Sendable {
    public let windowGroup: Int
    public let tabOrder: Int
    public let fingerprint: String
    public let filePath: String

    public init(windowGroup: Int, tabOrder: Int, fingerprint: String, filePath: String) {
        self.windowGroup = windowGroup
        self.tabOrder = tabOrder
        self.fingerprint = fingerprint
        self.filePath = filePath
    }
}

public enum ShortcutAction: String, Codable, CaseIterable, Hashable, Equatable, Sendable {
    case scrollDown = "scroll_down"
    case scrollUp = "scroll_up"
    case previousPage = "previous_page"
    case nextPage = "next_page"
    case search = "search"
    case goToPage = "go_to_page"
    case toggleBookmark = "toggle_bookmark"
    case setJumpMarkPrefix = "set_jump_mark_prefix"
    case gotoJumpMarkPrefix = "goto_jump_mark_prefix"
    case cycleTheme = "cycle_theme"
    case toggleDistractionFree = "toggle_distraction_free"

    public var defaultKey: String {
        switch self {
        case .scrollDown: return "j"
        case .scrollUp: return "k"
        case .previousPage: return "h"
        case .nextPage: return "l"
        case .search: return "/"
        case .goToPage: return "g"
        case .toggleBookmark: return "b"
        case .setJumpMarkPrefix: return "m"
        case .gotoJumpMarkPrefix: return "'"
        case .cycleTheme: return "t"
        case .toggleDistractionFree: return "z"
        }
    }

    /// Returns `true` iff `key` is a single printable non-whitespace ASCII scalar (`0x21...0x7E`).
    public static func isValidBindingKey(_ key: String) -> Bool {
        key.unicodeScalars.count == 1
            && key.unicodeScalars.first.map { $0.value >= 0x21 && $0.value <= 0x7E } == true
    }

    /// Validates custom overrides merged with defaults.
    /// Each override must be a single printable non-whitespace ASCII scalar (0x21...0x7E),
    /// and no two distinct actions may resolve to the same effective key.
    public static func validateBindings(_ overrides: [ShortcutAction: String]) throws {
        for action in Self.allCases {
            guard let key = overrides[action] else { continue }
            guard isValidBindingKey(key) else {
                throw SkraError.invalidInput(
                    field: "customKeybindings",
                    reason: "Keybinding for \(action.rawValue) must be a single printable non-whitespace ASCII character"
                )
            }
        }

        var seenKeys: [String: ShortcutAction] = [:]
        seenKeys.reserveCapacity(Self.allCases.count)
        for action in Self.allCases {
            let effectiveKey = overrides[action] ?? action.defaultKey
            if let existing = seenKeys[effectiveKey] {
                throw SkraError.invalidInput(
                    field: "customKeybindings",
                    reason: "Duplicate key '\(effectiveKey)' bound to both \(existing.rawValue) and \(action.rawValue)"
                )
            }
            seenKeys[effectiveKey] = action
        }
    }

    /// Returns the full merged map `[ShortcutAction: String]` for all actions.
    /// Falls back to unmodified defaults if `overrides` fails validation.
    public static func effectiveBindings(overrides: [ShortcutAction: String]) -> [ShortcutAction: String] {
        guard (try? validateBindings(overrides)) != nil else {
            return Dictionary(uniqueKeysWithValues: Self.allCases.map { ($0, $0.defaultKey) })
        }
        return Dictionary(uniqueKeysWithValues: Self.allCases.map { ($0, overrides[$0] ?? $0.defaultKey) })
    }
}

public struct AppPreferences: Codable, Equatable, Sendable {
    public var defaultTheme: ColorTheme
    public var defaultDisplayMode: DisplayMode
    public var showProgressBar: Bool
    public var wordsPerMinute: Int
    public var singleKeyShortcutsEnabled: Bool
    public var customKeybindings: [ShortcutAction: String]

    public init(
        defaultTheme: ColorTheme = .light,
        defaultDisplayMode: DisplayMode = .continuous,
        showProgressBar: Bool = true,
        wordsPerMinute: Int = 220,
        singleKeyShortcutsEnabled: Bool = true,
        customKeybindings: [ShortcutAction: String] = [:]
    ) {
        self.defaultTheme = defaultTheme
        self.defaultDisplayMode = defaultDisplayMode
        self.showProgressBar = showProgressBar
        self.wordsPerMinute = wordsPerMinute
        self.singleKeyShortcutsEnabled = singleKeyShortcutsEnabled
        self.customKeybindings = customKeybindings
    }
}

public struct BookmarkRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: Int64
    public let fingerprint: String
    public let pageIndex: Int
    public let pointY: Double?
    public let label: String
    public let createdAt: Int64

    public init(
        id: Int64,
        fingerprint: String,
        pageIndex: Int,
        pointY: Double? = nil,
        label: String,
        createdAt: Int64
    ) {
        self.id = id
        self.fingerprint = fingerprint
        self.pageIndex = pageIndex
        self.pointY = pointY
        self.label = label
        self.createdAt = createdAt
    }
}

public struct JumpMarkRecord: Codable, Equatable, Sendable {
    public let fingerprint: String
    public let markKey: String
    public let pageIndex: Int
    public let pointX: Double
    public let pointY: Double
    public let updatedAt: Int64

    public init(
        fingerprint: String,
        markKey: String,
        pageIndex: Int,
        pointX: Double,
        pointY: Double,
        updatedAt: Int64
    ) {
        self.fingerprint = fingerprint
        self.markKey = markKey
        self.pageIndex = pageIndex
        self.pointX = pointX
        self.pointY = pointY
        self.updatedAt = updatedAt
    }
}

public struct NavigationLocation: Codable, Equatable, Sendable {
    public let pageIndex: Int
    public let pointX: Double
    public let pointY: Double

    public init(pageIndex: Int, pointX: Double, pointY: Double) {
        self.pageIndex = pageIndex
        self.pointX = pointX
        self.pointY = pointY
    }
}

public struct OutlineItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let pageIndex: Int
    public let pointX: Double?
    public let pointY: Double?
    public let depth: Int
    public let preOrderIndex: Int

    public init(
        id: String,
        title: String,
        pageIndex: Int,
        pointX: Double? = nil,
        pointY: Double? = nil,
        depth: Int,
        preOrderIndex: Int
    ) {
        self.id = id
        self.title = title
        self.pageIndex = pageIndex
        self.pointX = pointX
        self.pointY = pointY
        self.depth = depth
        self.preOrderIndex = preOrderIndex
    }
}

public struct SearchQuery: Equatable, Sendable {
    public let pattern: String
    public let isRegex: Bool
    public let isCaseSensitive: Bool

    public init(
        pattern: String,
        isRegex: Bool = false,
        isCaseSensitive: Bool = false
    ) {
        self.pattern = pattern
        self.isRegex = isRegex
        self.isCaseSensitive = isCaseSensitive
    }
}

public struct SearchMatch: Equatable, Identifiable, Sendable {
    public let id: Int
    public let pageIndex: Int
    public let rangeUTF16: NSRange
    public let matchedText: String
    public let contextSnippet: String
    public let matchRangeInSnippet: NSRange

    public init(
        id: Int,
        pageIndex: Int,
        rangeUTF16: NSRange,
        matchedText: String,
        contextSnippet: String,
        matchRangeInSnippet: NSRange
    ) {
        self.id = id
        self.pageIndex = pageIndex
        self.rangeUTF16 = rangeUTF16
        self.matchedText = matchedText
        self.contextSnippet = contextSnippet
        self.matchRangeInSnippet = matchRangeInSnippet
    }
}

public struct SearchResult: Equatable, Sendable {
    public let matches: [SearchMatch]
    public let isTruncated: Bool
    public let wasCancelled: Bool

    public init(
        matches: [SearchMatch],
        isTruncated: Bool = false,
        wasCancelled: Bool = false
    ) {
        self.matches = matches
        self.isTruncated = isTruncated
        self.wasCancelled = wasCancelled
    }
}

public enum CommandPaletteActionID: String, Codable, CaseIterable, Equatable, Sendable {
    case themeLight = "theme_light"
    case themeDark = "theme_dark"
    case themeSepia = "theme_sepia"
    case themeSoftPaper = "theme_soft_paper"
    case themeUseDefault = "theme_use_default"
    case cycleTheme = "cycle_theme"
    case modeContinuous = "mode_continuous"
    case modeSingle = "mode_single"
    case modeBook = "mode_book"
    case toggleFirstPageIsCover = "toggle_first_page_is_cover"
    case toggleMarginCrop = "toggle_margin_crop"
    case togglePreservePhotos = "toggle_preserve_photos"
    case toggleSidebar = "toggle_sidebar"
    case showSidebarContents = "show_sidebar_contents"
    case showSidebarThumbnails = "show_sidebar_thumbnails"
    case showSidebarBookmarks = "show_sidebar_bookmarks"
    case showSidebarAnnotations = "show_sidebar_annotations"
    case toggleBookmark = "toggle_bookmark"
    case openSearch = "open_search"
    case navigateBack = "navigate_back"
    case navigateForward = "navigate_forward"
    case toggleFullscreen = "toggle_fullscreen"
    case zoomIn = "zoom_in"
    case zoomOut = "zoom_out"
    case zoomActualSize = "zoom_actual_size"
    case zoomToFit = "zoom_to_fit"
    case highlightSelection = "highlight_selection"
    case addNote = "add_note"
    case snipRegion = "snip_region"
    case placeSignature = "place_signature"
    case drawSignature = "draw_signature"
    case exportNotes = "export_notes"
    case splitSideBySide = "split_side_by_side"
    case splitStacked = "split_stacked"
    case pinRegion = "pin_region"
    case closeSplit = "close_split"
    case recognizePage = "recognize_page"
    case recognizeDocument = "recognize_document"
    case organizePages = "organize_pages"
    case compressScreen = "compress_screen"
    case compressBalanced = "compress_balanced"
    case compressPrint = "compress_print"
    case openLibrary = "open_library"
    case saveDocument = "save_document"
    case printDocument = "print_document"
    case openFile = "open_file"
    case openContinueReading = "open_continue_reading"
    case openSettings = "open_settings"
}

public enum CommandPaletteItemKind: Int, Codable, CaseIterable, Comparable, Equatable, Sendable {
    case pageJump = 0
    case action = 1
    case heading = 2
    case bookmark = 3
    case recentDocument = 4

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum CommandPalettePayload: Equatable, Sendable {
    case jumpToPage(pageIndex: Int)
    case action(CommandPaletteActionID)
    case jumpToOutline(pageIndex: Int, pointX: Double?, pointY: Double?)
    case jumpToBookmark(bookmarkID: Int64, pageIndex: Int, pointY: Double?)
    case openRecentDocument(fingerprint: String, filePath: String)
}

public struct CommandPaletteItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let kind: CommandPaletteItemKind
    public let title: String
    public let subtitle: String?
    public let shortcutHint: String?
    public let keywords: [String]
    public let payload: CommandPalettePayload

    public init(
        id: String,
        kind: CommandPaletteItemKind,
        title: String,
        subtitle: String? = nil,
        shortcutHint: String? = nil,
        keywords: [String] = [],
        payload: CommandPalettePayload
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.shortcutHint = shortcutHint
        self.keywords = keywords
        self.payload = payload
    }
}
