import Foundation
import PDFKit
import Quartz

public enum CompressionPreset: String, CaseIterable, Sendable {
    case screen, balanced, print

    public var title: String {
        switch self {
        case .screen: return "Screen"
        case .balanced: return "Balanced"
        case .print: return "Print"
        }
    }

    public var dotsPerInch: Int {
        switch self {
        case .screen: return 96
        case .balanced: return 150
        case .print: return 300
        }
    }

    public var jpegQuality: Double {
        switch self {
        case .screen: return 0.5
        case .balanced: return 0.65
        case .print: return 0.85
        }
    }
}

public enum PDFCompressor {
    /// Returns `document` with its images scaled down and saved as JPEG. Text, links and outlines
    /// are kept. The result can be larger than the original if its images were already small.
    public static func compress(_ document: PDFDocument, preset: CompressionPreset) throws -> Data {
        let properties: [String: Any] = [
            "Name": "Skra \(preset.title)",
            "FilterType": 1,
            "Domains": ["Applications": true],
            "FilterData": ["ColorSettings": ["ImageSettings": [
                "ImageCompression": "ImageJPEGCompress",
                "Compression Quality": preset.jpegQuality,
                "ImageScaleSettings": [
                    "ImageResolution": preset.dotsPerInch,
                    "ImageScaleInterpolate": 3,
                ],
            ]]],
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("skra-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        guard let filter = QuartzFilter(properties: properties),
              document.write(to: url, withOptions: [PDFDocumentWriteOption(rawValue: "QuartzFilter"): filter]),
              let data = try? Data(contentsOf: url),
              PDFDocument(data: data)?.pageCount == document.pageCount
        else {
            throw SkraError.saveFailed(path: url.path, reason: "The PDF could not be compressed")
        }
        return data
    }
}
