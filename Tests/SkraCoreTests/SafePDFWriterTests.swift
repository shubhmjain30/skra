import CoreGraphics
import Darwin
import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("SafePDFWriter Tests")
struct SafePDFWriterTests {
    private func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skra-writer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    private func makePDFDocument(pageRects: [CGRect]) throws -> PDFDocument {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData) else {
            throw SkraError.renderFailed(reason: "Failed to allocate CGDataConsumer")
        }
        var firstRect = pageRects.first ?? CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(consumer: consumer, mediaBox: &firstRect, nil) else {
            throw SkraError.renderFailed(reason: "Failed to create PDF CGContext")
        }
        for (idx, rect) in pageRects.enumerated() {
            var box = rect
            let pageInfo: [CFString: Any] = [
                kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)
            ]
            ctx.beginPDFPage(pageInfo as CFDictionary)
            ctx.setFillColor(red: 0.1 * CGFloat(idx + 1), green: 0.2, blue: 0.3, alpha: 1.0)
            ctx.fill(CGRect(x: 72, y: 72, width: 120, height: 80))
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return try #require(PDFDocument(data: data as Data))
    }

    private func expectRectApproxEqual(_ actual: CGRect, _ expected: CGRect, tolerance: CGFloat = 0.5) {
        #expect(abs(actual.origin.x - expected.origin.x) <= tolerance)
        #expect(abs(actual.origin.y - expected.origin.y) <= tolerance)
        #expect(abs(actual.size.width - expected.size.width) <= tolerance)
        #expect(abs(actual.size.height - expected.size.height) <= tolerance)
    }

    private func tempFilesInDirectory(_ dir: URL) throws -> [String] {
        let items = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        return items.filter { $0.hasPrefix(".skra-tmp-") }
    }

    @Test("Writes original cropBoxes to disk while preserving active cropped cropBoxes in memory, for both new and existing files")
    func atomicWriteRestoresOriginalOnDiskAndKeepsActiveInMemory() throws {
        try withTempDirectory { dir in
            let origBox0 = CGRect(x: 0, y: 0, width: 612, height: 792)
            let origBox1 = CGRect(x: 0, y: 0, width: 595, height: 842)
            let doc = try makePDFDocument(pageRects: [origBox0, origBox1])

            let activeCrop0 = CGRect(x: 60, y: 70, width: 480, height: 640)
            let activeCrop1 = CGRect(x: 50, y: 80, width: 490, height: 680)
            let page0 = try #require(doc.page(at: 0))
            let page1 = try #require(doc.page(at: 1))
            page0.setBounds(activeCrop0, for: .cropBox)
            page1.setBounds(activeCrop1, for: .cropBox)

            let destURL = dir.appendingPathComponent("output.pdf")

            try SafePDFWriter.writeAtomically(
                document: doc,
                to: destURL,
                originalCropBoxes: [0: origBox0, 1: origBox1]
            )

            expectRectApproxEqual(page0.bounds(for: .cropBox), activeCrop0)
            expectRectApproxEqual(page1.bounds(for: .cropBox), activeCrop1)

            let savedDoc1 = try #require(PDFDocument(url: destURL))
            #expect(savedDoc1.pageCount == 2)
            expectRectApproxEqual(try #require(savedDoc1.page(at: 0)).bounds(for: .cropBox), origBox0)
            expectRectApproxEqual(try #require(savedDoc1.page(at: 1)).bounds(for: .cropBox), origBox1)
            #expect(try tempFilesInDirectory(dir).isEmpty)

            let doc3 = try makePDFDocument(pageRects: [origBox0, origBox1, origBox0])
            try SafePDFWriter.writeAtomically(document: doc3, to: destURL)
            let savedDoc2 = try #require(PDFDocument(url: destURL))
            #expect(savedDoc2.pageCount == 3)
            #expect(try tempFilesInDirectory(dir).isEmpty)
        }
    }

    @Test("Invalid document, destinationURL, or originalCropBoxes keys throw SkraError.invalidInput without touching existing file")
    func validationErrorsPreserveExistingFileAndMemory() throws {
        try withTempDirectory { dir in
            let destURL = dir.appendingPathComponent("existing.pdf")
            let sentinel = Data("UNTOUCHED_ORIGINAL_CONTENT".utf8)
            try sentinel.write(to: destURL)

            let emptyDoc = PDFDocument()
            do {
                try SafePDFWriter.writeAtomically(document: emptyDoc, to: destURL)
                Issue.record("Expected SkraError.invalidInput for empty PDFDocument")
            } catch let error as SkraError {
                if case .invalidInput(let field, _) = error {
                    #expect(field == "document")
                } else {
                    Issue.record("Expected invalidInput(field: document), got \(error)")
                }
            }

            let validDoc = try makePDFDocument(pageRects: [CGRect(x: 0, y: 0, width: 400, height: 500)])
            let remoteURL = URL(string: "https://example.com/remote.pdf")!
            do {
                try SafePDFWriter.writeAtomically(document: validDoc, to: remoteURL)
                Issue.record("Expected SkraError.invalidInput for remote destinationURL")
            } catch let error as SkraError {
                if case .invalidInput(let field, _) = error {
                    #expect(field == "destinationURL")
                } else {
                    Issue.record("Expected invalidInput(field: destinationURL), got \(error)")
                }
            }

            let activeCrop = CGRect(x: 30, y: 30, width: 300, height: 400)
            try #require(validDoc.page(at: 0)).setBounds(activeCrop, for: .cropBox)

            for badIndex in [-1, 1, 99] {
                do {
                    try SafePDFWriter.writeAtomically(
                        document: validDoc,
                        to: destURL,
                        originalCropBoxes: [badIndex: CGRect(x: 0, y: 0, width: 400, height: 500)]
                    )
                    Issue.record("Expected SkraError.invalidInput for out-of-range key \(badIndex)")
                } catch let error as SkraError {
                    if case .invalidInput(let field, _) = error {
                        #expect(field == "originalCropBoxes")
                    } else {
                        Issue.record("Expected invalidInput(field: originalCropBoxes), got \(error)")
                    }
                }
            }

            #expect(try Data(contentsOf: destURL) == sentinel)
            expectRectApproxEqual(try #require(validDoc.page(at: 0)).bounds(for: .cropBox), activeCrop)
            #expect(try tempFilesInDirectory(dir).isEmpty)
        }
    }

    @Test("Unwritable destination throws SkraError.saveFailed, preserves existing file and active cropBoxes, and cleans up temp files")
    func unwritableDestinationCleanupAndRollback() throws {
        try withTempDirectory { dir in
            let origBox = CGRect(x: 0, y: 0, width: 612, height: 792)
            let activeCrop = CGRect(x: 80, y: 90, width: 450, height: 600)
            let doc = try makePDFDocument(pageRects: [origBox])
            let page0 = try #require(doc.page(at: 0))
            page0.setBounds(activeCrop, for: .cropBox)

            let missingParentDest = dir
                .appendingPathComponent("nonexistent-subdir", isDirectory: true)
                .appendingPathComponent("cannot-write.pdf")
            do {
                try SafePDFWriter.writeAtomically(
                    document: doc,
                    to: missingParentDest,
                    originalCropBoxes: [0: origBox]
                )
                Issue.record("Expected SkraError.saveFailed for missing parent directory")
            } catch let error as SkraError {
                if case .saveFailed(let path, let reason) = error {
                    #expect(path == missingParentDest.path)
                    #expect(!reason.isEmpty)
                } else {
                    Issue.record("Expected SkraError.saveFailed, got \(error)")
                }
            } catch {
                Issue.record("Raw error escaped SafePDFWriter: \(error)")
            }
            expectRectApproxEqual(page0.bounds(for: .cropBox), activeCrop)

            guard geteuid() != 0 else { return }
            let readOnlyDir = dir.appendingPathComponent("readonly", isDirectory: true)
            try FileManager.default.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
            let protectedURL = readOnlyDir.appendingPathComponent("protected.pdf")
            let originalBytes = Data("PROTECTED_PDF_SENTINEL".utf8)
            try originalBytes.write(to: protectedURL)

            #expect(chmod(readOnlyDir.path, 0o555) == 0)
            defer { _ = chmod(readOnlyDir.path, 0o755) }

            do {
                try SafePDFWriter.writeAtomically(
                    document: doc,
                    to: protectedURL,
                    originalCropBoxes: [0: origBox]
                )
                Issue.record("Expected SkraError.saveFailed on read-only directory")
            } catch let error as SkraError {
                if case .saveFailed(let path, let reason) = error {
                    #expect(path == protectedURL.path)
                    #expect(!reason.isEmpty)
                } else {
                    Issue.record("Expected SkraError.saveFailed, got \(error)")
                }
            } catch {
                Issue.record("Raw error escaped SafePDFWriter: \(error)")
            }

            expectRectApproxEqual(page0.bounds(for: .cropBox), activeCrop)
            #expect(try Data(contentsOf: protectedURL) == originalBytes)
            #expect(try tempFilesInDirectory(readOnlyDir).isEmpty)
        }
    }

    @Test("Saving through a symlink updates the linked file and keeps the link")
    func writesThroughSymlink() throws {
        try withTempDirectory { dir in
            let page = CGRect(x: 0, y: 0, width: 612, height: 792)
            let real = dir.appendingPathComponent("real.pdf")
            let link = dir.appendingPathComponent("link.pdf")
            try SafePDFWriter.writeAtomically(document: makePDFDocument(pageRects: [page]), to: real)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

            try SafePDFWriter.writeAtomically(document: makePDFDocument(pageRects: [page, page]), to: link)
            #expect(PDFDocument(url: real)?.pageCount == 2)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path).hasSuffix("real.pdf"))
            #expect(try tempFilesInDirectory(dir).isEmpty)
        }
    }
}
