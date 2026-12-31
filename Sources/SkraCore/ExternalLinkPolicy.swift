import Foundation

public enum ExternalLinkDecision: Equatable, Sendable {
    case openDirectly
    case block
    case confirm(scheme: String, displayURL: String)
}

public enum ExternalLinkPolicy {
    public static let maxDisplayURLLength: Int = 240

    public static func decision(for url: URL) -> ExternalLinkDecision {
        let scheme = url.scheme?.lowercased() ?? ""
        switch scheme {
        case "https", "http", "mailto":
            return .openDirectly
        case "file", "":
            return .block
        default:
            return .confirm(
                scheme: scheme,
                displayURL: sanitizedDisplayURL(url.absoluteString)
            )
        }
    }

    public static func sanitizedDisplayURL(
        _ raw: String,
        maxLength: Int = maxDisplayURLLength
    ) -> String {
        guard maxLength > 0 else { return "" }

        var cleaned = String()
        cleaned.reserveCapacity(min(raw.count, maxLength + 1))
        for scalar in raw.unicodeScalars {
            if !isBlockedDisplayScalar(scalar) {
                cleaned.unicodeScalars.append(scalar)
            }
        }

        guard cleaned.count > maxLength else {
            return cleaned
        }
        if maxLength == 1 {
            return "…"
        }
        return String(cleaned.prefix(maxLength - 1)) + "…"
    }

    private static func isBlockedDisplayScalar(_ scalar: Unicode.Scalar) -> Bool {
        let category = scalar.properties.generalCategory
        if category == .control
            || category == .lineSeparator
            || category == .paragraphSeparator
        {
            return true
        }
        switch scalar.value {
        case 0x061C,
             0x200E...0x200F,
             0x202A...0x202E,
             0x2066...0x2069:
            return true
        default:
            return false
        }
    }
}
