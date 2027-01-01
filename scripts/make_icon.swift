// Draws Resources/AppIcon.icns and Resources/icon.png. Run from the project root: swift scripts/make_icon.swift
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

    NSGradient(starting: color(0x3A4254), ending: color(0x0E1119))!.draw(
        in: NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185),
        angle: -90
    )

    // Fanned parchment pages, back to front. Three blur together below 64 pixels, so small sizes get two.
    let small = pixels < 64
    let pages: [(angle: CGFloat, opacity: CGFloat)] = small ? [(18, 0.5), (-10, 1)] : [(26, 0.28), (8, 0.55), (-10, 1)]
    for page in pages {
        NSGraphicsContext.saveGraphicsState()
        let fan = NSAffineTransform()
        fan.translateX(by: small ? 554 : 568, yBy: 296)
        fan.rotate(byDegrees: page.angle)
        fan.concat()
        color(0xFBF0D9).withAlphaComponent(page.opacity).setFill()
        NSBezierPath(roundedRect: NSRect(x: -165, y: 0, width: 330, height: 480), xRadius: 46, yRadius: 46).fill()
        NSGraphicsContext.restoreGraphicsState()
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
try drawIcon(pixels: 256).write(to: URL(fileURLWithPath: "Resources/icon.png"))
let iconutil = try Process.run(
    URL(fileURLWithPath: "/usr/bin/iconutil"),
    arguments: ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
)
iconutil.waitUntilExit()
exit(iconutil.terminationStatus)
