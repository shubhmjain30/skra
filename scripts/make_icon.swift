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
    func fill(_ hex: Int, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
        color(hex).setFill()
        NSRect(x: x, y: y, width: width, height: height).fill()
    }
    let light = 0xFBF6EA, dark = 0x232328

    NSGradient(starting: color(0xD9B679), ending: color(0xB98F4E))!.draw(
        in: NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185),
        angle: -90
    )

    // A page that is light on one side and dark on the other, with lines of text that swap color.
    // At 16 pixels there is no room for lines, and the edges have to fall on whole pixels.
    let tiny = pixels < 32
    let page = tiny ? NSRect(x: 256, y: 192, width: 512, height: 640) : NSRect(x: 296, y: 232, width: 432, height: 560)
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(roundedRect: page, xRadius: 36, yRadius: 36).addClip()
    fill(light, page.minX, page.minY, 512 - page.minX, page.height)
    fill(dark, 512, page.minY, page.maxX - 512, page.height)
    NSGraphicsContext.restoreGraphicsState()
    // Three lines blur together below 64 pixels, so small sizes get two thicker ones.
    let lines: [(y: CGFloat, height: CGFloat, end: CGFloat)] =
        tiny ? [] : pixels < 64 ? [(480, 64, 664), (352, 64, 664)] : [(544, 40, 664), (444, 40, 664), (344, 40, 584)]
    for line in lines {
        fill(dark, 360, line.y, 152, line.height)
        fill(light, 512, line.y, line.end - 512, line.height)
    }

    let mark = tiny ? NSRect(x: 576, y: 576, width: 128, height: 256) : NSRect(x: 596, y: 632, width: 72, height: 160)
    let bookmark = NSBezierPath()
    bookmark.move(to: NSPoint(x: mark.minX, y: mark.maxY))
    bookmark.line(to: NSPoint(x: mark.maxX, y: mark.maxY))
    bookmark.line(to: NSPoint(x: mark.maxX, y: mark.minY))
    if !tiny { bookmark.line(to: NSPoint(x: mark.midX, y: mark.minY + 32)) }
    bookmark.line(to: NSPoint(x: mark.minX, y: mark.minY))
    color(0xFFD640).setFill()
    bookmark.fill()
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
