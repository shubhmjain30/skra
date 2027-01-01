import AppKit
import IOSurface
import PDFKit
@testable import Skra
import SkraCore
import Testing

extension AppTests {
    private static let photo = CGRect(x: 100, y: 500, width: 200, height: 100)

    /// Three pages, each with a solid red picture at `photo`.
    private func writePhotoPDF(to url: URL) throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmap = try #require(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        bitmap.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let image = try #require(bitmap.makeImage())
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        for _ in 0..<3 {
            context.beginPDFPage(nil)
            context.draw(image, in: Self.photo)
            context.endPDFPage()
        }
        context.closePDF()
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(condition())
    }

    @Test("Photos are drawn in their own colors where the page shows them", arguments: [0, 90, 180, 270])
    func photoImage(rotation: Int) throws {
        let fixture = try DocumentFixture()
        try writePhotoPDF(to: fixture.fileURL)
        let document = try #require(PDFDocument(url: fixture.fileURL))
        let page = try #require(document.page(at: 0))
        page.rotation = rotation
        let size = rotation % 180 == 0 ? CGSize(width: 1224, height: 1584) : CGSize(width: 1584, height: 1224)
        let result = try #require(PDFPageRenderer.renderPhotos(of: page, rects: [Self.photo], pagePixelSize: size))

        let expected: CGRect = switch rotation {
        case 90: CGRect(x: 500, y: 312, width: 100, height: 200)
        case 180: CGRect(x: 312, y: 192, width: 200, height: 100)
        case 270: CGRect(x: 192, y: 100, width: 100, height: 200)
        default: Self.photo
        }
        #expect(abs(result.region.minX * size.width / 2 - expected.minX) < 1)
        #expect(abs(result.region.minY * size.height / 2 - expected.minY) < 1)
        #expect(result.surface.width == Int(expected.width) * 2)
        #expect(result.surface.height == Int(expected.height) * 2)

        result.surface.lock(options: .readOnly, seed: nil)
        defer { result.surface.unlock(options: .readOnly, seed: nil) }
        let middle = result.surface.baseAddress
            + result.surface.height / 2 * result.surface.bytesPerRow + result.surface.width / 2 * 4
        let bgra = (0..<4).map { middle.load(fromByteOffset: $0, as: UInt8.self) }
        #expect(bgra[0] < 30 && bgra[1] < 60 && bgra[2] > 220 && bgra[3] == 255, "\(bgra)")
    }

    @Test("In Dark mode, photos stay on their pages while scrolling and zooming")
    func photoOverlay() async throws {
        let fixture = try DocumentFixture()
        try writePhotoPDF(to: fixture.fileURL)
        let controller = try await fixture.openOnScreen()
        let view = try pdfView(of: controller)
        let overlay = view.photoOverlayView
        #expect(overlay.shownPhotoFrames.isEmpty)
        controller.executePaletteAction(.themeDark)

        func expectPhotosInPlace() async throws {
            try await waitUntil { overlay.isUpToDate }
            let expected = view.visiblePages
                .map { overlay.convert(view.convert(Self.photo, from: $0), from: view) }
                .filter(overlay.bounds.intersects)
                .sorted { $0.minY < $1.minY }
            let shown = overlay.shownPhotoFrames.sorted { $0.minY < $1.minY }
            #expect(shown.count == expected.count && !shown.isEmpty)
            for (a, b) in zip(shown, expected) {
                #expect(abs(a.minX - b.minX) < 1.5 && abs(a.minY - b.minY) < 1.5, "\(a) \(b)")
                #expect(abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2, "\(a) \(b)")
            }
        }
        try await expectPhotosInPlace()

        let clip = try #require(view.internalScrollView?.contentView)
        let flipped = view.internalScrollView?.documentView?.isFlipped == true
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + (flipped ? 130 : -130)))
        try await expectPhotosInPlace()
        view.scaleFactor *= 1.4
        try await expectPhotosInPlace()

        view.autoScales = true
        controller.executePaletteAction(.modeSingle)
        view.goToNextPage(nil)
        try await expectPhotosInPlace()
        #expect(overlay.shownPhotoFrames.count == 1)

        controller.executePaletteAction(.themeLight)
        #expect(overlay.shownPhotoFrames.isEmpty)
        controller.close()
    }

    @Test("In Dark mode, white pages are inverted and already dark pages are not")
    func darkPages() async throws {
        let fixture = try DocumentFixture()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try #require(CGContext(fixture.fileURL as CFURL, mediaBox: &box, nil))
        for gray in [1.0, 1, 1, 1, 0.05] {
            context.beginPDFPage(nil)
            context.setFillColor(gray: gray, alpha: 1)
            context.fill(box)
            context.endPDFPage()
        }
        context.closePDF()
        let controller = try await fixture.openOnScreen()
        controller.executePaletteAction(.themeDark)
        let view = try pdfView(of: controller)
        func isInverted() -> Bool { view.internalScrollView?.contentFilters.isEmpty == false }
        #expect(isInverted())
        view.go(to: try #require(view.document?.page(at: 4)))
        try await waitUntil { !isInverted() }
        view.go(to: try #require(view.document?.page(at: 0)))
        try await waitUntil(isInverted)
        controller.flushReadingStateSync()
        view.go(to: try #require(view.document?.page(at: 4)))
        try await waitUntil { !isInverted() }
        controller.flushReadingStateSync()
        controller.close()

        // Reopening on the dark page must get it right at once.
        let reopened = try await fixture.openOnScreen()
        let reopenedView = try pdfView(of: reopened)
        let shown = try #require(reopenedView.currentPage)
        #expect(reopenedView.document?.index(for: shown) == 4)
        #expect(reopenedView.internalScrollView?.contentFilters.isEmpty == true)
        reopened.close()
    }

    @Test("The time left appears shortly after opening")
    func timeLeft() async throws {
        let fixture = try DocumentFixture(pages: ["one two three", "four five", "six seven"])
        let controller = try await fixture.openOnScreen()
        try await waitUntil { controller.overlayModel.progressSnapshot?.estimatedMinutesRemaining == 1 }
        controller.close()
    }
}
