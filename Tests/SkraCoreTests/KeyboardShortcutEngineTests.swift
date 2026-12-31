import Foundation
import SkraCore
import Testing

@Suite("KeyboardShortcutEngine & ShortcutAction Tests")
struct KeyboardShortcutEngineTests {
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

    @Test("All 11 ShortcutAction defaults match spec and dispatch expected outcomes")
    func all11DefaultsDispatch() {
        #expect(ShortcutAction.allCases.count == 11)

        let expectedDefaults: [(ShortcutAction, String)] = [
            (.scrollDown, "j"),
            (.scrollUp, "k"),
            (.previousPage, "h"),
            (.nextPage, "l"),
            (.search, "/"),
            (.goToPage, "g"),
            (.toggleBookmark, "b"),
            (.setJumpMarkPrefix, "m"),
            (.gotoJumpMarkPrefix, "'"),
            (.cycleTheme, "t"),
            (.toggleDistractionFree, "z")
        ]
        #expect(expectedDefaults.count == ShortcutAction.allCases.count)

        let prefs = AppPreferences()
        var engine = KeyboardShortcutEngine()
        #expect(engine.pendingPrefix == nil)

        for (action, key) in expectedDefaults {
            #expect(action.defaultKey == key)
            let outcome = engine.handleKey(
                characters: key,
                modifiers: [],
                isEditingText: false,
                preferences: prefs
            )
            switch action {
            case .setJumpMarkPrefix:
                #expect(outcome == .awaitingMarkKey(.setJumpMark))
                #expect(engine.pendingPrefix == .setJumpMark)
                engine.reset()
                #expect(engine.pendingPrefix == nil)
            case .gotoJumpMarkPrefix:
                #expect(outcome == .awaitingMarkKey(.gotoJumpMark))
                #expect(engine.pendingPrefix == .gotoJumpMark)
                engine.reset()
                #expect(engine.pendingPrefix == nil)
            default:
                #expect(outcome == .action(action))
                #expect(engine.pendingPrefix == nil)
            }
        }

        // Unmatched key returns .ignored
        #expect(engine.handleKey(characters: "x", modifiers: [], isEditingText: false, preferences: prefs) == .ignored)
        #expect(engine.handleKey(characters: "", modifiers: [], isEditingText: false, preferences: prefs) == .ignored)
    }

    @Test("Two-key sequences m+a..z and '+a..z dispatch marks, while Esc/digit/uppercase/punctuation cancel prefix")
    func twoKeyJumpMarksAndCancellation() {
        let prefs = AppPreferences()
        var engine = KeyboardShortcutEngine()

        // Exhaustively verify all 26 lowercase ASCII letters a...z for both m and '
        let alphabet = (UInt8(ascii: "a")...UInt8(ascii: "z")).map { String(UnicodeScalar($0)) }
        #expect(alphabet.count == 26)

        for letter in alphabet {
            #expect(engine.handleKey(characters: "m", modifiers: [], isEditingText: false, preferences: prefs) == .awaitingMarkKey(.setJumpMark))
            #expect(engine.pendingPrefix == .setJumpMark)
            #expect(engine.handleKey(characters: letter, modifiers: [], isEditingText: false, preferences: prefs) == .setJumpMark(key: letter))
            #expect(engine.pendingPrefix == nil)

            #expect(engine.handleKey(characters: "'", modifiers: [], isEditingText: false, preferences: prefs) == .awaitingMarkKey(.gotoJumpMark))
            #expect(engine.pendingPrefix == .gotoJumpMark)
            #expect(engine.handleKey(characters: letter, modifiers: [], isEditingText: false, preferences: prefs) == .gotoJumpMark(key: letter))
            #expect(engine.pendingPrefix == nil)
        }

        // Cancel sequences: Esc, digits, uppercase letters, space, punctuation, multi-char, non-ASCII, empty
        let cancelInputs = ["\u{1B}", "0", "1", "9", "A", "M", "Z", " ", "/", "!", "ab", "é", "a\u{0301}", ""]
        #expect(!cancelInputs.isEmpty)
        for cancelKey in cancelInputs {
            #expect(engine.handleKey(characters: "m", modifiers: [], isEditingText: false, preferences: prefs) == .awaitingMarkKey(.setJumpMark))
            #expect(engine.handleKey(characters: cancelKey, modifiers: [], isEditingText: false, preferences: prefs) == .cancelledPrefix)
            #expect(engine.pendingPrefix == nil)

            #expect(engine.handleKey(characters: "'", modifiers: [], isEditingText: false, preferences: prefs) == .awaitingMarkKey(.gotoJumpMark))
            #expect(engine.handleKey(characters: cancelKey, modifiers: [], isEditingText: false, preferences: prefs) == .cancelledPrefix)
            #expect(engine.pendingPrefix == nil)
        }
    }

    @Test("Suppression via isEditingText, singleKeyShortcutsEnabled == false, and command/control/option modifiers clears pendingPrefix")
    func suppressionAndModifierHandling() {
        let enabledPrefs = AppPreferences(singleKeyShortcutsEnabled: true)
        let disabledPrefs = AppPreferences(singleKeyShortcutsEnabled: false)
        var engine = KeyboardShortcutEngine()

        // isEditingText == true suppresses direct keys and clears pendingPrefix
        #expect(engine.handleKey(characters: "j", modifiers: [], isEditingText: true, preferences: enabledPrefs) == .ignored)
        #expect(engine.handleKey(characters: "m", modifiers: [], isEditingText: false, preferences: enabledPrefs) == .awaitingMarkKey(.setJumpMark))
        #expect(engine.handleKey(characters: "a", modifiers: [], isEditingText: true, preferences: enabledPrefs) == .ignored)
        #expect(engine.pendingPrefix == nil)

        // singleKeyShortcutsEnabled == false suppresses direct keys and clears pendingPrefix
        #expect(engine.handleKey(characters: "j", modifiers: [], isEditingText: false, preferences: disabledPrefs) == .ignored)
        #expect(engine.handleKey(characters: "'", modifiers: [], isEditingText: false, preferences: enabledPrefs) == .awaitingMarkKey(.gotoJumpMark))
        #expect(engine.handleKey(characters: "a", modifiers: [], isEditingText: false, preferences: disabledPrefs) == .ignored)
        #expect(engine.pendingPrefix == nil)

        // .command, .control, .option modifiers suppress direct keys and clear pendingPrefix
        let suppressedModifiers: [KeyModifierFlags] = [
            [.command],
            [.control],
            [.option],
            [.command, .shift],
            [.option, .command],
            [.control, .option, .command]
        ]
        #expect(!suppressedModifiers.isEmpty)
        for mods in suppressedModifiers {
            #expect(engine.handleKey(characters: "j", modifiers: mods, isEditingText: false, preferences: enabledPrefs) == .ignored)
            #expect(engine.handleKey(characters: "m", modifiers: [], isEditingText: false, preferences: enabledPrefs) == .awaitingMarkKey(.setJumpMark))
            #expect(engine.handleKey(characters: "a", modifiers: mods, isEditingText: false, preferences: enabledPrefs) == .ignored)
            #expect(engine.pendingPrefix == nil)
        }
    }

    @Test("Custom rebinding (including shifted printable ASCII) and invalid override fallback to unmodified defaults")
    func customRebindingAndInvalidFallback() {
        var engine = KeyboardShortcutEngine()

        // Valid custom rebindings: swap j/k, bind search to "?" (with .shift), rebind prefixes to "M" and "`"
        let customPrefs = AppPreferences(
            singleKeyShortcutsEnabled: true,
            customKeybindings: [
                .scrollDown: "k",
                .scrollUp: "j",
                .search: "?",
                .setJumpMarkPrefix: "M",
                .gotoJumpMarkPrefix: "`"
            ]
        )

        #expect(engine.handleKey(characters: "k", modifiers: [], isEditingText: false, preferences: customPrefs) == .action(.scrollDown))
        #expect(engine.handleKey(characters: "j", modifiers: [], isEditingText: false, preferences: customPrefs) == .action(.scrollUp))
        #expect(engine.handleKey(characters: "/", modifiers: [], isEditingText: false, preferences: customPrefs) == .ignored)
        #expect(engine.handleKey(characters: "?", modifiers: [.shift], isEditingText: false, preferences: customPrefs) == .action(.search))
        #expect(engine.handleKey(characters: "m", modifiers: [], isEditingText: false, preferences: customPrefs) == .ignored)
        #expect(engine.handleKey(characters: "M", modifiers: [.shift], isEditingText: false, preferences: customPrefs) == .awaitingMarkKey(.setJumpMark))
        #expect(engine.handleKey(characters: "q", modifiers: [], isEditingText: false, preferences: customPrefs) == .setJumpMark(key: "q"))
        #expect(engine.handleKey(characters: "`", modifiers: [], isEditingText: false, preferences: customPrefs) == .awaitingMarkKey(.gotoJumpMark))
        #expect(engine.handleKey(characters: "q", modifiers: [], isEditingText: false, preferences: customPrefs) == .gotoJumpMark(key: "q"))

        // Invalid customKeybindings (conflict or bad key) must fall back to unmodified defaults
        let conflictingPrefs = AppPreferences(
            singleKeyShortcutsEnabled: true,
            customKeybindings: [.scrollDown: "k", .cycleTheme: "c"] // scrollDown collides with scrollUp default "k"
        )
        #expect(engine.handleKey(characters: "j", modifiers: [], isEditingText: false, preferences: conflictingPrefs) == .action(.scrollDown))
        #expect(engine.handleKey(characters: "k", modifiers: [], isEditingText: false, preferences: conflictingPrefs) == .action(.scrollUp))
        #expect(engine.handleKey(characters: "c", modifiers: [], isEditingText: false, preferences: conflictingPrefs) == .ignored)
        #expect(engine.handleKey(characters: "t", modifiers: [], isEditingText: false, preferences: conflictingPrefs) == .action(.cycleTheme))

        let badCharPrefs = AppPreferences(
            singleKeyShortcutsEnabled: true,
            customKeybindings: [.scrollDown: " ", .cycleTheme: "c"]
        )
        #expect(engine.handleKey(characters: " ", modifiers: [], isEditingText: false, preferences: badCharPrefs) == .ignored)
        #expect(engine.handleKey(characters: "j", modifiers: [], isEditingText: false, preferences: badCharPrefs) == .action(.scrollDown))
        #expect(engine.handleKey(characters: "t", modifiers: [], isEditingText: false, preferences: badCharPrefs) == .action(.cycleTheme))
    }

    @Test("ShortcutAction.validateBindings and effectiveBindings enforce ASCII 0x21...0x7E and conflict-free uniqueness")
    func validateBindingsAndEffectiveBindings() throws {
        // Valid cases: empty, boundary ASCII "!" (0x21) and "~" (0x7E), full swap
        try ShortcutAction.validateBindings([:])
        try ShortcutAction.validateBindings([.scrollDown: "!", .scrollUp: "~"])
        try ShortcutAction.validateBindings([.scrollDown: "k", .scrollUp: "j"])

        let merged = ShortcutAction.effectiveBindings(overrides: [.scrollDown: "!", .cycleTheme: "~"])
        #expect(merged.count == 11)
        #expect(merged[.scrollDown] == "!")
        #expect(merged[.cycleTheme] == "~")
        #expect(merged[.scrollUp] == "k")

        let defaultMap = Dictionary(uniqueKeysWithValues: ShortcutAction.allCases.map { ($0, $0.defaultKey) })

        // Invalid overrides: Space, DEL, control chars, empty, multi-char, non-ASCII, conflicts
        let invalidOverrides: [[ShortcutAction: String]] = [
            [.scrollDown: " "],          // Space 0x20
            [.scrollDown: "\u{7F}"],     // DEL 0x7F
            [.scrollDown: "\u{00}"],     // NUL
            [.scrollDown: "\t"],         // Tab
            [.scrollDown: "\n"],         // Newline
            [.scrollDown: "\u{1B}"],     // Escape
            [.scrollDown: ""],           // Empty
            [.scrollDown: "jj"],         // Multi-char
            [.scrollDown: "é"],          // Non-ASCII
            [.scrollDown: "😀"],         // Supplementary-plane emoji
            [.scrollDown: "a\u{0301}"],  // 2 Unicode scalars
            [.scrollDown: "k"],          // Conflict with scrollUp's default
            [.scrollDown: "x", .scrollUp: "x"] // Conflict between two overrides
        ]
        #expect(!invalidOverrides.isEmpty)
        for bad in invalidOverrides {
            expectInvalidInput(field: "customKeybindings") {
                try ShortcutAction.validateBindings(bad)
            }
            #expect(ShortcutAction.effectiveBindings(overrides: bad) == defaultMap)
        }
    }
}
