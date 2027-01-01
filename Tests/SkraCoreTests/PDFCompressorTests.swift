import CoreGraphics
import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("PDFCompressor tests")
struct PDFCompressorTests {
    /// A linked PDF whose second page is a noisy 1200 by 900 picture shown 4 inches wide.
    private func photoDocument() throws -> PDFDocument {
        var pixels = [UInt8](repeating: 255, count: 1200 * 900 * 4)
        var seed: UInt32 = 1
        for index in pixels.indices where index % 4 != 3 {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            pixels[index] = UInt8(seed >> 26) + UInt8(index / 4 % 1200 / 7)
        }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmap = try #require(CGContext(
            data: &pixels, width: 1200, height: 900, bitsPerComponent: 8, bytesPerRow: 4800, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(bitmap.makeImage())
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.draw(image, in: CGRect(x: 100, y: 300, width: 288, height: 216))
        context.endPDFPage()
        context.closePDF()

        let photo = try #require(PDFDocument(data: data as Data))
        let document = try #require(PDFDocument(data: linkedPDF(pageCount: 3)))
        document.replacePage(at: 1, with: try #require(photo.page(at: 0)))
        let combined = try #require(document.dataRepresentation())
        return try #require(PDFDocument(data: combined))
    }

    @Test("Stronger presets make smaller files, keeping text, outline and links")
    func presets() throws {
        let document = try photoDocument()
        let original = try #require(document.dataRepresentation()).count
        let sizes = try CompressionPreset.allCases.map { preset in
            let data = try PDFCompressor.compress(document, preset: preset)
            let result = try #require(PDFDocument(data: data))
            #expect(result.page(at: 0)?.string == "Page 1 text")
            #expect(result.outlineRoot?.numberOfChildren == 3)
            #expect(result.page(at: 0)?.annotations.first?.destination?.page.map(result.index(for:)) == 2)
            return data.count
        }
        #expect(sizes[0] < sizes[1])
        #expect(sizes[1] < sizes[2])
        #expect(sizes[2] < original)
    }

    @Test("Compressing keeps password protection")
    func encrypted() throws {
        let document = try photoDocument()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("skra-enc-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        document.write(to: url, withOptions: [.userPasswordOption: "pw", .ownerPasswordOption: "owner"])
        let locked = try #require(PDFDocument(url: url))
        #expect(locked.isLocked)
        #expect(locked.unlock(withPassword: "pw"))
        let data = try PDFCompressor.compress(locked, preset: .screen)
        #expect(PDFDocument(data: data)?.isLocked == true)
    }
}
