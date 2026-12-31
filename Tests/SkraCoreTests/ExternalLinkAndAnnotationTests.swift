import CoreGraphics
import CoreText
import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("ExternalLinkPolicy & PDFAnnotationExtractor Tests")
struct ExternalLinkAndAnnotationTests {
    private func makePDF(pages: [String]) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 14.0, nil)

        for pageText in pages {
            ctx.beginPDFPage(nil)
            if !pageText.isEmpty {
                ctx.saveGState()
                ctx.setFillColor(gray: 0.0, alpha: 1.0)
                let lines = pageText.components(separatedBy: "\n")
                for (lineIdx, line) in lines.enumerated() {
                    let attrs: [CFString: Any] = [
                        kCTFontAttributeName: font,
                        kCTForegroundColorFromContextAttributeName: true
                    ]
                    let attrStr = CFAttributedStringCreate(nil, line as CFString, attrs as CFDictionary)!
                    let ctLine = CTLineCreateWithAttributedString(attrStr)
                    ctx.textMatrix = .identity
                    ctx.textPosition = CGPoint(x: 48, y: 740 - CGFloat(lineIdx * 20))
                    CTLineDraw(ctLine, ctx)
                }
                ctx.restoreGState()
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return try #require(PDFDocument(data: data as Data))
    }

    // MARK: - ExternalLinkPolicy

    @Test("Allowlisted schemes (http, https, mailto) open directly regardless of case")
    func allowlistedSchemesOpenDirectly() throws {
        let urls = [
            "https://example.com/paper.pdf",
            "HTTPS://EXAMPLE.COM/docs",
            "http://localhost:8080/test",
            "HTTP://example.org",
            "mailto:reader@example.com",
            "MAILTO:TEAM@EXAMPLE.ORG"
        ]
        for raw in urls {
            let url = try #require(URL(string: raw))
            #expect(ExternalLinkPolicy.decision(for: url) == .openDirectly)
        }
    }

    @Test("file:// and schemeless URLs are blocked outright")
    func fileAndSchemelessURLsAreBlocked() throws {
        let blockedURLs = [
            try #require(URL(string: "file:///etc/passwd")),
            try #require(URL(string: "FILE:///Applications/Calculator.app")),
            URL(fileURLWithPath: "/tmp/local.pdf"),
            try #require(URL(string: "/relative/path.pdf")),
            try #require(URL(string: "relative/doc.pdf"))
        ]
        for url in blockedURLs {
            #expect(ExternalLinkPolicy.decision(for: url) == .block)
        }
    }

    @Test("Unknown custom schemes require confirmation with lowercased scheme and sanitized displayURL")
    func customSchemesRequireConfirmation() throws {
        let sshURL = try #require(URL(string: "SSH://user@host.example/path"))
        #expect(
            ExternalLinkPolicy.decision(for: sshURL)
                == .confirm(scheme: "ssh", displayURL: "SSH://user@host.example/path")
        )

        let telURL = try #require(URL(string: "tel:+15551234567"))
        #expect(
            ExternalLinkPolicy.decision(for: telURL)
                == .confirm(scheme: "tel", displayURL: "tel:+15551234567")
        )

        let longCustom = "myapp://" + String(repeating: "a", count: 300)
        let longURL = try #require(URL(string: longCustom))
        let decision = ExternalLinkPolicy.decision(for: longURL)
        guard case .confirm(let scheme, let displayURL) = decision else {
            Issue.record("Expected .confirm decision, got \(decision)")
            return
        }
        #expect(scheme == "myapp")
        #expect(displayURL.count == ExternalLinkPolicy.maxDisplayURLLength)
        #expect(displayURL.hasSuffix("…"))
    }

    @Test("sanitizedDisplayURL strips control characters, bidi overrides/isolates, and truncates cleanly")
    func sanitizedDisplayURLStripsControlAndBidiAndTruncates() {
        #expect(ExternalLinkPolicy.maxDisplayURLLength == 240)

        // All explicitly blocked bidi scalars: U+061C, U+200E-U+200F, U+202A-U+202E, U+2066-U+2069
        let bidiScalars: [UInt32] = [
            0x061C,
            0x200E, 0x200F,
            0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
            0x2066, 0x2067, 0x2068, 0x2069
        ]
        var spoofing = "custom://safe"
        for value in bidiScalars {
            spoofing.unicodeScalars.append(Unicode.Scalar(value)!)
        }
        spoofing += "\u{0000}\u{0007}\t\n\r\u{001B}\u{007F}\u{0085}\u{2028}\u{2029}host/café"

        let sanitized = ExternalLinkPolicy.sanitizedDisplayURL(spoofing)
        #expect(sanitized == "custom://safehost/café")

        // Exact boundary: 240 chars kept untouched, 241 chars truncated to 239 + "…"
        let exact240 = String(repeating: "x", count: 240)
        #expect(ExternalLinkPolicy.sanitizedDisplayURL(exact240) == exact240)

        let over241 = String(repeating: "y", count: 241)
        let truncated = ExternalLinkPolicy.sanitizedDisplayURL(over241)
        #expect(truncated.count == 240)
        #expect(truncated == String(repeating: "y", count: 239) + "…")

        // Edge maxLength values
        #expect(ExternalLinkPolicy.sanitizedDisplayURL("abcdef", maxLength: 4) == "abc…")
        #expect(ExternalLinkPolicy.sanitizedDisplayURL("abcdef", maxLength: 1) == "…")
        #expect(ExternalLinkPolicy.sanitizedDisplayURL("abcdef", maxLength: 0) == "")
    }

    // MARK: - PDFAnnotationExtractor

    @Test("Extracts notes and markup excerpts, filters ignored subtypes, and preserves page order and metadata")
    func annotationExtractionAndFiltering() throws {
        let doc = try makePDF(pages: [
            "Quantum entanglement is remarkable.",
            "Second page reference content."
        ])

        // Empty document has no annotations initially
        #expect(PDFAnnotationExtractor.extract(from: doc).isEmpty)

        let page0 = try #require(doc.page(at: 0))
        let page1 = try #require(doc.page(at: 1))

        // Ignored subtypes (Link, Popup, Widget, Watermark)
        let linkAnnot = PDFAnnotation(bounds: CGRect(x: 48, y: 720, width: 100, height: 20), forType: .link, withProperties: nil)
        page0.addAnnotation(linkAnnot)

        let popupAnnot = PDFAnnotation(bounds: CGRect(x: 10, y: 10, width: 50, height: 50), forType: .popup, withProperties: nil)
        page0.addAnnotation(popupAnnot)

        let widgetAnnot = PDFAnnotation(bounds: CGRect(x: 10, y: 70, width: 80, height: 24), forType: .widget, withProperties: nil)
        page0.addAnnotation(widgetAnnot)

        // Highlight WITHOUT contents -> falls back to covered page text!
        let highlightBounds = CGRect(x: 45, y: 730, width: 280, height: 24)
        let highlightAnnot = PDFAnnotation(bounds: highlightBounds, forType: .highlight, withProperties: nil)
        highlightAnnot.color = .yellow
        page0.addAnnotation(highlightAnnot)

        // Text note WITH contents (whitespace trimmed)
        let noteAnnot = PDFAnnotation(bounds: CGRect(x: 120, y: 600, width: 24, height: 24), forType: .text, withProperties: nil)
        noteAnnot.contents = "  Key derivation note  \n"
        page0.addAnnotation(noteAnnot)

        // Page 1 FreeText annotation with reversed (non-standardized) bounds
        let freeTextAnnot = PDFAnnotation(bounds: CGRect(x: 200, y: 500, width: -60, height: -20), forType: .freeText, withProperties: nil)
        freeTextAnnot.contents = "Margin remark"
        page1.addAnnotation(freeTextAnnot)

        let extracted = PDFAnnotationExtractor.extract(from: doc)
        #expect(extracted.count == 3)

        // Item 0: Highlight on page 0
        #expect(extracted[0].id == "annot-0-3")
        #expect(extracted[0].pageIndex == 0)
        #expect(extracted[0].subtype == "Highlight")
        #expect(extracted[0].typeLabel == "Highlight")
        #expect(extracted[0].excerpt.contains("Quantum"))
        #expect(extracted[0].bounds == highlightBounds.standardized)
        #expect(extracted[0].colorRGBA != nil)

        // Item 1: Text note on page 0
        #expect(extracted[1].id == "annot-0-4")
        #expect(extracted[1].pageIndex == 0)
        #expect(extracted[1].subtype == "Text")
        #expect(extracted[1].typeLabel == "Note")
        #expect(extracted[1].excerpt == "Key derivation note")

        // Item 2: FreeText on page 1 with standardized bounds
        #expect(extracted[2].id == "annot-1-0")
        #expect(extracted[2].pageIndex == 1)
        #expect(extracted[2].subtype == "FreeText")
        #expect(extracted[2].typeLabel == "Text Note")
        #expect(extracted[2].excerpt == "Margin remark")
        #expect(extracted[2].bounds == CGRect(x: 140, y: 480, width: 60, height: 20))
    }
}
