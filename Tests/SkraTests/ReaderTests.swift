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
}
