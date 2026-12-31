import AppKit
import PDFKit
@testable import Skra
import SkraCore
import Testing

/// App tests share NSApp and the alert hook, so they run one at a time.
@Suite("App tests", .serialized)
@MainActor
struct AppTests {}

@MainActor
final class DocumentFixture {
    let directory: URL
    let fileURL: URL
    let store: SQLiteStore

    init(pages: [String] = ["Hello world"], options: [CFString: Any] = [:]) throws {
        _ = NSApplication.shared
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("skra-app-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("report.pdf")
        store = try SQLiteStore.inMemory()
        try Self.writePDF(pages, to: fileURL, options: options)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    static func writePDF(_ pages: [String], to url: URL, options: [CFString: Any] = [:]) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, options as CFDictionary))
        for text in pages {
            context.beginPDFPage(nil)
            for (index, line) in text.split(separator: "\n").enumerated() {
                let font = try #require(NSFont(name: "Helvetica", size: 14))
                context.textPosition = CGPoint(x: 72, y: 700 - index * 20)
                CTLineDraw(CTLineCreateWithAttributedString(
                    NSAttributedString(string: String(line), attributes: [.font: font])
                ), context)
            }
            context.endPDFPage()
        }
        context.closePDF()
    }

    func open(_ url: URL? = nil) throws -> DocumentWindowController {
        try DocumentWindowController(
            fileURL: url ?? fileURL,
            store: store,
            colorThemeEngine: ColorThemeEngine(),
            pageImageScanner: PageImageScanner(),
            marginCropEngine: MarginCropEngine(),
            preferences: AppPreferences()
        )
    }

    /// Opens the document on screen and waits for its position to be restored.
    func openOnScreen() async throws -> DocumentWindowController {
        let controller = try open()
        controller.presentAndRestoreScrollPosition()
        try await Task.sleep(for: .milliseconds(200))
        return controller
    }

    func textOnDisk(_ url: URL? = nil) -> String {
        PDFDocument(url: url ?? fileURL)?.string ?? ""
    }
}

/// Runs `body`, answering any alert with `button`. Returns the last alert's text, or `nil` if none appeared.
@MainActor
func clicking(_ button: String, during body: () -> Bool) -> (result: Bool, alertText: String?) {
    var alertText: String?
    let original = NSAlert.present
    defer { NSAlert.present = original }
    NSAlert.present = { alert in
        alertText = alert.messageText + "\n" + alert.informativeText
        guard let index = alert.buttons.firstIndex(where: { $0.title == button }) else {
            Issue.record("No “\(button)” button in alert: \(alertText ?? "")")
            return .abort
        }
        return NSApplication.ModalResponse(
            rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index
        )
    }
    let result = body()
    return (result, alertText)
}

@MainActor
func allSubviews(of view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + allSubviews(of: $0) }
}
