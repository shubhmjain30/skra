import SkraCore
import SwiftUI
import UniformTypeIdentifiers

/// A grid of every page, for reordering, rotating, deleting, inserting and extracting.
struct PageOrganizerView: View {
    @ObservedObject var model: PageOrganizerModel
    @FocusState private var isGridFocused: Bool

    private var hasSelection: Bool { !model.selection.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            grid
            Divider()
            footer
        }
        .frame(minWidth: 640, minHeight: 420)
        .fileImporter(isPresented: $model.isChoosingPDF, allowedContentTypes: [.pdf]) { result in
            guard case .success(let url) = result else { return }
            model.failedImport = !model.insertPages(from: url)
        }
        .alert("Could Not Insert That PDF", isPresented: $model.failedImport) {} message: {
            Text("It may be damaged or protected with a password.")
        }
        .confirmationDialog("Discard your page changes?", isPresented: $model.isConfirmingCancel) {
            Button("Discard Changes", role: .destructive) { model.onCancel?() }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 14) {
            Group {
                tool("rotate.left", "Rotate Left") { model.rotateSelection(by: -90) }
                tool("rotate.right", "Rotate Right") { model.rotateSelection(by: 90) }
                tool("arrow.left", "Move Earlier") { model.nudgeSelection(later: false) }
                tool("arrow.right", "Move Later") { model.nudgeSelection(later: true) }
                tool("trash", "Delete Pages") { model.deleteSelection() }
            }
            .disabled(!hasSelection)
            Divider().frame(height: 18)
            Menu("Insert") {
                Button("Blank Page") { model.insertNotePage(lined: false) }
                Button("Lined Page") { model.insertNotePage(lined: true) }
                Button("Pages from PDF…") { model.isChoosingPDF = true }
            }
            .fixedSize()
            .help("Insert after the selected pages, or at the end")
            Button("Extract…") { model.onSaveCopy?(model.selectedPagesOnly, model.imports) }
                .disabled(!hasSelection)
                .help("Save the selected pages as a new PDF")
            Spacer()
            Button("Undo") { model.undo() }
                .keyboardShortcut("z")
                .disabled(!model.canUndo)
            Button("Select All") { model.selectAll() }
                .keyboardShortcut("a")
        }
        .padding(12)
    }

    private func tool(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .help(title)
            .accessibilityLabel(title)
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 14)], spacing: 16) {
                ForEach(model.arrangement.pages) { page in
                    cell(page)
                }
            }
            .padding(16)
        }
        // Dropping in empty space moves pages to the end.
        .dropDestination(for: String.self) { items, _ in
            drop(items, before: nil)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isGridFocused)
        .onDeleteCommand { if hasSelection { model.deleteSelection() } }
        .onAppear { isGridFocused = true }
    }

    private func cell(_ page: ArrangedPage) -> some View {
        let isSelected = model.selection.contains(page.id)
        return VStack(spacing: 6) {
            thumbnail(page)
                .rotationEffect(.degrees(Double(page.rotation)))
                .frame(width: 130, height: 130)
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(isSelected ? Color.accentColor.opacity(0.22) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
                )
            Text("\(model.number(of: page))")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            isGridFocused = true
            model.click(page.id, modifiers: NSEvent.modifierFlags)
        }
        .draggable(page.id.uuidString)
        .dropDestination(for: String.self) { items, _ in
            drop(items, before: page.id)
        }
        .task { await model.loadThumbnail(for: page) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(model.number(of: page))")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.click(page.id, modifiers: .command) }
    }

    private func drop(_ items: [String], before target: UUID?) -> Bool {
        guard let id = items.first.flatMap(UUID.init(uuidString:)) else { return false }
        return model.drop(id, before: target)
    }

    @ViewBuilder
    private func thumbnail(_ page: ArrangedPage) -> some View {
        if let key = PageOrganizerModel.thumbnailKey(for: page) {
            if let image = model.thumbnails[key] {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
            } else {
                ProgressView().controlSize(.small)
            }
        } else {
            ZStack {
                Rectangle().fill(Color.white).shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                if page.source == .lined {
                    VStack(spacing: 9) {
                        ForEach(0..<9, id: \.self) { _ in Rectangle().fill(Color.gray.opacity(0.5)).frame(height: 0.5) }
                    }
                    .padding(.horizontal, 8)
                }
            }
            .frame(width: 100, height: 130)
        }
    }

    private var footer: some View {
        HStack {
            Text(hasSelection
                ? "\(model.selection.count) of \(model.arrangement.pages.count) pages selected"
                : "\(model.arrangement.pages.count) pages. Drag to reorder.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer()
            Button("Cancel") {
                if model.arrangement.isUnchanged { model.onCancel?() } else { model.isConfirmingCancel = true }
            }
            .keyboardShortcut(.cancelAction)
            Button("Save a Copy…") { model.onSaveCopy?(model.arrangement, model.imports) }
            Button("Save") { model.onSave?(model.arrangement, model.imports) }
                .keyboardShortcut(.defaultAction)
                .disabled(model.arrangement.isUnchanged)
        }
        .padding(12)
    }
}
