import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

public enum AnnotationExporter {
    public enum Format: Sendable {
        case markdown
        case plainText
    }

    /// Writes every annotation in `document` to `url`. Markdown also gets its diagrams as PNG files in a
    /// folder next to it. Returns how many annotations were written.
    @discardableResult
    public static func export(
        _ document: PDFDocument,
        title: String,
        format: Format,
        to url: URL
    ) throws -> Int {
        let items = PDFAnnotationExtractor.extract(from: document)
        var imageLinks: [String: String] = [:]

        let diagrams = items.filter { $0.subtype == "Square" }
        if format == .markdown, !diagrams.isEmpty {
            let folderName = url.deletingPathExtension().lastPathComponent + "-images"
            let folder = url.deletingLastPathComponent().appendingPathComponent(folderName, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (index, item) in diagrams.enumerated() {
                guard let page = document.page(at: item.pageIndex) else { continue }
                let fileName = "diagram-\(index + 1)-page-\(item.pageIndex + 1).png"
                let image = try PDFPageRenderer.renderRegion(of: page, rect: item.bounds)
                try writePNG(image, to: folder.appendingPathComponent(fileName))
                imageLinks[item.id] = "\(folderName)/\(fileName)"
            }
        }

        let text = text(
            title: title,
            items: items,
            outline: PDFOutlineExtractor.extract(from: document),
            format: format,
            imageLinks: imageLinks
        )
        try text.write(to: url, atomically: true, encoding: .utf8)
        return items.count
    }

    /// Annotations grouped by chapter and page, top of the page first.
    public static func text(
        title: String,
        items: [ExtractedAnnotationItem],
        outline: [OutlineItem],
        format: Format,
        imageLinks: [String: String] = [:]
    ) -> String {
        let isMarkdown = format == .markdown
        let chapters = outline.sorted {
            ($0.pageIndex, $0.preOrderIndex) < ($1.pageIndex, $1.preOrderIndex)
        }
        func clean(_ text: String) -> String {
            let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return isMarkdown ? escapeMarkdown(line) : line
        }
        func heading(_ level: Int, _ text: String) -> String {
            isMarkdown ? String(repeating: "#", count: level) + " " + text : text
        }

        var blocks = [heading(1, clean(title))]
        var currentChapter: String?
        let pages = Dictionary(grouping: items, by: \.pageIndex)
        for pageIndex in pages.keys.sorted() {
            let chapter = ReadingProgressCalculator.chapterTitle(
                fromSortedItems: chapters,
                currentPageIndex: pageIndex
            )
            if let chapter, chapter != currentChapter {
                blocks.append(heading(2, clean(chapter)))
            }
            currentChapter = chapter
            blocks.append(heading(3, "Page \(pageIndex + 1)"))

            for item in pages[pageIndex, default: []].sorted(by: { $0.bounds.maxY > $1.bounds.maxY }) {
                let note = item.excerpt == item.coveredText ? "" : clean(item.excerpt)
                if !item.coveredText.isEmpty {
                    blocks.append(isMarkdown ? "> \(clean(item.coveredText))" : "“\(clean(item.coveredText))”")
                } else if let link = imageLinks[item.id] {
                    let path = link.addingPercentEncoding(withAllowedCharacters: linkCharacters) ?? link
                    blocks.append("![Diagram on page \(pageIndex + 1)](\(path))")
                } else if note.isEmpty {
                    blocks.append("[\(item.typeLabel)]")
                }
                if !note.isEmpty {
                    blocks.append(isMarkdown ? "**\(item.typeLabel):** \(note)" : "\(item.typeLabel): \(note)")
                }
            }
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    private static let linkCharacters = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "()"))

    private static func escapeMarkdown(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"([\\`*_\[\]<>#])"#,
            with: #"\\$1"#,
            options: .regularExpression
        )
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else {
            throw SkraError.saveFailed(path: url.path, reason: "Could not create the image file")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw SkraError.saveFailed(path: url.path, reason: "Could not write the image file")
        }
    }
}
