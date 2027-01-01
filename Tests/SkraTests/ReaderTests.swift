import AppKit
import PDFKit
@testable import Skra
import SkraCore
import Testing

/// Waits up to two seconds for work the app does in the background.
@MainActor
func eventually(_ condition: () -> Bool) async throws -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

extension AppTests {
    @Test("Trim Margins crops on screen, turns off cleanly, and never reaches the saved file")
    func marginTrimRoundTrip() async throws {
        let fixture = try DocumentFixture(pages: ["one", "two", "three", "four"])
        let controller = try await fixture.openOnScreen()
        let page = try #require(pdfView(of: controller).document?.page(at: 1))
        let original = page.bounds(for: .cropBox)

        controller.setMarginCropEnabled(true)
        #expect(try await eventually { page.bounds(for: .cropBox).width < original.width })
        #expect(controller.saveDocument())
        #expect(PDFDocument(url: fixture.fileURL)?.page(at: 1)?.bounds(for: .cropBox) == original)

        controller.setMarginCropEnabled(false)
        #expect(page.bounds(for: .cropBox) == original)
        controller.close()
    }

    @Test("After unlocking a password-protected PDF, search, thumbnails and the saved position work")
    func unlockedDocument() async throws {
        let fixture = try DocumentFixture(
            pages: ["alpha", "beta", "secret gamma"],
            options: [kCGPDFContextUserPassword: "pw", kCGPDFContextOwnerPassword: "owner"]
        )
        let fingerprint = try fixture.open().fingerprint
        try fixture.store.saveReadingState(ReadingState(fingerprint: fingerprint, pageIndex: 2, pointY: 792))

        let controller = try await fixture.openOnScreen()
        controller.flushReadingStateSync()
        #expect(controller.readingState.pageIndex == 2)
        #expect(!controller.saveDocument())

        #expect(try pdfView(of: controller).document?.unlock(withPassword: "pw") == true)
        try await Task.sleep(for: .milliseconds(200))
        controller.flushReadingStateSync()
        #expect(controller.readingState.pageIndex == 2)

        controller.openSearchBar()
        controller.searchModel.queryText = "gamma"
        controller.searchModel.onQueryChanged?()
        #expect(try await eventually { controller.hasSearchMatches })

        await controller.sidebarModel.loadThumbnail(for: 2)
        let thumbnail = try #require(controller.sidebarModel.thumbnails[2]?.tiffRepresentation)
        let pixels = try #require(NSBitmapImageRep(data: thumbnail))
        let hasInk = (0..<pixels.pixelsWide).contains { x in
            (0..<pixels.pixelsHigh).contains { y in
                (pixels.colorAt(x: x, y: y)?.brightnessComponent ?? 1) < 0.8
            }
        }
        #expect(hasInk)
        controller.close()
    }

    @Test("Stopping in the gap above a page remembers that page")
    func positionInPageGap() async throws {
        let fixture = try DocumentFixture(pages: ["a", "b", "c", "d", "e"])
        let controller = try await fixture.openOnScreen()
        let view = try pdfView(of: controller)
        let clip = try #require(view.internalScrollView?.contentView)
        let target = try #require(view.document?.page(at: 3))
        view.go(to: target)
        // Put the top of the window in the gap, nearer to the page before.
        let gap = view.pageBreakMargins.top + view.pageBreakMargins.bottom
        let edge = CGPoint(x: 0, y: target.bounds(for: .cropBox).maxY + gap * 0.8)
        func distance() -> CGFloat {
            let top = CGPoint(x: 0, y: view.isFlipped ? view.bounds.minY : view.bounds.maxY)
            return clip.convert(view.convert(edge, from: target), from: view).y - clip.convert(top, from: view).y
        }
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: clip.bounds.minY + distance()))
        #expect(abs(distance()) <= 1)
        #expect(view.captureTopLeftScrollPosition()?.pageIndex == 3)
        controller.close()
    }

    @Test("The bars and scroll bars match the page, whatever the Mac's appearance")
    func barsMatchPage() async throws {
        let fixture = try DocumentFixture()
        let controller = try await fixture.openOnScreen()
        let view = try pdfView(of: controller)
        defer {
            NSApp.appearance = nil
            controller.close()
        }
        for mac in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: mac)
            for theme in ColorTheme.allCases {
                controller.setThemeOverride(theme)
                let bars = try #require(view.superview).subviews.filter { $0 !== view }
                #expect(bars.count >= 2)
                for bar in bars {
                    #expect(bar.effectiveAppearance.name == (theme == .dark ? .darkAqua : .aqua))
                }
                // Dark inverts this white page, and its scroll bars with it.
                #expect(view.effectiveAppearance.name == .aqua)
            }
        }
    }

    @Test("The command palette matches the page, whatever the Mac's appearance")
    func paletteMatchesPage() async throws {
        let fixture = try DocumentFixture()
        let controller = try await fixture.openOnScreen()
        NSApp.appearance = NSAppearance(named: .darkAqua)
        defer {
            NSApp.appearance = nil
            controller.close()
        }
        for theme in [ColorTheme.light, .dark] {
            let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
            controller.setThemeOverride(theme)
            controller.openCommandPalette()
            let palette = try #require(NSApp.windows.first {
                $0.isVisible && !before.contains(ObjectIdentifier($0)) && $0 is NSPanel
            })
            #expect(palette.effectiveAppearance.name == (theme == .dark ? .darkAqua : .aqua))
            palette.orderOut(nil)
        }
    }
}
