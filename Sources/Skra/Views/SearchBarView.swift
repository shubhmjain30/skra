import SkraCore
import SwiftUI

@MainActor
final class SearchBarModel: ObservableObject {
    @Published var isVisible: Bool = false
    @Published var queryText: String = ""
    @Published var isRegex: Bool = false
    @Published var isCaseSensitive: Bool = false
    @Published var isSearching: Bool = false
    @Published var matches: [SearchMatch] = []
    @Published var currentMatchIndex: Int = 0
    @Published var isTruncated: Bool = false
    @Published var errorMessage: String?
    @Published var focusRequestToken: Int = 0

    var onQueryChanged: (() -> Void)?
    var onNextMatch: (() -> Void)?
    var onPreviousMatch: (() -> Void)?
    var onShowInSidebar: (() -> Void)?
    var onDismiss: (() -> Void)?

    var matchCounterText: String? {
        if queryText.isEmpty {
            return nil
        }
        if isSearching {
            return "Searching…"
        }
        if errorMessage != nil {
            return nil
        }
        if matches.isEmpty {
            return "No matches"
        }
        let current = min(max(0, currentMatchIndex), matches.count - 1) + 1
        let totalFormatted = matches.count.formatted()
        if isTruncated {
            return "\(current) of \(totalFormatted)+"
        }
        return "\(current) of \(totalFormatted)"
    }
}

struct SearchBarView: View {
    @ObservedObject var model: SearchBarModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                KeyHandlingTextField(
                    text: $model.queryText,
                    focusRequestToken: model.focusRequestToken,
                    placeholder: model.isRegex ? "Search regex…" : "Find in document…",
                    fontSize: 12.5,
                    selectAllOnFocus: true,
                    onTextChanged: {
                        model.onQueryChanged?()
                    },
                    onSubmit: { shiftHeld in
                        if shiftHeld {
                            model.onPreviousMatch?()
                        } else {
                            model.onNextMatch?()
                        }
                    },
                    onCancel: {
                        model.onDismiss?()
                    }
                )
                .frame(width: 190, height: 20)

                if let counter = model.matchCounterText {
                    Text(counter)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(model.matches.isEmpty && !model.isSearching ? .orange : .secondary)
                        .fixedSize()
                }

                // Case-Sensitive toggle (Aa)
                Button {
                    model.isCaseSensitive.toggle()
                    model.onQueryChanged?()
                } label: {
                    Text("Aa")
                        .font(.system(size: 11, weight: model.isCaseSensitive ? .semibold : .regular))
                        .foregroundStyle(model.isCaseSensitive ? Color.accentColor : Color.primary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(model.isCaseSensitive ? Color.accentColor.opacity(0.16) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .help("Match Case")

                // Regex toggle (.*)
                Button {
                    model.isRegex.toggle()
                    model.onQueryChanged?()
                } label: {
                    Text(".*")
                        .font(.system(size: 11, weight: model.isRegex ? .semibold : .regular, design: .monospaced))
                        .foregroundStyle(model.isRegex ? Color.accentColor : Color.primary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(model.isRegex ? Color.accentColor.opacity(0.16) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .help("Regular Expression")

                Divider()
                    .frame(height: 14)

                // Previous match
                Button {
                    model.onPreviousMatch?()
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(model.matches.isEmpty)
                .help("Previous Match (⇧↩ / ⇧⌘G)")

                // Next match
                Button {
                    model.onNextMatch?()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(model.matches.isEmpty)
                .help("Next Match (↩ / ⌘G)")

                // Show in Sidebar
                Button {
                    model.onShowInSidebar?()
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 11.5))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("Show Results in Sidebar")

                // Close search bar
                Button {
                    model.onDismiss?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("Close Search (Esc)")
            }

            if let errorMessage = model.errorMessage, !errorMessage.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: 420, alignment: .leading)
                .help(errorMessage)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    model.errorMessage != nil ? Color.red.opacity(0.45) : Color.primary.opacity(0.14),
                    lineWidth: 0.75
                )
        )
        .shadow(color: Color.black.opacity(0.16), radius: 10, y: 3)
        .opacity(model.isVisible ? 1.0 : 0.0)
        .allowsHitTesting(model.isVisible)
    }
}
