import CoreGraphics
import CoreText
import Foundation
import PDFKit
import SkraCore
import Testing

@Suite("DocumentSearchEngine Tests")
struct DocumentSearchEngineTests {
    private func expectInvalidInput(
        field expectedField: String,
        _ operation: () throws -> some Any
    ) {
        do {
            _ = try operation()
            Issue.record("Expected SkraError.invalidInput(field: \(expectedField)), but operation succeeded")
        } catch let error as SkraError {
            if case .invalidInput(let field, let reason) = error {
                #expect(field == expectedField)
                #expect(!reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Issue.record("Expected SkraError.invalidInput(field: \(expectedField)), got \(error)")
            }
        } catch {
            Issue.record("Expected SkraError, got unexpected error: \(error)")
        }
    }

    private func normalizeWhitespace(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private func assertSnippetInvariant(_ match: SearchMatch, pageText: String) {
        let nsPage = pageText as NSString
        #expect(match.rangeUTF16.location >= 0)
        #expect(match.rangeUTF16.length > 0)
        #expect(match.rangeUTF16.location + match.rangeUTF16.length <= nsPage.length)
        #expect(nsPage.substring(with: match.rangeUTF16) == match.matchedText)

        let nsSnippet = match.contextSnippet as NSString
        #expect(match.matchRangeInSnippet.location >= 0)
        #expect(match.matchRangeInSnippet.length > 0)
        #expect(match.matchRangeInSnippet.location + match.matchRangeInSnippet.length <= nsSnippet.length)
        #expect(nsSnippet.substring(with: match.matchRangeInSnippet) == normalizeWhitespace(match.matchedText))

        // Verify no lone UTF-16 surrogates exist in contextSnippet
        let units = Array(match.contextSnippet.utf16)
        var i = 0
        while i < units.count {
            let u = units[i]
            if (0xD800...0xDBFF).contains(u) {
                #expect(i + 1 < units.count, "Unpaired high surrogate at end of snippet")
                if i + 1 < units.count {
                    #expect((0xDC00...0xDFFF).contains(units[i + 1]), "High surrogate not followed by low surrogate")
                }
                i += 2
            } else {
                #expect(!(0xDC00...0xDFFF).contains(u), "Unpaired low surrogate in snippet")
                i += 1
            }
        }
    }

    private func makePDF(pages: [String]) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 12.0, nil)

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
                    ctx.textPosition = CGPoint(x: 48, y: 740 - CGFloat(lineIdx * 18))
                    CTLineDraw(ctLine, ctx)
                }
                ctx.restoreGState()
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return try #require(PDFDocument(data: data as Data))
    }

    @Test("Constants, empty pattern, maxMatches validation, pattern UTF-16 length cap, and invalid regex")
    func constantsAndValidation() throws {
        #expect(DocumentSearchEngine.defaultMaxMatches == 2_000)
        #expect(DocumentSearchEngine.maxPatternLength == 512)
        #expect(DocumentSearchEngine.snippetContextRadiusUTF16 == 60)
        #expect(DocumentSearchEngine.maxRegexProgressStepsPerPage == 50_000)
        #expect(DocumentSearchEngine.maxRegexProgressStepsPerDocument == 500_000)

        // Empty query returns empty non-truncated, non-cancelled result (both plain and regex)
        let emptyPlain = try DocumentSearchEngine.search(
            pageTexts: ["Hello world"],
            query: SearchQuery(pattern: "", isRegex: false)
        )
        #expect(emptyPlain == SearchResult(matches: [], isTruncated: false, wasCancelled: false))

        let emptyRegex = try DocumentSearchEngine.search(
            pageTexts: ["Hello world"],
            query: SearchQuery(pattern: "", isRegex: true)
        )
        #expect(emptyRegex == SearchResult(matches: [], isTruncated: false, wasCancelled: false))

        // maxMatches < 1 throws invalidInput(field: "maxMatches")
        for badMax in [0, -1, -100] {
            expectInvalidInput(field: "maxMatches") {
                _ = try DocumentSearchEngine.search(
                    pageTexts: ["abc"],
                    query: SearchQuery(pattern: "a"),
                    maxMatches: badMax
                )
            }
        }

        // Pattern length cap measured in UTF-16 code units (512 allowed, 513 rejected; 256 emoji = 512 allowed, 257 emoji = 514 rejected)
        let exact512ASCII = String(repeating: "a", count: 512)
        let over513ASCII = String(repeating: "a", count: 513)
        let exact512Emoji = String(repeating: "😀", count: 256)
        let over514Emoji = String(repeating: "😀", count: 257)

        _ = try DocumentSearchEngine.search(pageTexts: [exact512ASCII], query: SearchQuery(pattern: exact512ASCII))
        _ = try DocumentSearchEngine.search(pageTexts: [exact512Emoji], query: SearchQuery(pattern: exact512Emoji))

        expectInvalidInput(field: "pattern") {
            _ = try DocumentSearchEngine.search(pageTexts: ["abc"], query: SearchQuery(pattern: over513ASCII))
        }
        expectInvalidInput(field: "pattern") {
            _ = try DocumentSearchEngine.search(pageTexts: ["abc"], query: SearchQuery(pattern: over514Emoji))
        }

        // Invalid regex throws invalidInput(field: "pattern"), while plain mode matches metacharacters literally
        for badRegex in ["[unclosed", "(abc", "*quantifier", "(?P<bad"] {
            expectInvalidInput(field: "pattern") {
                _ = try DocumentSearchEngine.search(
                    pageTexts: [badRegex],
                    query: SearchQuery(pattern: badRegex, isRegex: true)
                )
            }
            let literalResult = try DocumentSearchEngine.search(
                pageTexts: ["before \(badRegex) after"],
                query: SearchQuery(pattern: badRegex, isRegex: false)
            )
            #expect(literalResult.matches.count == 1)
            #expect(literalResult.matches[0].matchedText == badRegex)
        }
    }

    @Test("Plain-text non-overlapping scan, case sensitivity, 0-based sequential IDs, and raw matchedText preservation")
    func plainTextNonOverlappingCaseAndRawMatchedText() throws {
        let pages = [
            "aaaa AA aa",
            "prefix foo   \tbar suffix\nFOO   \tBAR"
        ]

        // Non-overlapping: "aaaa" yields 2 matches of "aa" (locations 0 and 2), not 3
        let ciResult = try DocumentSearchEngine.search(
            pageTexts: pages,
            query: SearchQuery(pattern: "aa", isRegex: false, isCaseSensitive: false)
        )
        #expect(ciResult.matches.count == 4)
        #expect(ciResult.matches.map(\.id) == [0, 1, 2, 3])
        #expect(ciResult.matches.map(\.rangeUTF16) == [
            NSRange(location: 0, length: 2),
            NSRange(location: 2, length: 2),
            NSRange(location: 5, length: 2),
            NSRange(location: 8, length: 2)
        ])
        #expect(ciResult.matches.map(\.matchedText) == ["aa", "aa", "AA", "aa"])

        let csResult = try DocumentSearchEngine.search(
            pageTexts: pages,
            query: SearchQuery(pattern: "aa", isRegex: false, isCaseSensitive: true)
        )
        #expect(csResult.matches.count == 3)
        #expect(csResult.matches.map(\.matchedText) == ["aa", "aa", "aa"])

        // Raw matchedText preserves internal tabs/spaces while snippet collapses whitespace independently
        let rawWSResult = try DocumentSearchEngine.search(
            pageTexts: pages,
            query: SearchQuery(pattern: "foo   \tbar", isRegex: false, isCaseSensitive: false)
        )
        #expect(rawWSResult.matches.count == 2)
        #expect(rawWSResult.matches[0].pageIndex == 1)
        #expect(rawWSResult.matches[0].id == 0)
        #expect(rawWSResult.matches[0].matchedText == "foo   \tbar")
        #expect(rawWSResult.matches[1].matchedText == "FOO   \tBAR")
        for match in rawWSResult.matches {
            assertSnippetInvariant(match, pageText: pages[match.pageIndex])
        }
    }

    @Test("Composed-character & surrogate-pair snippet boundary snapping, ellipsis, and exact matchRangeInSnippet invariant")
    func unicodeSnippetSnappingAndInvariant() throws {
        // Long line with 2-UTF16-unit emoji ("😀") and combining sequences ("e\u{0301}") right across ±60 UTF-16 radius
        let leadEmojis = String(repeating: "😀", count: 40)        // 80 UTF-16 code units
        let trailCombining = String(repeating: "e\u{0301}", count: 45) // 90 UTF-16 code units
        let familyPrefix = "x" + String(repeating: "👨‍👩‍👧‍👦", count: 10) // 1 + 110 UTF-16 code units
        let familySuffix = String(repeating: "👨‍👩‍👧‍👦", count: 10) + "y"

        let page0 = "header line\n\(leadEmojis) TARGET_WORD \(trailCombining)\nfooter line"
        let page1 = "\(familyPrefix) NEEDLE \(familySuffix)"
        let page2 = "short line with NEEDLE inside"

        let pages = [page0, page1, page2]

        let r0 = try DocumentSearchEngine.search(pageTexts: pages, query: SearchQuery(pattern: "TARGET_WORD"))
        #expect(r0.matches.count == 1)
        let m0 = try #require(r0.matches.first)
        assertSnippetInvariant(m0, pageText: page0)
        #expect(m0.contextSnippet.hasPrefix("…😀"))
        #expect(m0.contextSnippet.hasSuffix("e\u{0301}…"))
        #expect(!m0.contextSnippet.contains("header"))
        #expect(!m0.contextSnippet.contains("footer"))

        let r1 = try DocumentSearchEngine.search(pageTexts: pages, query: SearchQuery(pattern: "NEEDLE"))
        #expect(r1.matches.count == 2)
        let m1 = r1.matches[0]
        assertSnippetInvariant(m1, pageText: page1)
        #expect(m1.contextSnippet.hasPrefix("…"))
        #expect(m1.contextSnippet.hasSuffix("…"))

        let m2 = r1.matches[1]
        assertSnippetInvariant(m2, pageText: page2)
        #expect(!m2.contextSnippet.hasPrefix("…"))
        #expect(!m2.contextSnippet.hasSuffix("…"))
        #expect(m2.contextSnippet == "short line with NEEDLE inside")
    }

    @Test("Multi-line regex matching, raw matchedText, and zero-length / anchor fidelity (^, \\A, a*)")
    func multiLineRegexZeroLengthAndAnchors() throws {
        let multiLinePage = "Intro line\nfoo\n  \tbar trailing\nDone"
        let mlResult = try DocumentSearchEngine.search(
            pageTexts: [multiLinePage],
            query: SearchQuery(pattern: #"foo\s+bar"#, isRegex: true, isCaseSensitive: true)
        )
        #expect(mlResult.matches.count == 1)
        let match = try #require(mlResult.matches.first)
        #expect(match.matchedText == "foo\n  \tbar")
        assertSnippetInvariant(match, pageText: multiLinePage)

        // Zero-length-only patterns must not hang and must emit 0 matches
        let caretOnly = try DocumentSearchEngine.search(
            pageTexts: ["line1\nline2\nline3"],
            query: SearchQuery(pattern: "^", isRegex: true)
        )
        #expect(caretOnly == SearchResult(matches: [], isTruncated: false, wasCancelled: false))

        let multilineCaretOnly = try DocumentSearchEngine.search(
            pageTexts: ["line1\nline2\nline3"],
            query: SearchQuery(pattern: "(?m)^", isRegex: true)
        )
        #expect(multilineCaretOnly == SearchResult(matches: [], isTruncated: false, wasCancelled: false))

        // a* skips zero-length positions without hanging and emits only non-empty runs
        let aStar = try DocumentSearchEngine.search(
            pageTexts: ["bbbaaaabbbaa"],
            query: SearchQuery(pattern: "a*", isRegex: true)
        )
        #expect(aStar.matches.map(\.matchedText) == ["aaaa", "aa"])
        #expect(aStar.matches.map(\.rangeUTF16) == [
            NSRange(location: 3, length: 4),
            NSRange(location: 10, length: 2)
        ])

        // ^ anchor fidelity: must NOT re-slice string and match interior "alpha"
        let startAnchor = try DocumentSearchEngine.search(
            pageTexts: ["alpha beta alpha\nalpha"],
            query: SearchQuery(pattern: "^alpha", isRegex: true)
        )
        #expect(startAnchor.matches.count == 1)
        #expect(startAnchor.matches[0].rangeUTF16 == NSRange(location: 0, length: 5))

        // \A anchor fidelity
        let docStartAnchor = try DocumentSearchEngine.search(
            pageTexts: ["hello\nhello"],
            query: SearchQuery(pattern: #"\Ahello"#, isRegex: true)
        )
        #expect(docStartAnchor.matches.count == 1)
        #expect(docStartAnchor.matches[0].rangeUTF16 == NSRange(location: 0, length: 5))

        // (?m)^ matches start of each line only, never mid-line
        let multilineAnchor = try DocumentSearchEngine.search(
            pageTexts: ["item 1\nitem 2\nnot item 3"],
            query: SearchQuery(pattern: "(?m)^item", isRegex: true)
        )
        #expect(multilineAnchor.matches.count == 2)
        #expect(multilineAnchor.matches.map(\.rangeUTF16.location) == [0, 7])
    }

    @Test("Catastrophic backtracking (a+)+b hits maxRegexProgressStepsPerPage and throws invalidInput(field: pattern)")
    func catastrophicBacktrackingProtection() {
        let evilText = String(repeating: "a", count: 32) + "!"
        expectInvalidInput(field: "pattern") {
            _ = try DocumentSearchEngine.search(
                pageTexts: [evilText],
                query: SearchQuery(pattern: "(a+)+b", isRegex: true)
            )
        }
    }

    @Test("Cumulative document-wide regex backtracking hits maxRegexProgressStepsPerDocument across pages")
    func cumulativeDocumentRegexProgressCap() throws {
        // Choose a single-page input whose ICU progress steps (~15,001) stay well below
        // maxRegexProgressStepsPerPage (50,000), yet accumulate past maxRegexProgressStepsPerDocument
        // (500,000) across 40 pages (~600,040 steps total).
        let subLimitPage = String(repeating: "a", count: 10_000) + "!"
        let query = SearchQuery(pattern: "a.*b", isRegex: true)

        let singlePageResult = try DocumentSearchEngine.search(
            pageTexts: [subLimitPage],
            query: query
        )
        #expect(singlePageResult == SearchResult(matches: [], isTruncated: false, wasCancelled: false))

        let multiPageInput = Array(repeating: subLimitPage, count: 40)
        do {
            _ = try DocumentSearchEngine.search(pageTexts: multiPageInput, query: query)
            Issue.record("Expected SkraError.invalidInput(field: pattern) for document-wide regex step cap")
        } catch let error as SkraError {
            if case .invalidInput(let field, let reason) = error {
                #expect(field == "pattern")
                #expect(reason.lowercased().contains("document"))
            } else {
                Issue.record("Expected SkraError.invalidInput(field: pattern), got \(error)")
            }
        }
    }

    @Test("maxMatches truncation sets isTruncated accurately for plain and regex searches")
    func maxMatchesAndTruncation() throws {
        // Exact boundary: 3 matches with maxMatches == 3 -> isTruncated == false
        let exactPlain = try DocumentSearchEngine.search(
            pageTexts: ["cat dog cat", "cat"],
            query: SearchQuery(pattern: "cat", isRegex: false),
            maxMatches: 3
        )
        #expect(exactPlain.matches.count == 3)
        #expect(exactPlain.isTruncated == false)
        #expect(exactPlain.wasCancelled == false)
        #expect(exactPlain.matches.map(\.id) == [0, 1, 2])

        // 4 matches with maxMatches == 3 -> isTruncated == true
        let truncatedPlain = try DocumentSearchEngine.search(
            pageTexts: ["cat dog cat", "cat bird cat"],
            query: SearchQuery(pattern: "cat", isRegex: false),
            maxMatches: 3
        )
        #expect(truncatedPlain.matches.count == 3)
        #expect(truncatedPlain.isTruncated == true)
        #expect(truncatedPlain.wasCancelled == false)
        #expect(truncatedPlain.matches.map(\.id) == [0, 1, 2])

        // Regex exact boundary followed ONLY by zero-length matches -> isTruncated == false!
        let exactRegexZeroTail = try DocumentSearchEngine.search(
            pageTexts: ["a a a bbbbb"],
            query: SearchQuery(pattern: "a*", isRegex: true),
            maxMatches: 3
        )
        #expect(exactRegexZeroTail.matches.count == 3)
        #expect(exactRegexZeroTail.isTruncated == false)

        // Regex with 4th non-empty match -> isTruncated == true
        let truncatedRegex = try DocumentSearchEngine.search(
            pageTexts: ["a1 a2", "a3 a4"],
            query: SearchQuery(pattern: #"a\d"#, isRegex: true),
            maxMatches: 3
        )
        #expect(truncatedRegex.matches.count == 3)
        #expect(truncatedRegex.isTruncated == true)
        #expect(truncatedRegex.matches.map(\.matchedText) == ["a1", "a2", "a3"])
    }

    @Test("isCancelled halts plain, multi-page, and backtracking regex searches with wasCancelled == true")
    func cancellationBehavior() throws {
        // Immediate cancellation
        let prePlain = try DocumentSearchEngine.search(
            pageTexts: ["alpha alpha"],
            query: SearchQuery(pattern: "alpha", isRegex: false),
            isCancelled: { true }
        )
        #expect(prePlain.wasCancelled == true)
        #expect(prePlain.matches.isEmpty)

        let preRegex = try DocumentSearchEngine.search(
            pageTexts: ["alpha alpha"],
            query: SearchQuery(pattern: "alpha", isRegex: true),
            isCancelled: { true }
        )
        #expect(preRegex.wasCancelled == true)
        #expect(preRegex.matches.isEmpty)

        // Mid-backtracking cancellation must return wasCancelled == true (checked before progress step limit)
        var checks = 0
        let evilText = String(repeating: "a", count: 32) + "!"
        let cancelledBacktrack = try DocumentSearchEngine.search(
            pageTexts: [evilText],
            query: SearchQuery(pattern: "(a+)+b", isRegex: true),
            isCancelled: {
                checks += 1
                return checks >= 5
            }
        )
        #expect(cancelledBacktrack.wasCancelled == true)
        #expect(cancelledBacktrack.matches.isEmpty)

        // Multi-page plain cancellation after first page
        var pageChecks = 0
        let manyPages = Array(repeating: "target word here", count: 20)
        let midPlain = try DocumentSearchEngine.search(
            pageTexts: manyPages,
            query: SearchQuery(pattern: "target", isRegex: false),
            isCancelled: {
                pageChecks += 1
                return pageChecks > 2
            }
        )
        #expect(midPlain.wasCancelled == true)
        #expect(midPlain.matches.count < manyPages.count)
    }

    @Test("PDFDocument convenience overload extracts page strings and yields valid PDFPage UTF-16 selections")
    func pdfDocumentConvenienceOverload() throws {
        let doc = try makePDF(pages: [
            "Quantum mechanics introduction",
            "Classical optics chapter",
            "Advanced quantum field theory"
        ])

        let result = try DocumentSearchEngine.search(
            document: doc,
            query: SearchQuery(pattern: "quantum", isRegex: false, isCaseSensitive: false)
        )
        #expect(result.isTruncated == false)
        #expect(result.wasCancelled == false)
        #expect(result.matches.count == 2)
        #expect(result.matches.map(\.id) == [0, 1])
        #expect(result.matches.map(\.pageIndex) == [0, 2])
        #expect(result.matches.map(\.matchedText) == ["Quantum", "quantum"])

        for match in result.matches {
            let page = try #require(doc.page(at: match.pageIndex))
            let pageText = try #require(page.string)
            assertSnippetInvariant(match, pageText: pageText)
            let selection = page.selection(for: match.rangeUTF16)
            #expect(selection != nil)
        }
    }

    @Test("Plain phrases match across line breaks and treat regex characters literally")
    func phraseAcrossLineBreaks() throws {
        func ranges(_ text: String, _ pattern: String, caseSensitive: Bool = false) throws -> [String] {
            try DocumentSearchEngine.search(
                pageTexts: [text],
                query: SearchQuery(pattern: pattern, isCaseSensitive: caseSensitive)
            ).matches.map(\.matchedText)
        }
        #expect(try ranges("quick brown\nfox jumps", "Brown fox") == ["brown\nfox"])
        #expect(try ranges("quick brown\nfox jumps", "Brown fox", caseSensitive: true).isEmpty)
        #expect(try ranges("brown \r\n fox", "brown  fox") == ["brown \r\n fox"])
        #expect(try ranges("cost (a.b)\n$5+ axb $5", "(a.b) $5+") == ["(a.b)\n$5+"])
        #expect(try ranges("brownfox", "brown fox").isEmpty)
        #expect(try ranges("a fox\nran", "fox ") == ["fox\n"])
    }

    @Test("Words hyphenated across lines are found, without joining words on separate lines")
    func hyphenatedWords() throws {
        func found(_ text: String, _ pattern: String) throws -> [String] {
            try DocumentSearchEngine.search(pageTexts: [text], query: SearchQuery(pattern: pattern))
                .matches.map(\.matchedText)
        }
        let text = "one exam-\nple of a well-\r\nknown (a.b) case\nbook"
        #expect(try found(text, "Example") == ["exam-\nple"])
        #expect(try found(text, "example of") == ["exam-\nple of"])
        #expect(try found(text, "well-known") == ["well-\r\nknown"])
        #expect(try found(text, "(a.b)") == ["(a.b)"])
        #expect(try found(text, "casebook").isEmpty)
        #expect(try found("exam\u{00AD}\nple", "example").count == 1)
    }
}
