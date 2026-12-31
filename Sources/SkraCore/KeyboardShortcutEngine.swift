import Foundation

public struct KeyModifierFlags: OptionSet, Equatable, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }

    public static let command = KeyModifierFlags(rawValue: 1 << 0)
    public static let control = KeyModifierFlags(rawValue: 1 << 1)
    public static let option  = KeyModifierFlags(rawValue: 1 << 2)
    public static let shift   = KeyModifierFlags(rawValue: 1 << 3)
}

public enum PendingShortcutPrefix: Equatable, Sendable {
    case setJumpMark
    case gotoJumpMark
}

public enum ShortcutOutcome: Equatable, Sendable {
    case ignored
    case action(ShortcutAction)
    case awaitingMarkKey(PendingShortcutPrefix)
    case setJumpMark(key: String)
    case gotoJumpMark(key: String)
    case cancelledPrefix
}

public struct KeyboardShortcutEngine: Equatable, Sendable {
    public private(set) var pendingPrefix: PendingShortcutPrefix?

    public init() {
        self.pendingPrefix = nil
    }

    public mutating func reset() {
        self.pendingPrefix = nil
    }

    public mutating func handleKey(
        characters: String,
        modifiers: KeyModifierFlags,
        isEditingText: Bool,
        preferences: AppPreferences
    ) -> ShortcutOutcome {
        let suppressedModifiers: KeyModifierFlags = [.command, .control, .option]
        if isEditingText
            || !preferences.singleKeyShortcutsEnabled
            || !modifiers.isDisjoint(with: suppressedModifiers)
        {
            pendingPrefix = nil
            return .ignored
        }

        if let activePrefix = pendingPrefix {
            pendingPrefix = nil
            if characters == "\u{1B}" {
                return .cancelledPrefix
            }
            if characters.unicodeScalars.count == 1,
               let scalar = characters.unicodeScalars.first,
               scalar.value >= 0x61 && scalar.value <= 0x7A
            {
                switch activePrefix {
                case .setJumpMark:
                    return .setJumpMark(key: characters)
                case .gotoJumpMark:
                    return .gotoJumpMark(key: characters)
                }
            }
            return .cancelledPrefix
        }

        let bindings = ShortcutAction.effectiveBindings(overrides: preferences.customKeybindings)
        guard let matched = ShortcutAction.allCases.first(where: { bindings[$0] == characters }) else {
            return .ignored
        }

        switch matched {
        case .setJumpMarkPrefix:
            pendingPrefix = .setJumpMark
            return .awaitingMarkKey(.setJumpMark)
        case .gotoJumpMarkPrefix:
            pendingPrefix = .gotoJumpMark
            return .awaitingMarkKey(.gotoJumpMark)
        default:
            return .action(matched)
        }
    }
}
