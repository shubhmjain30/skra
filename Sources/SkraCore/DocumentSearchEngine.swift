import Foundation
import PDFKit

public enum DocumentSearchEngine {
    public static let defaultMaxMatches: Int = 2_000
    public static let maxPatternLength: Int = 512
    public static let snippetContextRadiusUTF16: Int = 60
    public static let maxRegexProgressStepsPerPage: Int = 50_000
    public static let maxRegexProgressStepsPerDocument: Int = 500_000

    public static func search(
        pageTexts: [String],
        query: SearchQuery,
        maxMatches: Int = defaultMaxMatches,
        isCancelled: () -> Bool = { false }
    ) throws -> SearchResult {
        try validate(query: query, maxMatches: maxMatches)
        if query.pattern.isEmpty {
            return SearchResult(matches: [], isTruncated: false, wasCancelled: false)
        }

        let compiledRegex = try compileRegexIfNeeded(query: query)
        return try executeSearch(
            pageTexts: pageTexts,
            query: query,
            compiledRegex: compiledRegex,
            maxMatches: maxMatches,
            isCancelled: isCancelled
        )
    }

    /// Extracts plain text for each page in `document`, returning `nil` if `isCancelled()` becomes `true`.
    public static func extractPageTexts(
        from document: PDFDocument,
        isCancelled: () -> Bool = { false }
    ) -> [String]? {
        if isCancelled() {
            return nil
        }
        let pageCount = document.pageCount
        guard pageCount > 0 else {
            return []
        }
        var pageTexts: [String] = []
        pageTexts.reserveCapacity(pageCount)
        for index in 0..<pageCount {
            if isCancelled() {
                return nil
            }
            pageTexts.append(document.page(at: index)?.string ?? "")
        }
        return pageTexts
    }

    public static func search(
        document: PDFDocument,
        query: SearchQuery,
        maxMatches: Int = defaultMaxMatches,
        isCancelled: () -> Bool = { false }
    ) throws -> SearchResult {
        try validate(query: query, maxMatches: maxMatches)
        if query.pattern.isEmpty {
            return SearchResult(matches: [], isTruncated: false, wasCancelled: false)
        }

        let compiledRegex = try compileRegexIfNeeded(query: query)
        guard let pageTexts = extractPageTexts(from: document, isCancelled: isCancelled) else {
            return SearchResult(matches: [], isTruncated: false, wasCancelled: true)
        }

        return try executeSearch(
            pageTexts: pageTexts,
            query: query,
            compiledRegex: compiledRegex,
            maxMatches: maxMatches,
            isCancelled: isCancelled
        )
    }

    private static func validate(query: SearchQuery, maxMatches: Int) throws {
        guard maxMatches >= 1 else {
            throw SkraError.invalidInput(
                field: "maxMatches",
                reason: "maxMatches must be at least 1"
            )
        }
        guard query.pattern.utf16.count <= maxPatternLength else {
            throw SkraError.invalidInput(
                field: "pattern",
                reason: "Search pattern exceeds maximum length of \(maxPatternLength) UTF-16 code units"
            )
        }
    }

    private static func compileRegexIfNeeded(query: SearchQuery) throws -> NSRegularExpression? {
        guard query.isRegex else { return nil }
        let options: NSRegularExpression.Options = query.isCaseSensitive ? [] : [.caseInsensitive]
        do {
            return try NSRegularExpression(pattern: query.pattern, options: options)
        } catch {
            throw SkraError.invalidInput(
                field: "pattern",
                reason: error.localizedDescription
            )
        }
    }

    private static func executeSearch(
        pageTexts: [String],
        query: SearchQuery,
        compiledRegex: NSRegularExpression?,
        maxMatches: Int,
        isCancelled: () -> Bool
    ) throws -> SearchResult {
        if isCancelled() {
            return SearchResult(matches: [], isTruncated: false, wasCancelled: true)
        }

        var matches: [SearchMatch] = []
        var isTruncated = false

        if let regex = compiledRegex {
            var documentProgressSteps = 0

            for (pageIndex, pageText) in pageTexts.enumerated() {
                if isCancelled() {
                    return SearchResult(matches: matches, isTruncated: false, wasCancelled: true)
                }

                let nsText = pageText as NSString
                let totalLength = nsText.length
                if totalLength == 0 {
                    continue
                }

                var cancelled = false
                var exceededPageProgressLimit = false
                var exceededDocumentProgressLimit = false
                var progressSteps = 0

                regex.enumerateMatches(
                    in: pageText,
                    options: [.reportProgress],
                    range: NSRange(location: 0, length: totalLength)
                ) { result, flags, stop in
                    if isCancelled() {
                        cancelled = true
                        stop.pointee = true
                        return
                    }

                    if flags.contains(.progress) {
                        progressSteps += 1
                        documentProgressSteps += 1
                        if progressSteps > maxRegexProgressStepsPerPage {
                            exceededPageProgressLimit = true
                            stop.pointee = true
                        } else if documentProgressSteps > maxRegexProgressStepsPerDocument {
                            exceededDocumentProgressLimit = true
                            stop.pointee = true
                        }
                        return
                    }

                    guard let matchResult = result else { return }
                    let range = matchResult.range
                    guard range.location != NSNotFound, range.length > 0 else { return }

                    if matches.count >= maxMatches {
                        isTruncated = true
                        stop.pointee = true
                        return
                    }

                    matches.append(
                        buildMatch(
                            id: matches.count,
                            pageIndex: pageIndex,
                            nsText: nsText,
                            rangeUTF16: range
                        )
                    )
                }

                if cancelled {
                    return SearchResult(matches: matches, isTruncated: false, wasCancelled: true)
                }
                if exceededPageProgressLimit {
                    throw SkraError.invalidInput(
                        field: "pattern",
                        reason: "Regular expression exceeded maximum per-page backtracking limit (\(maxRegexProgressStepsPerPage) steps)"
                    )
                }
                if exceededDocumentProgressLimit {
                    throw SkraError.invalidInput(
                        field: "pattern",
                        reason: "Regular expression exceeded maximum document backtracking limit (\(maxRegexProgressStepsPerDocument) steps)"
                    )
                }
                if isTruncated {
                    break
                }
            }
        } else {
            var compareOptions: NSString.CompareOptions = query.isCaseSensitive ? [] : [.caseInsensitive]
            var pattern = query.pattern
            // PDF text breaks at every visual line, so a space must also match a line break.
            let words = pattern.split(whereSeparator: \.isWhitespace)
            if !words.isEmpty, pattern.contains(where: \.isWhitespace) {
                pattern = pattern
                    .split(omittingEmptySubsequences: false, whereSeparator: \.isWhitespace)
                    .map { NSRegularExpression.escapedPattern(for: String($0)) }
                    .joined(separator: "\\s+")
                    .replacingOccurrences(of: "(\\\\s\\+)+", with: "\\\\s+", options: .regularExpression)
                compareOptions.insert(.regularExpression)
            }
            let hyphenatedPattern = patternAcrossHyphens(query.pattern)
            var matchesSinceCancelCheck = 0

            for (pageIndex, pageText) in pageTexts.enumerated() {
                if isCancelled() {
                    return SearchResult(matches: matches, isTruncated: false, wasCancelled: true)
                }

                let nsText = pageText as NSString
                let totalLength = nsText.length
                if totalLength == 0 {
                    continue
                }
                // The slower pattern is only needed where a line ends in a hyphen.
                let hasHyphenatedLine = nsText.range(
                    of: "[\(hyphens)]\\R",
                    options: .regularExpression
                ).location != NSNotFound
                let pagePattern = hasHyphenatedLine ? hyphenatedPattern : pattern
                let pageOptions = hasHyphenatedLine ? compareOptions.union(.regularExpression) : compareOptions

                var searchLocation = 0
                while searchLocation < totalLength {
                    let searchRange = NSRange(
                        location: searchLocation,
                        length: totalLength - searchLocation
                    )
                    let found = nsText.range(
                        of: pagePattern,
                        options: pageOptions,
                        range: searchRange
                    )
                    if found.location == NSNotFound {
                        break
                    }
                    if found.length == 0 {
                        let composed = nsText.rangeOfComposedCharacterSequence(at: found.location)
                        let nextLocation = NSMaxRange(composed)
                        if nextLocation <= searchLocation {
                            break
                        }
                        searchLocation = nextLocation
                        continue
                    }

                    if matches.count >= maxMatches {
                        isTruncated = true
                        break
                    }

                    matches.append(
                        buildMatch(
                            id: matches.count,
                            pageIndex: pageIndex,
                            nsText: nsText,
                            rangeUTF16: found
                        )
                    )

                    matchesSinceCancelCheck += 1
                    if matchesSinceCancelCheck >= 64 {
                        matchesSinceCancelCheck = 0
                        if isCancelled() {
                            return SearchResult(
                                matches: matches,
                                isTruncated: false,
                                wasCancelled: true
                            )
                        }
                    }

                    searchLocation = NSMaxRange(found)
                }

                if isTruncated {
                    break
                }
            }
        }

        return SearchResult(matches: matches, isTruncated: isTruncated, wasCancelled: false)
    }

    private static let hyphens = "\\-\u{2010}\u{00AD}"

    /// Matches `pattern` literally, but lets a word continue on the next line after a hyphen.
    private static func patternAcrossHyphens(_ pattern: String) -> String {
        var result = ""
        var previous: Character?
        for character in pattern {
            if character.isWhitespace {
                if previous?.isWhitespace != true { result += "\\s+" }
            } else {
                if let previous, !previous.isWhitespace {
                    result += "-\u{2010}\u{00AD}".contains(previous) ? "\\R?" : "(?:[\(hyphens)]\\R)?"
                }
                result += NSRegularExpression.escapedPattern(for: String(character))
            }
            previous = character
        }
        return result
    }

    private static func buildMatch(
        id: Int,
        pageIndex: Int,
        nsText: NSString,
        rangeUTF16: NSRange
    ) -> SearchMatch {
        let totalLength = nsText.length
        let matchStart = rangeUTF16.location
        let matchEnd = NSMaxRange(rangeUTF16)
        let matchedText = nsText.substring(with: rangeUTF16)

        var lineStart = matchStart
        while lineStart > 0 {
            let ch = nsText.character(at: lineStart - 1)
            if ch == 0x000A || ch == 0x000D {
                break
            }
            lineStart -= 1
        }

        var lineEnd = matchEnd
        while lineEnd < totalLength {
            let ch = nsText.character(at: lineEnd)
            if ch == 0x000A || ch == 0x000D {
                break
            }
            lineEnd += 1
        }

        let rawStart = max(lineStart, matchStart - snippetContextRadiusUTF16)
        let rawEnd = min(lineEnd, matchEnd + snippetContextRadiusUTF16)

        let snappedStart: Int
        if rawStart > lineStart && rawStart < matchStart {
            let composed = nsText.rangeOfComposedCharacterSequence(at: rawStart)
            snappedStart = max(lineStart, composed.location)
        } else {
            snappedStart = rawStart
        }

        let snappedEnd: Int
        if rawEnd < lineEnd && rawEnd > matchEnd {
            let composed = nsText.rangeOfComposedCharacterSequence(at: rawEnd - 1)
            snappedEnd = min(lineEnd, NSMaxRange(composed))
        } else {
            snappedEnd = rawEnd
        }

        let rawPrefix = nsText.substring(
            with: NSRange(location: snappedStart, length: matchStart - snappedStart)
        )
        let rawSuffix = nsText.substring(
            with: NSRange(location: matchEnd, length: snappedEnd - matchEnd)
        )

        var cleanPrefix = normalizeWhitespace(rawPrefix)
        while cleanPrefix.hasPrefix(" ") {
            cleanPrefix.removeFirst()
        }

        let cleanMatched = normalizeWhitespace(matchedText)

        var cleanSuffix = normalizeWhitespace(rawSuffix)
        while cleanSuffix.hasSuffix(" ") {
            cleanSuffix.removeLast()
        }

        let leadingEllipsis = snappedStart > lineStart ? "…" : ""
        let trailingEllipsis = snappedEnd < lineEnd ? "…" : ""

        let snippetPrefix = leadingEllipsis + cleanPrefix
        let contextSnippet = snippetPrefix + cleanMatched + cleanSuffix + trailingEllipsis
        let matchRangeInSnippet = NSRange(
            location: (snippetPrefix as NSString).length,
            length: (cleanMatched as NSString).length
        )

        return SearchMatch(
            id: id,
            pageIndex: pageIndex,
            rangeUTF16: rangeUTF16,
            matchedText: matchedText,
            contextSnippet: contextSnippet,
            matchRangeInSnippet: matchRangeInSnippet
        )
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.utf16.count)
        var inWhitespace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                if !inWhitespace {
                    result.append(" ")
                    inWhitespace = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                inWhitespace = false
            }
        }
        return result
    }
}
