import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("Signature tests")
struct SignatureTests {
    private let strokes = [[CGPoint(x: 10, y: 10), CGPoint(x: 210, y: 60)], [CGPoint(x: 50, y: 20), CGPoint(x: 60, y: 50)]]

    @Test("An empty pad or a single click is not a signature")
    func emptySignature() {
        #expect(Signature(strokes: []) == nil)
        #expect(Signature(strokes: [[CGPoint(x: 1, y: 1)]]) == nil)
    }

    @Test("A signature saves privately and loads back unchanged")
    func roundTrip() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("skra-signature-\(UUID().uuidString)/signature.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let signature = try #require(Signature(strokes: strokes))
        try signature.save(to: url)
        #expect(Signature.load(from: url) == signature)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test("The annotation stays inside its rectangle, keeps its proportions, and survives saving")
    func placement() throws {
        let signature = try #require(Signature(strokes: strokes))
        let rect = CGRect(x: 100, y: 100, width: 104, height: 104)
        let document = PDFDocument()
        document.insert(PDFPage(), at: 0)
        document.page(at: 0)?.addAnnotation(signature.annotation(in: rect))

        let data = try #require(document.dataRepresentation())
        let reloaded = try #require(PDFDocument(data: data))
        let ink = try #require(reloaded.page(at: 0)?.annotations.first)
        #expect(ink.type == "Ink")
        let paths = try #require(ink.paths)
        #expect(paths.count == 2)
        let drawn = paths.dropFirst().reduce(paths[0].bounds) { $0.union($1.bounds) }
        #expect(CGRect(origin: .zero, size: rect.size).insetBy(dx: -1, dy: -1).contains(drawn))
        #expect(abs(drawn.width / drawn.height - 4) < 0.2)
    }
}
