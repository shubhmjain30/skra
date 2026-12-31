// Draws Resources/AppIcon.icns. Run from the project root: swift scripts/make_icon.swift
import AppKit

func drawIcon(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = CGFloat(pixels) / 1024
    NSGraphicsContext.current!.cgContext.scaleBy(x: scale, y: scale)

    func color(_ hex: Int) -> NSColor {
        NSColor(
            srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1
        )
    }
    func rounded(_ rect: NSRect, _ radius: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    }

    NSGradient(starting: color(0x34343C), ending: color(0x1A1A1E))!
        .draw(in: rounded(NSRect(x: 100, y: 100, width: 824, height: 824), 185), angle: -90)

    // A sheet of parchment with one highlighted line, between two scroll rods.
    color(0xF4ECD8).setFill()
    NSRect(x: 312, y: 262, width: 400, height: 500).fill()
    color(0xFFD640).setFill()
    rounded(NSRect(x: 356, y: 520, width: 312, height: 52), 10).fill()
    color(0x2B2318).withAlphaComponent(0.75).setFill()
    for (y, width) in [(642, 312), (537, 280), (440, 312), (348, 200)] as [(CGFloat, CGFloat)] {
        rounded(NSRect(x: 356, y: y, width: width, height: 20), 10).fill()
    }
    color(0xC9A66B).setFill()
    for y in [230, 730] as [CGFloat] {
        rounded(NSRect(x: 262, y: y, width: 500, height: 64), 32).fill()
    }
    return rep.representation(using: .png, properties: [:])!
}

let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("Skra-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }
for size in [16, 32, 128, 256, 512] {
    try drawIcon(pixels: size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try drawIcon(pixels: size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let iconutil = try Process.run(
    URL(fileURLWithPath: "/usr/bin/iconutil"),
    arguments: ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
)
iconutil.waitUntilExit()
exit(iconutil.terminationStatus)
