import CoreGraphics
import Foundation
import PDFKit

public struct ExtractedAnnotationItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let pageIndex: Int
    public let subtype: String
    public let excerpt: String
    public let bounds: CGRect
    public let colorRGBA: RGBAColor?
    /// The marked text, for highlights, underlines and strikethroughs.
    public let coveredText: String
    /// Position in the page's `annotations` array.
    public let annotationIndex: Int

    public init(
        id: String,
        pageIndex: Int,
        subtype: String,
        excerpt: String,
        bounds: CGRect,
        colorRGBA: RGBAColor? = nil,
        coveredText: String = "",
        annotationIndex: Int = 0
    ) {
        self.coveredText = coveredText
        self.annotationIndex = annotationIndex
        self.id = id
        self.pageIndex = pageIndex
        self.subtype = subtype
        self.excerpt = excerpt
        self.bounds = bounds
        self.colorRGBA = colorRGBA
    }

    public var typeLabel: String {
        PDFAnnotationExtractor.friendlyLabel(for: subtype)
    }
}

public enum PDFAnnotationExtractor {
    private static let ignoredTypes: Set<String> = [
        "", "Link", "Popup", "Widget", "TrapNet", "PrinterMark", "Watermark"
    ]
    private static let markupTypes: Set<String> = [
        "Highlight", "Underline", "StrikeOut", "Squiggly"
    ]

    public static func extract(from document: PDFDocument) -> [ExtractedAnnotationItem] {
        let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)
        var results: [ExtractedAnnotationItem] = []

        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else { continue }
            for (annotIndex, annotation) in page.annotations.enumerated() {
                let rawType = (annotation.type ?? "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !ignoredTypes.contains(rawType) else { continue }

                let rawBounds = annotation.bounds.standardized
                let safeBounds: CGRect = (
                    !rawBounds.isNull
                    && rawBounds.origin.x.isFinite
                    && rawBounds.origin.y.isFinite
                    && rawBounds.size.width.isFinite
                    && rawBounds.size.height.isFinite
                ) ? rawBounds : .zero

                let contents = (annotation.contents ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let covered = markupTypes.contains(rawType)
                    ? coveredText(of: annotation, bounds: safeBounds, on: page)
                    : ""
                let excerpt = contents.isEmpty ? covered : contents

                let colorRGBA = extractSRGBColor(from: annotation, colorSpace: srgbSpace)

                results.append(
                    ExtractedAnnotationItem(
                        id: "annot-\(pageIndex)-\(annotIndex)",
                        pageIndex: pageIndex,
                        subtype: rawType,
                        excerpt: excerpt,
                        bounds: safeBounds,
                        colorRGBA: colorRGBA,
                        coveredText: covered,
                        annotationIndex: annotIndex
                    )
                )
            }
        }
        return results
    }

    /// Text under the marked lines only: the overall bounds would also take in unmarked words.
    private static func coveredText(of annotation: PDFAnnotation, bounds: CGRect, on page: PDFPage) -> String {
        let points = (annotation.quadrilateralPoints ?? []).map(\.pointValue)
        var rects = stride(from: 0, to: points.count - points.count % 4, by: 4).map { start in
            let quad = points[start..<(start + 4)]
            let xs = quad.map(\.x), ys = quad.map(\.y)
            return CGRect(
                x: xs.min()! + bounds.minX,
                y: ys.min()! + bounds.minY,
                width: xs.max()! - xs.min()!,
                height: ys.max()! - ys.min()!
            )
        }
        if rects.isEmpty {
            rects = [bounds]
        } else {
            // Neighbouring lines can overlap a quad's edges.
            rects = rects.map { $0.insetBy(dx: 0, dy: $0.height * 0.25) }
        }
        return rects
            .filter { !$0.isEmpty }
            .compactMap { page.selection(for: $0)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    public static func friendlyLabel(for subtype: String) -> String {
        switch subtype {
        case "Highlight": return "Highlight"
        case "Underline": return "Underline"
        case "StrikeOut": return "Strikethrough"
        case "Squiggly": return "Squiggly"
        case "Text": return "Note"
        case "FreeText": return "Text Note"
        case "Ink": return "Drawing"
        case "Square": return "Rectangle"
        case "Circle": return "Circle"
        case "Line": return "Line"
        case "Stamp": return "Stamp"
        case "Caret": return "Caret"
        case "Redact": return "Redaction"
        default: return subtype
        }
    }

    private static func extractSRGBColor(
        from annotation: PDFAnnotation,
        colorSpace: CGColorSpace?
    ) -> RGBAColor? {
        guard let colorSpace else { return nil }
        let cgColor = annotation.color.cgColor
        guard let converted = cgColor.converted(
            to: colorSpace,
            intent: .defaultIntent,
            options: nil
        ),
            let components = converted.components,
            components.count >= 3
        else {
            return nil
        }
        let alpha = components.count >= 4 ? Double(components[3]) : Double(converted.alpha)
        return RGBAColor(
            r: Double(components[0]),
            g: Double(components[1]),
            b: Double(components[2]),
            a: alpha
        )
    }
}
