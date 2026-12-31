import CryptoKit
import Darwin
import Foundation
import SkraCore
import Testing

@Suite("FileFingerprint Tests")
struct FileFingerprintTests {
    private func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skra-fp-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    private func isValidDigest(_ digest: String) -> Bool {
        guard digest.count == 64 else { return false }
        let allowed = CharacterSet(charactersIn: "0123456789abcdef")
        return digest.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private func referenceSHA256(for data: Data) -> String {
        var hasher = SHA256()
        let sample = FileFingerprint.sampleByteCount
        if data.count <= 2 * sample {
            hasher.update(data: data)
        } else {
            hasher.update(data: data.prefix(sample))
            hasher.update(data: data.suffix(sample))
        }
        let sizeBE = UInt64(data.count).bigEndian
        withUnsafeBytes(of: sizeBE) { rawBuffer in
            hasher.update(data: Data(rawBuffer))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func deterministicBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            bytes[i] = UInt8((i * 73 + 19) & 0xFF)
        }
        return Data(bytes)
    }

    @Test("Sample byte count constant matches contract")
    func sampleByteCountConstant() {
        #expect(FileFingerprint.sampleByteCount == 65_536)
    }

    @Test("Empty, <= 128 KB, boundary 128 KB, and > 256 KB files produce valid 64-char lowercase hex SHA-256")
    func sizesAndBoundaryDigests() throws {
        try withTempDirectory { dir in
            let sizes = [
                0,
                1,
                4_096,
                65_536,
                131_072, // exact 2 * sampleByteCount boundary
                131_073, // 2 * sampleByteCount + 1 (switches to head+tail sampling)
                300_000  // > 256 KB
            ]
            #expect(!sizes.isEmpty)

            var seen = Set<String>()
            for size in sizes {
                let data = deterministicBytes(count: size)
                let url = dir.appendingPathComponent("file-\(size).pdf")
                try data.write(to: url)

                let fp1 = try FileFingerprint.compute(for: url)
                let fp2 = try FileFingerprint.compute(for: url)

                #expect(isValidDigest(fp1))
                #expect(fp1 == fp2)
                #expect(fp1 == referenceSHA256(for: data))
                seen.insert(fp1)
            }
            #expect(seen.count == sizes.count)
        }
    }

    @Test("Copying, moving, or renaming a file to another directory preserves exact fingerprint")
    func moveCopyRenameInvariance() throws {
        try withTempDirectory { dir in
            let data = deterministicBytes(count: 280_000)
            let originalURL = dir.appendingPathComponent("original.pdf")
            try data.write(to: originalURL)

            let originalFP = try FileFingerprint.compute(for: originalURL)

            let nestedDir = dir.appendingPathComponent("Archive Folder/Sub 2026", isDirectory: true)
            try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)

            let copiedURL = nestedDir.appendingPathComponent("copied name.pdf")
            try FileManager.default.copyItem(at: originalURL, to: copiedURL)
            #expect(try FileFingerprint.compute(for: copiedURL) == originalFP)

            let movedURL = nestedDir.appendingPathComponent("renamed-book-final.pdf")
            try FileManager.default.moveItem(at: originalURL, to: movedURL)
            #expect(try FileFingerprint.compute(for: movedURL) == originalFP)
        }
    }

    @Test("Mutating 1 byte in first 64 KB, 1 byte in last 64 KB, or appending 1 byte changes fingerprint")
    func headTailAndLengthSensitivity() throws {
        try withTempDirectory { dir in
            let baseCount = 300_000
            let baseData = deterministicBytes(count: baseCount)
            let baseURL = dir.appendingPathComponent("base.pdf")
            try baseData.write(to: baseURL)
            let baseFP = try FileFingerprint.compute(for: baseURL)

            // 1. Mutate first byte (index 0) and last byte of head window (index 65_535)
            for headIdx in [0, FileFingerprint.sampleByteCount - 1] {
                var mutated = baseData
                mutated[headIdx] ^= 0x01
                let url = dir.appendingPathComponent("head-\(headIdx).pdf")
                try mutated.write(to: url)
                let fp = try FileFingerprint.compute(for: url)
                #expect(fp != baseFP)
            }

            // 2. Mutate first byte of tail window and final byte of file
            for tailIdx in [baseCount - FileFingerprint.sampleByteCount, baseCount - 1] {
                var mutated = baseData
                mutated[tailIdx] ^= 0x01
                let url = dir.appendingPathComponent("tail-\(tailIdx).pdf")
                try mutated.write(to: url)
                let fp = try FileFingerprint.compute(for: url)
                #expect(fp != baseFP)
            }

            // 3. Append 1 byte (even on all-zero data where head and tail 64 KB remain all zeros)
            let zeroA = Data(repeating: 0, count: 300_000)
            let zeroB = Data(repeating: 0, count: 300_001)
            let urlZeroA = dir.appendingPathComponent("zero-a.pdf")
            let urlZeroB = dir.appendingPathComponent("zero-b.pdf")
            try zeroA.write(to: urlZeroA)
            try zeroB.write(to: urlZeroB)
            #expect(try FileFingerprint.compute(for: urlZeroA) != (try FileFingerprint.compute(for: urlZeroB)))

            // 4. Mutating middle byte in <= 131_072 byte file changes digest
            var boundarySmall = deterministicBytes(count: 131_072)
            let boundarySmallURL1 = dir.appendingPathComponent("b1.pdf")
            try boundarySmall.write(to: boundarySmallURL1)
            boundarySmall[65_536] ^= 0xFF
            let boundarySmallURL2 = dir.appendingPathComponent("b2.pdf")
            try boundarySmall.write(to: boundarySmallURL2)
            #expect(try FileFingerprint.compute(for: boundarySmallURL1) != (try FileFingerprint.compute(for: boundarySmallURL2)))
        }
    }

    @Test("Missing file throws SkraError.fileNotFound with exact path")
    func missingFileThrowsNotFound() throws {
        try withTempDirectory { dir in
            let missingURL = dir.appendingPathComponent("does-not-exist.pdf")
            do {
                _ = try FileFingerprint.compute(for: missingURL)
                Issue.record("Expected SkraError.fileNotFound")
            } catch let error as SkraError {
                #expect(error == .fileNotFound(path: missingURL.path))
            } catch {
                Issue.record("Expected SkraError, got raw error: \(error)")
            }
        }
    }

    @Test("Non-file URL and directory URL throw SkraError.fileUnreadable")
    func nonFileAndDirectoryThrowUnreadable() throws {
        let remoteURL = URL(string: "https://example.com/document.pdf")!
        do {
            _ = try FileFingerprint.compute(for: remoteURL)
            Issue.record("Expected SkraError.fileUnreadable for remote URL")
        } catch let error as SkraError {
            if case .fileUnreadable(let path, let reason) = error {
                #expect(path == remoteURL.absoluteString)
                #expect(!reason.isEmpty)
            } else {
                Issue.record("Expected SkraError.fileUnreadable, got \(error)")
            }
        } catch {
            Issue.record("Expected SkraError, got raw error: \(error)")
        }

        try withTempDirectory { dir in
            do {
                _ = try FileFingerprint.compute(for: dir)
                Issue.record("Expected SkraError.fileUnreadable for directory")
            } catch let error as SkraError {
                if case .fileUnreadable(let path, let reason) = error {
                    #expect(path == dir.path)
                    #expect(!reason.isEmpty)
                } else {
                    Issue.record("Expected SkraError.fileUnreadable, got \(error)")
                }
            } catch {
                Issue.record("Expected SkraError, got raw error: \(error)")
            }
        }
    }

    @Test("Unreadable permission-denied file wraps error into SkraError.fileUnreadable")
    func unreadablePermissionsWrappedInSkraError() throws {
        guard geteuid() != 0 else { return }
        try withTempDirectory { dir in
            let lockedURL = dir.appendingPathComponent("locked.pdf")
            try Data("secret".utf8).write(to: lockedURL)
            #expect(chmod(lockedURL.path, 0o000) == 0)
            defer { _ = chmod(lockedURL.path, 0o600) }

            do {
                _ = try FileFingerprint.compute(for: lockedURL)
                Issue.record("Expected SkraError.fileUnreadable on chmod 000 file")
            } catch let error as SkraError {
                if case .fileUnreadable(let path, let reason) = error {
                    #expect(path == lockedURL.path)
                    #expect(!reason.isEmpty)
                } else {
                    Issue.record("Expected SkraError.fileUnreadable, got \(error)")
                }
            } catch {
                Issue.record("Raw Foundation error escaped FileFingerprint: \(error)")
            }
        }
    }
}
