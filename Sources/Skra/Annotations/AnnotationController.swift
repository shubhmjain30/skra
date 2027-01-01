import AppKit
import PDFKit
import SkraCore
import SwiftUI
import UniformTypeIdentifiers

/// Creates, edits and removes annotations in one document window.
@MainActor
final class AnnotationController: NSObject {
    private let pdfView: SkraPDFView
    private let container: NSView
    private let selectionBar: NSHostingView<SelectionBarView>
    private var selectionBarTask: Task<Void, Never>?
    private var regionPicker: RegionPickerView?

    static let signatureURL = URL.applicationSupportDirectory.appending(path: "Skra/signature.json")

    /// Called with the affected pages after any change to the document's annotations.
    var onChange: (([PDFPage]) -> Void)?
    var onStatus: ((String) -> Void)?
    /// The current search hit, which PDFKit reports as a selection but the user did not make.
    var searchSelection: PDFSelection?

    init(pdfView: SkraPDFView, container: NSView) {
        self.pdfView = pdfView
        self.container = container
        let model = SelectionBarModel()
        selectionBar = NSHostingView(rootView: SelectionBarView(model: model))
        super.init()

        model.onMarkup = { [weak self] in self?.markUpSelection($0) }
        model.onNote = { [weak self] in self?.addNote() }
        model.onCopy = { [weak self] in
            self?.pdfView.copy(nil)
            self?.hideSelectionBar()
        }
        model.onLookUp = { [weak self] in self?.lookUpSelection() }

        selectionBar.isHidden = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(selectionChanged(_:)),
            name: .PDFViewSelectionChanged,
            object: pdfView
        )
    }

    // MARK: - Actions

    func markUpSelection(_ style: MarkupStyle) {
        guard let selection = userSelection else {
            onStatus?("Select some text first")
            NSSound.beep()
            return
        }
        guard canAnnotate() else { return }
        let name = switch style {
        case .highlight: "Highlight"
        case .underline: "Underline"
        case .strikethrough: "Strikethrough"
        }
        add(AnnotationFactory.markup(style, for: selection), actionName: name)
        pdfView.clearSelection()
        hideSelectionBar()
    }

    /// Adds a note beside the selection, or in the middle of the visible page without one.
    func addNote() {
        guard canAnnotate() else { return }
        let page: PDFPage
        let point: CGPoint
        if let selection = userSelection, let first = selection.pages.first {
            let bounds = selection.bounds(for: first)
            page = first
            point = CGPoint(x: bounds.minX, y: bounds.maxY)
        } else {
            let center = CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY)
            guard let visible = pdfView.page(for: center, nearest: true) else { return }
            page = visible
            point = pdfView.convert(center, to: visible)
        }
        hideSelectionBar()
        guard let text = askForNote(title: "Add Note", initialText: "") else { return }
        add([(page, AnnotationFactory.note(text, at: point, on: page))], actionName: "Add Note")
    }

    func editNote(of item: ExtractedAnnotationItem) {
        guard canAnnotate(), let (page, annotation) = placement(of: item),
              let text = askForNote(title: "Edit Note", initialText: annotation.contents ?? "")
        else { return }
        setNote(text, of: annotation, on: page)
    }

    func delete(_ item: ExtractedAnnotationItem) {
        guard canAnnotate(), let placement = placement(of: item) else { return }
        remove([placement], actionName: "Delete \(item.typeLabel)")
    }

    private func placement(of item: ExtractedAnnotationItem) -> Placement? {
        guard let page = pdfView.document?.page(at: item.pageIndex),
              page.annotations.indices.contains(item.annotationIndex)
        else { return nil }
        return (page, page.annotations[item.annotationIndex])
    }

    private func setNote(_ text: String?, of annotation: PDFAnnotation, on page: PDFPage) {
        let previous = annotation.contents
        annotation.contents = text
        registerUndo("Edit Note") { $0.setNote(previous, of: annotation, on: page) }
        changed([page])
    }

    /// Lets the user drag around part of a page, then copy it or keep it with the notes.
    func snip() {
        guard pdfView.document?.allowsCopying == true else {
            onStatus?("This PDF does not allow copying")
            NSSound.beep()
            return
        }
        pickRegion(hint: "Drag around a diagram") { [weak self] page, rect in
            guard let self else { return }
            let menu = NSMenu()
            menu.addItem(ClosureMenuItem("Copy Image") { [weak self] in
                self?.copyRegion(rect, of: page)
            })
            menu.addItem(ClosureMenuItem("Add to Notes") { [weak self] in
                self?.addDiagram(rect, on: page)
            })
            let corner = self.pdfView.convert(rect, from: page)
            menu.popUp(positioning: nil, at: NSPoint(x: corner.maxX, y: corner.minY), in: self.pdfView)
        }
    }

    func copyRegion(_ rect: CGRect, of page: PDFPage, to pasteboard: NSPasteboard = .general) {
        do {
            let image = try PDFPageRenderer.renderRegion(of: page, rect: rect)
            pasteboard.clearContents()
            pasteboard.writeObjects([NSImage(cgImage: image, size: rect.size)])
            onStatus?("Image copied")
        } catch {
            onStatus?(error.localizedDescription)
        }
    }

    func addDiagram(_ rect: CGRect, on page: PDFPage) {
        guard canAnnotate() else { return }
        add([(page, AnnotationFactory.diagram(in: rect))], actionName: "Add Diagram")
    }

    /// Lets the user drag out where the saved signature goes, asking them to draw one first if needed.
    func placeSignature() {
        guard canAnnotate(),
              let signature = Signature.load(from: Self.signatureURL) ?? drawSignature()
        else { return }
        pickRegion(hint: "Drag where the signature should go") { [weak self] page, rect in
            self?.add([(page, signature.annotation(in: rect))], actionName: "Add Signature")
        }
    }

    @discardableResult
    func drawSignature() -> Signature? {
        let pad = SignaturePadView(frame: NSRect(x: 0, y: 0, width: 420, height: 150))
        let alert = NSAlert()
        alert.messageText = "Draw Your Signature"
        alert.informativeText = "It is stored only on this Mac and replaces any earlier one."
        alert.accessoryView = pad
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        guard NSAlert.present(alert) == .alertFirstButtonReturn,
              let signature = Signature(strokes: pad.strokes)
        else { return nil }
        do {
            try signature.save(to: Self.signatureURL)
        } catch {
            NSAlert.presentWarning(title: "Could Not Save Signature", message: error.localizedDescription)
        }
        return signature
    }

    func exportNotes() {
        guard let document = pdfView.document, !document.isLocked, document.allowsCopying else {
            onStatus?("This PDF does not allow copying")
            NSSound.beep()
            return
        }
        guard !PDFAnnotationExtractor.extract(from: document).isEmpty else {
            onStatus?("There are no annotations to export")
            return
        }
        let markdown = UTType(filenameExtension: "md") ?? .plainText
        let title = pdfView.window?.title ?? "Notes"
        let panel = NSSavePanel()
        panel.title = "Export Notes"
        panel.message = "Choose .md for Markdown with images, or .txt for plain text."
        panel.allowedContentTypes = [markdown, .plainText]
        panel.nameFieldStringValue = title.replacingOccurrences(of: "/", with: "-") + " notes.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let count = try AnnotationExporter.export(
                document,
                title: title,
                format: url.pathExtension.lowercased() == "txt" ? .plainText : .markdown,
                to: url
            )
            onStatus?("Exported \(count) annotation\(count == 1 ? "" : "s")")
        } catch {
            NSAlert.presentWarning(title: "Could Not Export Notes", message: error.localizedDescription)
        }
    }

    /// Lets the user drag out a rectangle, then passes on its page and page coordinates.
    func pickRegion(hint: String, then use: @escaping (PDFPage, CGRect) -> Void) {
        hideSelectionBar()
        endRegionPicking()
        let picker = RegionPickerView(frame: pdfView.frame)
        picker.autoresizingMask = [.width, .height]
        picker.onFinish = { [weak self] region in
            guard let self else { return }
            let viewRect = region.map { self.pdfView.convert($0, from: self.regionPicker) }
            self.endRegionPicking()
            guard let viewRect,
                  let page = self.pdfView.page(for: CGPoint(x: viewRect.midX, y: viewRect.midY), nearest: true)
            else { return }
            let rect = self.pdfView.convert(viewRect, to: page)
                .standardized
                .intersection(page.bounds(for: .cropBox).standardized)
            guard rect.width >= 4, rect.height >= 4 else { return }
            use(page, rect)
        }
        container.addSubview(picker)
        pdfView.window?.makeFirstResponder(picker)
        regionPicker = picker
        onStatus?(hint)
    }

    private func endRegionPicking() {
        guard let picker = regionPicker else { return }
        regionPicker = nil
        picker.removeFromSuperview()
        pdfView.window?.makeFirstResponder(pdfView)
    }

    private func lookUpSelection() {
        guard let selection = userSelection, let page = selection.pages.first,
              let text = selection.attributedString
        else { return }
        let bounds = pdfView.convert(selection.bounds(for: page), from: page)
        pdfView.showDefinition(for: text, at: CGPoint(x: bounds.minX, y: bounds.minY))
        hideSelectionBar()
    }

    // MARK: - Undoable changes

    typealias Placement = (page: PDFPage, annotation: PDFAnnotation)

    func add(_ placements: [Placement], actionName: String) {
        guard !placements.isEmpty else { return }
        for (page, annotation) in placements {
            page.addAnnotation(annotation)
        }
        registerUndo(actionName) { $0.remove(placements, actionName: actionName) }
        changed(placements.map(\.page))
    }

    func remove(_ placements: [Placement], actionName: String) {
        guard !placements.isEmpty else { return }
        for (page, annotation) in placements {
            page.removeAnnotation(annotation)
        }
        registerUndo(actionName) { $0.add(placements, actionName: actionName) }
        changed(placements.map(\.page))
    }

    /// Forgets earlier changes, which refer to pages that are about to be replaced.
    func forgetUndoHistory() {
        pdfView.window?.undoManager?.removeAllActions(withTarget: self)
    }

    private func registerUndo(_ actionName: String, _ undo: @escaping @MainActor (AnnotationController) -> Void) {
        guard let undoManager = pdfView.window?.undoManager else { return }
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { undo(target) }
        }
        undoManager.setActionName(actionName)
    }

    private func changed(_ pages: [PDFPage]) {
        for page in pages {
            pdfView.annotationsChanged(on: page)
        }
        onChange?(pages)
    }

    private func canAnnotate() -> Bool {
        guard let document = pdfView.document, !document.isLocked, document.allowsCommenting else {
            onStatus?("This PDF does not allow annotations")
            NSSound.beep()
            return false
        }
        return true
    }

    private func askForNote(title: String, initialText: String) -> String? {
        let field = NSTextField(wrappingLabelWithString: initialText)
        field.isEditable = true
        field.isBezeled = true
        field.drawsBackground = true
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 90)
        field.setAccessibilityLabel("Note text")

        let alert = NSAlert()
        alert.messageText = title
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard NSAlert.present(alert) == .alertFirstButtonReturn else { return nil }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: - Selection bar

    /// The text the user selected, ignoring search hits.
    private var userSelection: PDFSelection? {
        guard let selection = pdfView.currentSelection,
              let page = selection.pages.first,
              selection.string?.isEmpty == false
        else { return nil }
        if let searchSelection,
           searchSelection.string == selection.string,
           searchSelection.bounds(for: page) == selection.bounds(for: page)
        {
            return nil
        }
        return selection
    }

    @objc private func selectionChanged(_ notification: Notification) {
        hideSelectionBar()
        guard userSelection != nil else { return }
        selectionBarTask = Task { [weak self] in
            // Wait for the drag to finish.
            repeat {
                try? await Task.sleep(for: .milliseconds(150))
            } while !Task.isCancelled && NSEvent.pressedMouseButtons & 1 != 0
            guard !Task.isCancelled else { return }
            self?.showSelectionBar()
        }
    }

    func hideSelectionBar() {
        selectionBarTask?.cancel()
        selectionBarTask = nil
        selectionBar.isHidden = true
    }

    private func showSelectionBar() {
        guard let selection = userSelection else { return }
        let rects = selection.pages
            .map { container.convert(pdfView.convert(selection.bounds(for: $0), from: $0), from: pdfView) }
            .map { $0.intersection(container.bounds) }
            .filter { !$0.isEmpty }
        guard let first = rects.first else { return }
        let target = rects.dropFirst().reduce(first) { $0.union($1) }

        let size = selectionBar.fittingSize
        let gap: CGFloat = 8
        let above = target.maxY + gap
        let y = above + size.height <= container.bounds.maxY ? above : target.minY - gap - size.height
        selectionBar.frame = NSRect(
            x: min(max(target.midX - size.width / 2, gap), max(gap, container.bounds.maxX - size.width - gap)),
            y: max(gap, y),
            width: size.width,
            height: size.height
        )
        // Added here, not at setup, so it always ends up in front of the page.
        container.addSubview(selectionBar)
        selectionBar.isHidden = false
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func run() {
        handler()
    }
}
