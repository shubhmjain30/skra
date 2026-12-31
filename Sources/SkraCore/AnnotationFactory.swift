import AppKit
import PDFKit

public enum HighlightColor: String, CaseIterable, Identifiable, Sendable {
    case yellow, green, blue, pink

    public var id: String { rawValue }

    public var rgba: RGBAColor {
        switch self {
        case .yellow: return RGBAColor(r: 1.0, g: 0.84, b: 0.25)
        case .green: return RGBAColor(r: 0.49, g: 0.85, b: 0.45)
        case .blue: return RGBAColor(r: 0.45, g: 0.73, b: 1.0)
        case .pink: return RGBAColor(r: 1.0, g: 0.55, b: 0.72)
        }
    }

    /// The preset closest to `color`, so highlights made in other apps can be filtered too.
    public static func nearest(to color: RGBAColor) -> HighlightColor {
        func distance(_ other: RGBAColor) -> Double {
            pow(color.r - other.r, 2) + pow(color.g - other.g, 2) + pow(color.b - other.b, 2)
        }
        return allCases.min { distance($0.rgba) < distance($1.rgba) } ?? .yellow
    }
}

public enum MarkupStyle: Equatable, Sendable {
    case highlight(HighlightColor)
    case underline
    case strikethrough
}

public enum AnnotationFactory {
    /// One standard markup annotation per page the selection touches, with a quad for each line.
    public static func markup(
        _ style: MarkupStyle,
        for selection: PDFSelection
    ) -> [(page: PDFPage, annotation: PDFAnnotation)] {
        let lines = selection.selectionsByLine()
        return selection.pages.compactMap { page in
            let rects = lines
                .filter { $0.pages.contains(page) }
                .map { $0.bounds(for: page) }
                .filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
            guard let first = rects.first else { return nil }
            let bounds = rects.dropFirst().reduce(first) { $0.union($1) }

            let type: PDFAnnotationSubtype
            let color: NSColor
            switch style {
            case .highlight(let preset):
                type = .highlight
                color = NSColor(srgbRed: preset.rgba.r, green: preset.rgba.g, blue: preset.rgba.b, alpha: 1)
            case .underline:
                type = .underline
                color = .systemBlue
            case .strikethrough:
                type = .strikeOut
                color = .systemRed
            }

            let annotation = PDFAnnotation(bounds: bounds, forType: type, withProperties: nil)
            annotation.color = color
            // PDFKit wants points relative to the bounds: top-left, top-right, bottom-left, bottom-right.
            annotation.quadrilateralPoints = rects.flatMap { rect -> [NSValue] in
                let r = rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
                return [
                    CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY),
                    CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                ].map { NSValue(point: $0) }
            }
            return (page, annotation)
        }
    }

    /// A sticky note whose icon sits just left of and above `point`, kept inside the page.
    public static func note(_ text: String, at point: CGPoint, on page: PDFPage) -> PDFAnnotation {
        let size: CGFloat = 20
        let box = page.bounds(for: .cropBox).standardized
        let origin = CGPoint(
            x: min(max(point.x - size, box.minX), box.maxX - size),
            y: min(max(point.y, box.minY), box.maxY - size)
        )
        let annotation = PDFAnnotation(
            bounds: CGRect(origin: origin, size: CGSize(width: size, height: size)),
            forType: .text,
            withProperties: nil
        )
        annotation.color = .systemYellow
        annotation.contents = text
        return annotation
    }

    /// Outlines a diagram so it is listed with the notes and exported as an image.
    public static func diagram(in rect: CGRect) -> PDFAnnotation {
        let annotation = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
        annotation.color = .systemBlue
        let border = PDFBorder()
        border.lineWidth = 1
        annotation.border = border
        return annotation
    }
}
