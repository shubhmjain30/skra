import Foundation
import SkraCore
import Testing

@Suite("UpdateCheck Tests")
struct UpdateCheckTests {
    @Test("Only a higher version counts as an update", arguments: [
        ("v0.1.2", "0.1.1", "0.1.2"),
        ("v0.1.10", "0.1.9", "0.1.10"),
        ("v0.1.2", "0.1.2", nil),
        ("v0.1.2", "0.2.0", nil)
    ] as [(String, String, String?)])
    func newerVersion(tag: String, current: String, expected: String?) throws {
        let response = Data(#"{"tag_name": "\#(tag)", "draft": false}"#.utf8)
        #expect(try UpdateCheck.newerVersion(in: response, than: current) == expected)
    }

    @Test("An answer without a version is an error, not \"up to date\"")
    func unexpectedAnswer() {
        #expect(throws: (any Error).self) {
            try UpdateCheck.newerVersion(in: Data(#"{"message": "Not Found"}"#.utf8), than: "0.1.1")
        }
    }
}
