import AppKit
import SwiftUI

@MainActor
final class VisibilityHitHostingView<Content: View>: NSHostingView<Content> {
    var isInteractive: Bool = true

    required init(rootView: Content) {
        super.init(rootView: rootView)
    }

    convenience init(rootView: Content, isInteractive: Bool) {
        self.init(rootView: rootView)
        self.isInteractive = isInteractive
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInteractive else { return nil }
        return super.hitTest(point)
    }
}

@MainActor
private final class CancelAwareTextField: NSTextField {
    var onCancel: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

struct KeyHandlingTextField: NSViewRepresentable {
    @Binding var text: String
    let focusRequestToken: Int
    let placeholder: String
    let fontSize: CGFloat
    let selectAllOnFocus: Bool
    let onTextChanged: () -> Void
    var onMoveUp: (() -> Void)? = nil
    var onMoveDown: (() -> Void)? = nil
    let onSubmit: (_ shiftHeld: Bool) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = CancelAwareTextField(string: text)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: fontSize)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        field.onCancel = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onCancel()
        }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if nsView.placeholderAttributedString?.string != placeholder {
            // The default color is too faint when a black page shows through the bar.
            nsView.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
                .foregroundColor: NSColor.secondaryLabelColor,
                .font: NSFont.systemFont(ofSize: fontSize)
            ])
        }
        if context.coordinator.lastFocusToken != focusRequestToken {
            context.coordinator.lastFocusToken = focusRequestToken
            let selectAll = selectAllOnFocus
            DispatchQueue.main.async { [weak nsView] in
                guard let nsView, let window = nsView.window else { return }
                window.makeFirstResponder(nsView)
                if selectAll {
                    nsView.currentEditor()?.selectAll(nil)
                } else if let editor = nsView.currentEditor() {
                    let length = (nsView.stringValue as NSString).length
                    editor.selectedRange = NSRange(location: length, length: 0)
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: KeyHandlingTextField
        var lastFocusToken: Int = -1

        init(parent: KeyHandlingTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let newValue = field.stringValue
            if parent.text != newValue {
                parent.text = newValue
            }
            parent.onTextChanged()
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            if commandSelector == #selector(NSResponder.moveUp(_:)),
               let onMoveUp = parent.onMoveUp
            {
                onMoveUp()
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)),
               let onMoveDown = parent.onMoveDown
            {
                onMoveDown()
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let shiftHeld = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                parent.onSubmit(shiftHeld)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onCancel()
                return true
            }
            return false
        }
    }
}
