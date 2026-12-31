import AppKit

/// Covers the page while the user drags out a rectangle. Escape cancels.
@MainActor
final class RegionPickerView: NSView {
    /// Receives the rectangle in this view's coordinates, or `nil` when cancelled.
    var onFinish: ((NSRect?) -> Void)?
    private var start: NSPoint?
    private var region: NSRect = .zero

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        region = .zero
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let point = convert(event.locationInWindow, from: nil)
        region = NSRect(
            x: min(start.x, point.x),
            y: min(start.y, point.y),
            width: abs(point.x - start.x),
            height: abs(point.y - start.y)
        ).intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        // A plain click is not a region: keep waiting for a drag.
        guard region.width >= 8, region.height >= 8 else {
            region = .zero
            needsDisplay = true
            return
        }
        onFinish?(region)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onFinish?(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    // Scrolling would move the page out from under the rectangle.
    override func scrollWheel(with event: NSEvent) {}

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.2).setFill()
        bounds.fill()
        guard !region.isEmpty else { return }
        NSColor.clear.setFill()
        region.fill(using: .copy)
        NSColor.controlAccentColor.setStroke()
        let border = NSBezierPath(rect: region.insetBy(dx: 0.5, dy: 0.5))
        border.lineWidth = 1.5
        border.stroke()
    }
}
