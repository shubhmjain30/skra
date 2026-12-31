import CoreGraphics
import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("AnnotationExporter tests")
struct AnnotationExporterTests {
    private func item(
        _ id: String, page: Int, y: CGFloat = 0, _ subtype: String, covered: String = "", note: String = ""
    ) -> ExtractedAnnotationItem {
        ExtractedAnnotationItem(
            id: id, pageIndex: page, subtype: subtype, excerpt: note.isEmpty ? covered : note,
            bounds: CGRect(x: 0, y: y, width: 10, height: 10), coveredText: covered
        )
    }

    @Test("Groups by chapter and page in reading order, and escapes Markdown")
    func grouping() {
        let items = [
            item("low", page: 1, y: 100, "Text", note: "a *note*\nhere"),
            item("high", page: 1, y: 500, "Highlight", covered: "marked text", note: "why"),
            item("diagram", page: 3, "Square"),
        ]
        let outline = [
            OutlineItem(id: "2", title: "Two", pageIndex: 2, depth: 1, preOrderIndex: 1),
            OutlineItem(id: "1", title: "One", pageIndex: 0, depth: 1, preOrderIndex: 0),
        ]
        #expect(AnnotationExporter.text(
            title: "Book", items: items, outline: outline, format: .markdown,
            imageLinks: ["diagram": "my notes-images/d (1).png"]
        ) == """
        # Book

        ## One

        ### Page 2

        > marked text

        **Highlight:** why

        **Note:** a \\*note\\* here

        ## Two

        ### Page 4

        ![Diagram on page 4](my%20notes-images/d%20%281%29.png)

        """)
        let plain = AnnotationExporter.text(title: "Book", items: items, outline: outline, format: .plainText)
        #expect(plain.contains("“marked text”\n\nHighlight: why\n\nNote: a *note* here"))
        #expect(plain.contains("[Diagram]"))
    }

    @Test("Markdown export writes diagrams next to the file, plain text writes only the file")
    func files() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skra-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let document = PDFDocument()
        let page = PDFPage()
        document.insert(page, at: 0)
        page.addAnnotation(AnnotationFactory.diagram(in: CGRect(x: 50, y: 50, width: 100, height: 80)))

        try AnnotationExporter.export(document, title: "T", format: .plainText, to: dir.appendingPathComponent("a.txt"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["a.txt"])

        let count = try AnnotationExporter.export(
            document, title: "T", format: .markdown, to: dir.appendingPathComponent("b.md")
        )
        #expect(count == 1)
        let image = dir.appendingPathComponent("b-images/diagram-1-page-1.png")
        #expect(FileManager.default.fileExists(atPath: image.path))
        #expect(try String(contentsOf: dir.appendingPathComponent("b.md"), encoding: .utf8)
            .contains("(b-images/diagram-1-page-1.png)"))
    }
}
