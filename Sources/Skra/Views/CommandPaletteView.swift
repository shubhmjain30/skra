import AppKit
import SkraCore
import SwiftUI

@MainActor
final class CommandPaletteModel: ObservableObject {
    @Published var query: String = ""
    @Published var results: [CommandPaletteItem] = []
    @Published var selectedIndex: Int = 0
    @Published var focusRequestToken: Int = 0

    private var allItems: [CommandPaletteItem] = []
    private var pageCount: Int = 0

    var onExecuteItem: ((CommandPaletteItem) -> Void)?
    var onDismiss: (() -> Void)?

    func configure(items: [CommandPaletteItem], pageCount: Int, initialQuery: String) {
        self.allItems = items
        self.pageCount = max(0, pageCount)
        self.query = initialQuery
        self.selectedIndex = 0
        recomputeResults()
        focusRequestToken += 1
    }

    func recomputeResults() {
        do {
            results = try CommandPaletteEngine.rank(
                query: query,
                items: allItems,
                pageCount: pageCount
            )
        } catch {
            results = []
        }
        if results.isEmpty {
            selectedIndex = 0
        } else {
            selectedIndex = min(max(0, selectedIndex), results.count - 1)
        }
    }

    func moveSelectionUp() {
        guard !results.isEmpty else { return }
        selectedIndex = (selectedIndex - 1 + results.count) % results.count
    }

    func moveSelectionDown() {
        guard !results.isEmpty else { return }
        selectedIndex = (selectedIndex + 1) % results.count
    }

    func executeSelected() {
        guard !results.isEmpty else { return }
        let idx = min(max(0, selectedIndex), results.count - 1)
        onExecuteItem?(results[idx])
    }
}

@MainActor
private final class CommandPalettePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class CommandPalettePanelController: NSObject, NSWindowDelegate {
    /// Built when first shown, to keep launch fast.
    private lazy var panel = makePanel()
    private var hasPanel = false
    private let model = CommandPaletteModel()
    private var isSuppressingResignDismiss: Bool = false

    var isVisible: Bool {
        hasPanel && panel.isVisible
    }

    var onExecuteItem: ((CommandPaletteItem) -> Void)?
    var onDismissed: (() -> Void)?

    private func makePanel() -> CommandPalettePanel {
        hasPanel = true
        let panel = CommandPalettePanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        let hosting = NSHostingView(rootView: CommandPaletteView(model: model))
        hosting.frame = panel.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 560, height: 420)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        panel.delegate = self

        model.onExecuteItem = { [weak self] item in
            self?.handleExecution(item)
        }
        model.onDismiss = { [weak self] in
            self?.dismiss(notifyDelegate: true)
        }
        return panel
    }

    func present(
        relativeTo parentWindow: NSWindow?,
        items: [CommandPaletteItem],
        pageCount: Int,
        initialQuery: String = "",
        appearance: NSAppearance? = nil
    ) {
        panel.appearance = appearance
        model.configure(items: items, pageCount: pageCount, initialQuery: initialQuery)

        let panelWidth: CGFloat = 560
        let panelHeight: CGFloat = 420

        if let parentWindow {
            let parentFrame = parentWindow.frame
            let x = parentFrame.midX - (panelWidth / 2.0)
            let topOffset = max(72.0, min(140.0, parentFrame.height * 0.14))
            let y = parentFrame.maxY - topOffset - panelHeight
            let screenFrame = parentWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            let clampedX: CGFloat
            let clampedY: CGFloat
            if let screenFrame {
                clampedX = min(max(x, screenFrame.minX + 12), screenFrame.maxX - panelWidth - 12)
                clampedY = min(max(y, screenFrame.minY + 12), screenFrame.maxY - panelHeight - 12)
            } else {
                clampedX = x
                clampedY = y
            }
            panel.setFrame(
                NSRect(x: clampedX, y: clampedY, width: panelWidth, height: panelHeight),
                display: true
            )
        } else {
            panel.center()
        }

        panel.makeKeyAndOrderFront(nil)
    }

    func dismiss(notifyDelegate: Bool) {
        guard isVisible else { return }
        isSuppressingResignDismiss = true
        panel.orderOut(nil)
        isSuppressingResignDismiss = false
        if notifyDelegate {
            onDismissed?()
        }
    }

    func close() {
        guard hasPanel else { return }
        isSuppressingResignDismiss = true
        panel.delegate = nil
        panel.close()
        isSuppressingResignDismiss = false
    }

    private func handleExecution(_ item: CommandPaletteItem) {
        isSuppressingResignDismiss = true
        panel.orderOut(nil)
        isSuppressingResignDismiss = false
        onExecuteItem?(item)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !isSuppressingResignDismiss else { return }
        if isVisible {
            dismiss(notifyDelegate: false)
        }
    }
}

struct CommandPaletteView: View {
    @ObservedObject var model: CommandPaletteModel

    var body: some View {
        VStack(spacing: 0) {
            // Query input header
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)

                KeyHandlingTextField(
                    text: $model.query,
                    focusRequestToken: model.focusRequestToken,
                    placeholder: "Type a command, page number, heading (@), or bookmark (#)…",
                    fontSize: 14.5,
                    selectAllOnFocus: false,
                    onTextChanged: {
                        model.selectedIndex = 0
                        model.recomputeResults()
                    },
                    onMoveUp: {
                        model.moveSelectionUp()
                    },
                    onMoveDown: {
                        model.moveSelectionDown()
                    },
                    onSubmit: { _ in
                        model.executeSelected()
                    },
                    onCancel: {
                        model.onDismiss?()
                    }
                )
                .frame(height: 24)

                if !model.query.isEmpty {
                    Button {
                        model.query = ""
                        model.selectedIndex = 0
                        model.recomputeResults()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            // Results list
            if model.results.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text(emptyMessage)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(model.results.enumerated()), id: \.element.id) { index, item in
                                let isSelected = (index == model.selectedIndex)
                                Button {
                                    model.selectedIndex = index
                                    model.onExecuteItem?(item)
                                } label: {
                                    paletteRow(item: item, isSelected: isSelected)
                                }
                                .buttonStyle(.plain)
                                .id(item.id)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                    }
                    .onChange(of: model.selectedIndex) { _, newIndex in
                        guard newIndex >= 0, newIndex < model.results.count else { return }
                        proxy.scrollTo(model.results[newIndex].id, anchor: .center)
                    }
                }
            }

            Divider()

            // Hint footer
            HStack(spacing: 12) {
                hintPill(">", "Actions")
                hintPill("@", "Headings")
                hintPill("#", "Bookmarks")
                hintPill(":", "Page")
                Spacer()
                Text("↑↓ Navigate  ↵ Run  Esc Close")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.03))
        }
        .frame(width: 560, height: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var emptyMessage: String {
        let trimmed = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(":") {
            return "Type a page number to jump to."
        }
        return "No matching commands, headings, bookmarks, or documents."
    }

    private func paletteRow(item: CommandPaletteItem, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbolName(for: item.kind))
                .font(.system(size: 12.5))
                .foregroundStyle(isSelected ? Color.white : Color.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.82) : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            if let hint = item.shortcutHint, !hint.isEmpty {
                Text(hint)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(isSelected ? Color.white : Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(isSelected ? Color.white.opacity(0.20) : Color.primary.opacity(0.08))
                    )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isSelected ? Color.accentColor : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private func hintPill(_ prefix: String, _ label: String) -> some View {
        HStack(spacing: 3) {
            Text(prefix)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 3))
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }

    private func symbolName(for kind: CommandPaletteItemKind) -> String {
        switch kind {
        case .pageJump: return "arrow.right.circle"
        case .action: return "command"
        case .heading: return "list.bullet.indent"
        case .bookmark: return "bookmark.fill"
        case .recentDocument: return "clock.arrow.circlepath"
        }
    }
}
