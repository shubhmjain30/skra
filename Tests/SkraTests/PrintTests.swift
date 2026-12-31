import AppKit
import PDFKit
@testable import Skra
import SkraCore
import Testing

extension AppTests {
    @Test("Printing includes every page and unsaved highlights")
    func printing() async throws {
        let fixture = try DocumentFixture(pages: ["first page", "second page"])
        let controller = try await fixture.openOnScreen()
        let view = try pdfView(of: controller)
        let page = try #require(view.document?.page(at: 0))
        view.setCurrentSelection(page.selection(for: NSRange(location: 0, length: 5)), animate: false)
        controller.annotations.markUpSelection(.highlight(.green))

        let output = fixture.directory.appendingPathComponent("printed.pdf")
        let info = NSPrintInfo(dictionary: [
            .jobDisposition: NSPrintInfo.JobDisposition.save,
            .jobSavingURL: output,
        ])
        let operation = try #require(controller.makePrintOperation(printInfo: info))
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        #expect(operation.run())

        let printed = try #require(PDFDocument(url: output))
        #expect(printed.pageCount == 2)
        #expect(printed.string?.contains("second page") == true)
        let image = try PDFPageRenderer.renderRegion(
            of: try #require(printed.page(at: 0)), rect: CGRect(x: 0, y: 0, width: 612, height: 792), scale: 1
        )
        let bitmap = NSBitmapImageRep(cgImage: image)
        let hasGreen = (0..<bitmap.pixelsWide).contains { x in
            (0..<bitmap.pixelsHigh).contains { y in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return color.greenComponent > color.redComponent + 0.15 && color.greenComponent > color.blueComponent + 0.15
            }
        }
        #expect(hasGreen)
        controller.close()
    }
}
