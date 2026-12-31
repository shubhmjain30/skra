import CoreGraphics
import Foundation
import PDFKit

public enum SafePDFWriter {
    /// Atomically writes `document` to `destinationURL`, temporarily restoring `originalCropBoxes`
    /// during the write and restoring the document's active in-memory crop boxes before returning.
    /// - Throws: `SkraError.invalidInput` for empty document (`field: "document"`), non-file URL (`field: "destinationURL"`),
    ///   or out-of-range page keys in `originalCropBoxes` (`field: "originalCropBoxes"`).
    /// - Throws: `SkraError.saveFailed` if temp write or atomic replacement fails.
    public static func writeAtomically(
        document: PDFDocument,
        to destinationURL: URL,
        originalCropBoxes: [Int: CGRect] = [:]
    ) throws {
        let pageCount = document.pageCount
        guard pageCount > 0 else {
            throw SkraError.invalidInput(field: "document", reason: "Document must contain at least one page")
        }

        guard destinationURL.isFileURL else {
            throw SkraError.invalidInput(
                field: "destinationURL",
                reason: "Destination URL must be a file URL"
            )
        }

        let destinationPath = destinationURL.path
        guard !destinationPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SkraError.invalidInput(
                field: "destinationURL",
                reason: "Destination URL path must not be empty"
            )
        }

        for (pageIndex, cropBox) in originalCropBoxes {
            guard pageIndex >= 0 && pageIndex < pageCount else {
                throw SkraError.invalidInput(
                    field: "originalCropBoxes",
                    reason: "Page index \(pageIndex) is outside 0..<\(pageCount)"
                )
            }
            guard cropBox.origin.x.isFinite,
                  cropBox.origin.y.isFinite,
                  cropBox.size.width.isFinite,
                  cropBox.size.height.isFinite,
                  !cropBox.isNull,
                  !cropBox.standardized.isEmpty else {
                throw SkraError.invalidInput(
                    field: "originalCropBoxes",
                    reason: "Crop box for page \(pageIndex) must be finite and non-empty"
                )
            }
        }

        // Replace the file a symlink points to: replaceItemAt fails on the link itself.
        let destinationURL = destinationURL.resolvingSymlinksInPath()
        let fileManager = FileManager.default
        var isDestinationDirectory: ObjCBool = false
        let destinationExists = fileManager.fileExists(
            atPath: destinationPath,
            isDirectory: &isDestinationDirectory
        )
        if destinationExists && isDestinationDirectory.boolValue {
            throw SkraError.saveFailed(path: destinationPath, reason: "Destination path is a directory")
        }

        var activeCropBoxes: [Int: CGRect] = [:]
        activeCropBoxes.reserveCapacity(originalCropBoxes.count)
        for pageIndex in originalCropBoxes.keys {
            guard let page = document.page(at: pageIndex) else {
                throw SkraError.invalidInput(
                    field: "originalCropBoxes",
                    reason: "Page at index \(pageIndex) could not be loaded"
                )
            }
            activeCropBoxes[pageIndex] = page.bounds(for: .cropBox)
        }

        defer {
            for (pageIndex, activeBox) in activeCropBoxes {
                document.page(at: pageIndex)?.setBounds(activeBox, for: .cropBox)
            }
        }

        for (pageIndex, originalBox) in originalCropBoxes {
            document.page(at: pageIndex)?.setBounds(originalBox, for: .cropBox)
        }

        let parentDirectory = destinationURL.deletingLastPathComponent()
        let tempURL = parentDirectory.appendingPathComponent(".skra-tmp-\(UUID().uuidString).pdf")
        var didMoveTempFile = false
        defer {
            if !didMoveTempFile {
                try? fileManager.removeItem(at: tempURL)
            }
        }

        guard document.write(to: tempURL) else {
            throw SkraError.saveFailed(
                path: destinationPath,
                reason: "PDFDocument.write(to:) failed for temporary file"
            )
        }

        let tempFileSize: UInt64
        do {
            let attributes = try fileManager.attributesOfItem(atPath: tempURL.path)
            if let size = attributes[.size] as? UInt64 {
                tempFileSize = size
            } else if let sizeNumber = attributes[.size] as? NSNumber {
                tempFileSize = sizeNumber.uint64Value
            } else {
                tempFileSize = 0
            }
        } catch {
            throw SkraError.saveFailed(
                path: destinationPath,
                reason: "Failed to verify temporary PDF size: \(error.localizedDescription)"
            )
        }

        guard tempFileSize > 0 else {
            throw SkraError.saveFailed(
                path: destinationPath,
                reason: "Written temporary PDF file is empty"
            )
        }

        do {
            if fileManager.fileExists(atPath: destinationPath) {
                _ = try fileManager.replaceItemAt(
                    destinationURL,
                    withItemAt: tempURL,
                    backupItemName: nil,
                    options: []
                )
            } else {
                try fileManager.moveItem(at: tempURL, to: destinationURL)
            }
            didMoveTempFile = true
        } catch {
            throw SkraError.saveFailed(
                path: destinationPath,
                reason: error.localizedDescription
            )
        }
    }
}
