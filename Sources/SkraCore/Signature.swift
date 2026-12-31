import AppKit
import PDFKit

/// A drawn signature, kept as pen strokes so it stays sharp at any size.
public struct Signature: Codable, Equatable, Sendable {
    public let strokes: [[CGPoint]]

    /// Returns `nil` if nothing was drawn.
    public init?(strokes: [[CGPoint]]) {
        let drawn = strokes.filter { $0.count > 1 }
        guard !drawn.isEmpty else { return nil }
        self.strokes = drawn
    }

    var bounds: CGRect {
        let points = strokes.joined()
        let xs = points.map(\.x), ys = points.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else {
            return .zero
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// A standard ink annotation, scaled to fit inside `rect` and centered.
    public func annotation(in rect: CGRect) -> PDFAnnotation {
        let source = bounds
        let inset: CGFloat = 2
        let target = rect.insetBy(dx: inset, dy: inset)
        let scale = min(target.width / max(source.width, 1), target.height / max(source.height, 1))
        let offset = CGPoint(
            x: inset + (target.width - source.width * scale) / 2,
            y: inset + (target.height - source.height * scale) / 2
        )

        let annotation = PDFAnnotation(bounds: rect, forType: .ink, withProperties: nil)
        annotation.color = .black
        let border = PDFBorder()
        border.lineWidth = 1.5
        annotation.border = border
        for stroke in strokes {
            let path = NSBezierPath()
            for (index, point) in stroke.enumerated() {
                let placed = CGPoint(
                    x: offset.x + (point.x - source.minX) * scale,
                    y: offset.y + (point.y - source.minY) * scale
                )
                index == 0 ? path.move(to: placed) : path.line(to: placed)
            }
            annotation.add(path)
        }
        return annotation
    }

    public static func load(from url: URL) -> Signature? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Signature.self, from: data)
    }

    /// Saves the signature so that only the current user can read it.
    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
