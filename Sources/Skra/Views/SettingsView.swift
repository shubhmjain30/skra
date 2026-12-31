import SkraCore
import SwiftUI

extension ShortcutAction {
    var displayName: String {
        switch self {
        case .scrollDown: return "Scroll Down"
        case .scrollUp: return "Scroll Up"
        case .previousPage: return "Previous Page"
        case .nextPage: return "Next Page"
        case .search: return "Find in Document"
        case .goToPage: return "Go to Page"
        case .toggleBookmark: return "Toggle Bookmark"
        case .setJumpMarkPrefix: return "Set Jump Mark (prefix + a–z)"
        case .gotoJumpMarkPrefix: return "Go to Jump Mark (prefix + a–z)"
        case .cycleTheme: return "Cycle Color Theme"
        case .toggleDistractionFree: return "Toggle Distraction-Free Fullscreen"
        }
    }
}

@MainActor
final class SettingsViewModel: ObservableObject {
    @Published var preferences: AppPreferences
    @Published var draftKeybindings: [ShortcutAction: String]
    @Published var keybindingValidationError: String?
    @Published var invalidKeybindingActions: Set<ShortcutAction> = []
    @Published var schemaVersionDisplay: String = "—"
    @Published var cachedEntryCount: Int = 0
    @Published var statusMessage: String?

    let isUsingInMemoryFallback: Bool
    private let store: SQLiteStore
    private let pageImageScanner: PageImageScanner
    private let onPreferencesUpdated: (AppPreferences) -> Void

    init(
        store: SQLiteStore,
        pageImageScanner: PageImageScanner,
        initialPreferences: AppPreferences,
        isUsingInMemoryFallback: Bool,
        onPreferencesUpdated: @escaping (AppPreferences) -> Void
    ) {
        self.store = store
        self.pageImageScanner = pageImageScanner
        self.preferences = initialPreferences
        self.draftKeybindings = ShortcutAction.effectiveBindings(
            overrides: initialPreferences.customKeybindings
        )
        self.isUsingInMemoryFallback = isUsingInMemoryFallback
        self.onPreferencesUpdated = onPreferencesUpdated
        refreshDiagnostics()
    }

    func refreshDiagnostics() {
        do {
            let version = try store.schemaVersion()
            schemaVersionDisplay = "v\(version)"
        } catch {
            schemaVersionDisplay = "Unavailable (\(error.localizedDescription))"
        }
        cachedEntryCount = pageImageScanner.cachedEntryCount()
    }

    func updateKeybindingDraft(for action: ShortcutAction, rawValue: String) {
        draftKeybindings[action] = rawValue
        validateAndPersistDraftKeybindings()
    }

    func resetKeybindingsToDefaults() {
        preferences.customKeybindings = [:]
        draftKeybindings = Dictionary(
            uniqueKeysWithValues: ShortcutAction.allCases.map { ($0, $0.defaultKey) }
        )
        keybindingValidationError = nil
        invalidKeybindingActions = []
        persistPreferences()
        statusMessage = "Keyboard shortcuts reset to defaults."
    }

    var canResetKeybindings: Bool {
        !preferences.customKeybindings.isEmpty
            || keybindingValidationError != nil
            || ShortcutAction.allCases.contains { draftKeybindings[$0] != $0.defaultKey }
    }

    private func validateAndPersistDraftKeybindings() {
        var candidateOverrides: [ShortcutAction: String] = [:]
        var ownersByKey: [String: [ShortcutAction]] = [:]

        for action in ShortcutAction.allCases {
            let raw = draftKeybindings[action] ?? action.defaultKey
            ownersByKey[raw, default: []].append(action)
            if raw != action.defaultKey {
                candidateOverrides[action] = raw
            }
        }

        do {
            try ShortcutAction.validateBindings(candidateOverrides)
            keybindingValidationError = nil
            invalidKeybindingActions = []
            preferences.customKeybindings = candidateOverrides
            persistPreferences()
        } catch {
            var badActions = Set<ShortcutAction>()
            for owners in ownersByKey.values where owners.count > 1 {
                badActions.formUnion(owners)
            }
            for action in ShortcutAction.allCases where !badActions.contains(action) {
                let raw = draftKeybindings[action] ?? action.defaultKey
                if !ShortcutAction.isValidBindingKey(raw) {
                    badActions.insert(action)
                }
            }
            invalidKeybindingActions = badActions
            keybindingValidationError = error.localizedDescription
        }
    }

    func persistPreferences() {
        var clamped = preferences
        clamped.wordsPerMinute = min(1000, max(50, clamped.wordsPerMinute))
        if clamped.wordsPerMinute != preferences.wordsPerMinute {
            preferences.wordsPerMinute = clamped.wordsPerMinute
        }

        do {
            try store.savePreferences(clamped)
            statusMessage = nil
            onPreferencesUpdated(clamped)
        } catch {
            statusMessage = "Failed to save settings: \(error.localizedDescription)"
        }
    }

    func clearImageScanCache() {
        pageImageScanner.clearCache(forDocumentKey: nil)
        cachedEntryCount = pageImageScanner.cachedEntryCount()
        statusMessage = "Cleared cached page image scans."
    }
}

struct SettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        Form {
            Section("Reading Defaults") {
                Picker("Default Theme", selection: $viewModel.preferences.defaultTheme) {
                    ForEach(ColorTheme.allCases, id: \.self) { theme in
                        Text(theme.displayName).tag(theme)
                    }
                }
                .onChange(of: viewModel.preferences.defaultTheme) { _, _ in
                    viewModel.persistPreferences()
                }

                Picker("Default Layout", selection: $viewModel.preferences.defaultDisplayMode) {
                    ForEach(DisplayMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .onChange(of: viewModel.preferences.defaultDisplayMode) { _, _ in
                    viewModel.persistPreferences()
                }

                Toggle("Show Bottom Progress Bar", isOn: $viewModel.preferences.showProgressBar)
                    .onChange(of: viewModel.preferences.showProgressBar) { _, _ in
                        viewModel.persistPreferences()
                    }

                HStack {
                    Text("Reading Speed")
                    Spacer()
                    Stepper(
                        value: $viewModel.preferences.wordsPerMinute,
                        in: 50...1000,
                        step: 10
                    ) {
                        Text("\(viewModel.preferences.wordsPerMinute) WPM")
                            .monospacedDigit()
                    }
                    .onChange(of: viewModel.preferences.wordsPerMinute) { _, _ in
                        viewModel.persistPreferences()
                    }
                }
            }

            Section("Keyboard Shortcuts") {
                Toggle(
                    "Enable Single-Key & Vim Shortcuts",
                    isOn: $viewModel.preferences.singleKeyShortcutsEnabled
                )
                .onChange(of: viewModel.preferences.singleKeyShortcutsEnabled) { _, _ in
                    viewModel.persistPreferences()
                }

                ForEach(ShortcutAction.allCases, id: \.self) { action in
                    HStack {
                        Text(action.displayName)
                            .foregroundStyle(
                                viewModel.preferences.singleKeyShortcutsEnabled
                                    ? Color.primary
                                    : Color.secondary
                            )
                        Spacer()
                        TextField(
                            action.defaultKey,
                            text: Binding(
                                get: { viewModel.draftKeybindings[action] ?? action.defaultKey },
                                set: { newValue in
                                    viewModel.updateKeybindingDraft(for: action, rawValue: newValue)
                                }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .frame(width: 48)
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(
                                    viewModel.invalidKeybindingActions.contains(action)
                                        ? Color.red
                                        : Color.clear,
                                    lineWidth: 1.25
                                )
                        )
                    }
                }

                if let error = viewModel.keybindingValidationError {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.system(size: 11.5))
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                HStack {
                    Text("Single printable ASCII key per action (Space reserved for PDFView).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset to Defaults") {
                        viewModel.resetKeybindingsToDefaults()
                    }
                    .disabled(!viewModel.canResetKeybindings)
                }
            }

            Section("Diagnostics & Cache") {
                LabeledContent("Database Schema Version", value: viewModel.schemaVersionDisplay)

                LabeledContent(
                    "Storage Mode",
                    value: viewModel.isUsingInMemoryFallback
                        ? "In-Memory Fallback (Session Only)"
                        : "Local SQLite (WAL)"
                )

                LabeledContent("Cached Page Image Scans") {
                    Text("\(viewModel.cachedEntryCount)")
                        .monospacedDigit()
                }

                HStack {
                    Button("Refresh Diagnostics") {
                        viewModel.refreshDiagnostics()
                    }

                    Spacer()

                    Button("Clear Image Scan Cache") {
                        viewModel.clearImageScanCache()
                    }
                }
            }

            if let statusMessage = viewModel.statusMessage {
                Section {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 560)
        .onAppear {
            viewModel.refreshDiagnostics()
        }
    }
}
