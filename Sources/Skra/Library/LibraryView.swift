import SkraCore
import SwiftUI

/// Every PDF in the watched folders, and a search across their text.
struct LibraryView: View {
    @ObservedObject var model: LibraryViewModel

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            Divider()
            if let error = model.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .padding(8)
            }
            if model.folders.isEmpty {
                message(
                    "books.vertical", "No Folders Yet",
                    "Add a folder to browse and search all its PDFs. They stay where they are."
                )
            } else if model.visibleEntries.isEmpty && model.hits.isEmpty {
                message(
                    "doc.text.magnifyingglass",
                    model.isSearching || model.isIndexing ? "Looking…" : (model.query.isEmpty ? "No PDFs Found" : "No Matches"),
                    model.query.isEmpty ? "There are no PDFs in your folders." : "Nothing in your library matches."
                )
            } else {
                results
            }
            Divider()
            folderBar
        }
        .frame(minWidth: 560, minHeight: 420)
        .alert("Tags", isPresented: $model.isEditingTags) {
            TextField("work, to read", text: $model.tagDraft)
            Button("Save") { model.saveTags() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Separate tags with commas.")
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search text, titles and tags", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
            if model.isSearching {
                ProgressView().controlSize(.small)
            }
            Toggle(".*", isOn: $model.isRegex)
                .toggleStyle(.button)
                .help("Search with a regular expression")
                .accessibilityLabel("Regular expression")
            Picker("Sort", selection: $model.sort) {
                ForEach(LibraryViewModel.Sort.allCases) { Text($0.rawValue).tag($0) }
            }
            .fixedSize()
        }
        .padding(12)
    }

    private var results: some View {
        List {
            if !model.visibleEntries.isEmpty {
                Section(model.query.isEmpty ? "PDFs" : "Matching PDFs") {
                    ForEach(model.visibleEntries) { entry in
                        Button { model.onOpen(URL(fileURLWithPath: entry.file.path), nil) } label: { row(entry) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Edit Tags…") { model.editTags(of: entry.file) }
                                Button("Show in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.file.path)])
                                }
                            }
                    }
                }
            }
            if !model.hits.isEmpty {
                Section("In the Text") {
                    ForEach(model.hits) { hit in
                        Button { model.onOpen(URL(fileURLWithPath: hit.file.path), hit) } label: { row(hit) }
                            .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func row(_ entry: LibraryViewModel.Entry) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.file.title).lineLimit(1)
                HStack(spacing: 6) {
                    Text((entry.file.path as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    ForEach(entry.file.tags, id: \.self) { tag in
                        Text(tag)
                            .padding(.horizontal, 6)
                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            Spacer()
            if let progress = entry.progress {
                ProgressView(value: progress).frame(width: 70)
                Text(progress.formatted(.percent.precision(.fractionLength(0))))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 36, alignment: .trailing)
            } else {
                Text("\(entry.file.pageCount) page\(entry.file.pageCount == 1 ? "" : "s")")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private func row(_ hit: LibraryHit) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(hit.file.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Spacer()
                Text("Page \(hit.pageIndex + 1)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(highlighted(hit)).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private func highlighted(_ hit: LibraryHit) -> AttributedString {
        var text = AttributedString(hit.snippet)
        if !hit.matchedText.isEmpty, let range = text.range(of: hit.matchedText) {
            text[range].foregroundColor = .primary
            text[range].font = .system(size: 12, weight: .semibold)
        }
        return text
    }

    private var folderBar: some View {
        HStack(spacing: 10) {
            Button("Add Folder…") { model.chooseFolder() }
            if !model.folders.isEmpty {
                Menu("\(model.folders.count) Folder\(model.folders.count == 1 ? "" : "s")") {
                    ForEach(model.folders, id: \.self) { folder in
                        Button("Stop Watching \((folder as NSString).abbreviatingWithTildeInPath)…") {
                            model.removeFolder(folder)
                        }
                    }
                }
                .fixedSize()
            }
            Spacer()
            if let status = model.status {
                Text(status).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(10)
    }

    private func message(_ symbol: String, _ title: String, _ detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 34, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: 340, maxHeight: .infinity)
    }
}
