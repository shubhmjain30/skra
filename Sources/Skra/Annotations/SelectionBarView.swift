import SkraCore
import SwiftUI

@MainActor
final class SelectionBarModel {
    var onMarkup: ((MarkupStyle) -> Void)?
    var onNote: (() -> Void)?
    var onCopy: (() -> Void)?
    var onLookUp: (() -> Void)?
}

/// The small bar shown next to selected text.
struct SelectionBarView: View {
    let model: SelectionBarModel

    var body: some View {
        HStack(spacing: 8) {
            ForEach(HighlightColor.allCases) { color in
                Button {
                    model.onMarkup?(.highlight(color))
                } label: {
                    Circle()
                        .fill(color.rgba.swiftUIColor)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.2)))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .help("Highlight in \(color.rawValue)")
                .accessibilityLabel("Highlight in \(color.rawValue)")
            }
            Divider().frame(height: 16)
            iconButton("underline", "Underline") { model.onMarkup?(.underline) }
            iconButton("strikethrough", "Strikethrough") { model.onMarkup?(.strikethrough) }
            iconButton("note.text.badge.plus", "Add Note") { model.onNote?() }
            Divider().frame(height: 16)
            iconButton("doc.on.doc", "Copy") { model.onCopy?() }
            iconButton("character.book.closed", "Look Up") { model.onLookUp?() }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.12)))
        .fixedSize()
    }

    private func iconButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .help(title)
        .accessibilityLabel(title)
    }
}
