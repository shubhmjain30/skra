import Foundation

public enum UpdateCheck {
    private struct Release: Decodable {
        let tag_name: String
    }

    /// Reads GitHub's "latest release" answer. Returns its version if that is newer than `current`, else `nil`.
    public static func newerVersion(in response: Data, than current: String) throws -> String? {
        let tag = try JSONDecoder().decode(Release.self, from: response).tag_name
        let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return latest.compare(current, options: .numeric) == .orderedDescending ? latest : nil
    }
}
