import CryptoKit
import Foundation

public enum FileFingerprint {
    public static let sampleByteCount: Int = 65_536

    private static let hexCharacters: [Character] = Array("0123456789abcdef")

    /// Computes a deterministic 64-character lowercase hex SHA-256 fingerprint.
    /// - Throws: `SkraError.fileNotFound(path:)` if the file path does not exist.
    /// - Throws: `SkraError.fileUnreadable(path:reason:)` if `url` is not a file URL, is a directory, or cannot be opened/read.
    public static func compute(for url: URL) throws -> String {
        guard url.isFileURL else {
            throw SkraError.fileUnreadable(path: url.absoluteString, reason: "Not a file URL")
        }

        let path = url.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw SkraError.fileNotFound(path: path)
        }
        guard !isDirectory.boolValue else {
            throw SkraError.fileUnreadable(path: path, reason: "Path is a directory")
        }

        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer {
                try? handle.close()
            }

            let fileSize = try handle.seekToEnd()
            var hasher = SHA256()

            let fullHashThreshold = UInt64(2 * sampleByteCount)
            if fileSize <= fullHashThreshold {
                if fileSize > 0 {
                    try handle.seek(toOffset: 0)
                    let fullData = try readExact(from: handle, count: Int(fileSize), path: path)
                    hasher.update(data: fullData)
                }
            } else {
                try handle.seek(toOffset: 0)
                let headChunk = try readExact(from: handle, count: sampleByteCount, path: path)
                hasher.update(data: headChunk)

                try handle.seek(toOffset: fileSize - UInt64(sampleByteCount))
                let tailChunk = try readExact(from: handle, count: sampleByteCount, path: path)
                hasher.update(data: tailChunk)
            }

            let sizeBytes = withUnsafeBytes(of: fileSize.bigEndian) { Data($0) }
            hasher.update(data: sizeBytes)

            let digest = hasher.finalize()
            var hex = ""
            hex.reserveCapacity(64)
            for byte in digest {
                hex.append(hexCharacters[Int(byte >> 4)])
                hex.append(hexCharacters[Int(byte & 0x0F)])
            }
            return hex
        } catch let error as SkraError {
            throw error
        } catch {
            throw SkraError.fileUnreadable(path: path, reason: error.localizedDescription)
        }
    }

    private static func readExact(from handle: FileHandle, count: Int, path: String) throws -> Data {
        guard count > 0 else {
            return Data()
        }

        var buffer = Data()
        buffer.reserveCapacity(count)

        while buffer.count < count {
            let remaining = count - buffer.count
            guard let chunk = try handle.read(upToCount: remaining), !chunk.isEmpty else {
                throw SkraError.fileUnreadable(
                    path: path,
                    reason: "Unexpected end of file while reading \(count) bytes"
                )
            }
            buffer.append(chunk)
        }

        return buffer
    }
}
