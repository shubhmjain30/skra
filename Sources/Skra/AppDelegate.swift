import AppKit
import os
import SkraCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private static let logger = Logger(subsystem: "dev.skra.Skra", category: "AppDelegate")

    private let store: SQLiteStore
    private let isUsingInMemoryFallback: Bool
    private let databaseInitErrorMessage: String?

    let colorThemeEngine = ColorThemeEngine()
    let pageImageScanner = PageImageScanner()
    let marginCropEngine = MarginCropEngine()

    private(set) var preferences: AppPreferences

    private var documentControllers: [DocumentWindowController] = []
    private var continueReadingWindow: NSWindow?
    private var continueReadingViewModel: ContinueReadingViewModel?
    private var settingsWindow: NSWindow?
    private var settingsViewModel: SettingsViewModel?

    private var libraryWindow: NSWindow?
    private var libraryModel: LibraryViewModel?

    private var hasFinishedLaunching: Bool = false
    private var isRestoringSessionTabs: Bool = false
    private var pendingExternalURLs: [URL] = []
    /// Tabs from the last session whose disk is not connected, kept so they can reopen later.
    private var unavailableTabs: [OpenTabEntry] = []
    private var isTerminating: Bool = false
    private var isCheckingForUpdates: Bool = false
    private static let downloadPage = URL(string: "https://github.com/shubhmjain30/skra/releases/latest")!

    override init() {
        let dbURL = Self.defaultDatabaseURL()
        do {
            self.store = try SQLiteStore(databaseURL: dbURL)
            self.isUsingInMemoryFallback = false
            self.databaseInitErrorMessage = nil
        } catch {
            self.databaseInitErrorMessage = error.localizedDescription
            self.isUsingInMemoryFallback = true
            do {
                self.store = try SQLiteStore.inMemory()
            } catch {
                fatalError("Failed to initialize fallback in-memory SQLiteStore: \(error)")
            }
        }

        self.preferences = (try? store.loadPreferences()) ?? AppPreferences()
        super.init()
    }

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

        if let dbError = databaseInitErrorMessage {
            NSAlert.presentWarning(
                title: "Local Database Unavailable",
                message: "Skra could not open its database at ~/Library/Application Support/Skra/skra.sqlite (\(dbError)).\n\n"
                    + "Continuing with a temporary in-memory store for this session. PDFs remain readable, "
                    + "but reading positions and preferences will not be saved after quitting.",
                buttonTitle: "Continue"
            )
        }

        hasFinishedLaunching = true

        var startupURLs = pendingExternalURLs
        pendingExternalURLs.removeAll()

        let cliURLs = Self.parseCommandLinePDFURLs()
        for url in cliURLs where !startupURLs.contains(url) {
            startupURLs.append(url)
        }

        isRestoringSessionTabs = true
        let restoredCount = restorePreviousSessionTabs()

        if !startupURLs.isEmpty {
            openDocuments(at: startupURLs, addToCurrentTabGroup: restoredCount > 0)
        } else if restoredCount == 0 {
            showContinueReadingWindow()
        }

        isRestoringSessionTabs = false
        persistOpenTabsIfNotTerminating()

        NSApp.activate(ignoringOtherApps: true)

        // Only people who have used the library need it kept up to date.
        if FileManager.default.fileExists(atPath: Self.libraryDatabaseURL.path) {
            loadLibrary()?.update()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        libraryModel?.update()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let fileURLs = urls.filter(\.isFileURL).map(\.standardizedFileURL)
        guard !fileURLs.isEmpty else { return }

        if !hasFinishedLaunching {
            pendingExternalURLs.append(contentsOf: fileURLs)
            return
        }

        openDocuments(at: fileURLs, addToCurrentTabGroup: true)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showContinueReadingWindow()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        documentControllers.allSatisfy { $0.confirmClose() } ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
        for controller in documentControllers {
            controller.flushReadingStateSync()
        }
        let entries = collectOpenTabEntries()
        do {
            try store.saveOpenTabs(entries)
        } catch {
            Self.logger.error("Failed to persist open tabs on termination: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Opening Documents & Session Restore

    private func isFingerprintOpen(
        _ fingerprint: String,
        excluding excludedController: DocumentWindowController? = nil
    ) -> Bool {
        documentControllers.contains { controller in
            controller !== excludedController && controller.fingerprint == fingerprint
        }
    }

    private func openDocuments(at urls: [URL], addToCurrentTabGroup: Bool) {
        var anchorWindow: NSWindow? = addToCurrentTabGroup ? activeDocumentController()?.window : nil

        for url in urls {
            if let opened = openDocument(at: url, tabbedIn: anchorWindow) {
                anchorWindow = opened.window
            }
        }
    }

    @discardableResult
    func openDocument(at url: URL, tabbedIn anchorWindow: NSWindow? = nil) -> DocumentWindowController? {
        let standardized = url.standardizedFileURL

        if let existing = documentControllers.first(where: { $0.fileURL == standardized }) {
            existing.window?.makeKeyAndOrderFront(nil)
            return existing
        }

        guard FileManager.default.fileExists(atPath: standardized.path) else {
            NSAlert.presentWarning(
                title: "File Not Found",
                message: "Could not find the PDF at:\n\(standardized.path)"
            )
            return nil
        }

        do {
            let controller = try DocumentWindowController(
                fileURL: standardized,
                store: store,
                colorThemeEngine: colorThemeEngine,
                pageImageScanner: pageImageScanner,
                marginCropEngine: marginCropEngine,
                preferences: preferences
            )

            controller.isFingerprintInUseByOtherController = { [weak self] fp, excluding in
                self?.isFingerprintOpen(fp, excluding: excluding) ?? false
            }
            controller.onWindowClosed = { [weak self] closed in
                self?.handleDocumentControllerClosed(closed)
            }
            controller.onDocumentStateMutated = { [weak self] in
                self?.continueReadingViewModel?.reload()
                self?.settingsViewModel?.refreshDiagnostics()
                self?.persistOpenTabsIfNotTerminating()
            }

            documentControllers.append(controller)

            if let anchorWindow, let newWindow = controller.window {
                if let tabGroup = anchorWindow.tabGroup {
                    tabGroup.addWindow(newWindow)
                    tabGroup.selectedWindow = newWindow
                } else {
                    anchorWindow.addTabbedWindow(newWindow, ordered: .above)
                }
                newWindow.makeKeyAndOrderFront(nil)
                controller.scheduleInitialScrollRestore()
            } else if let newWindow = controller.window {
                newWindow.tabbingMode = .disallowed
                controller.presentAndRestoreScrollPosition()
                newWindow.tabbingMode = .preferred
            } else {
                controller.presentAndRestoreScrollPosition()
            }

            continueReadingWindow?.orderOut(nil)
            continueReadingViewModel?.reload()
            settingsViewModel?.refreshDiagnostics()
            persistOpenTabsIfNotTerminating()
            return controller
        } catch {
            NSAlert.presentWarning(
                title: "Could Not Open PDF",
                message: error.localizedDescription
            )
            return nil
        }
    }

    private func restorePreviousSessionTabs() -> Int {
        guard let savedTabs = try? store.loadOpenTabs(), !savedTabs.isEmpty else {
            return 0
        }

        var groups: [Int: [OpenTabEntry]] = [:]
        for entry in savedTabs {
            groups[entry.windowGroup, default: []].append(entry)
        }

        var restoredTotal = 0
        for groupID in groups.keys.sorted() {
            let orderedTabs = (groups[groupID] ?? []).sorted { $0.tabOrder < $1.tabOrder }
            var groupAnchor: NSWindow?

            for entry in orderedTabs {
                let url = URL(fileURLWithPath: entry.filePath).standardizedFileURL
                guard FileManager.default.fileExists(atPath: url.path) else {
                    if entry.isOnDisconnectedVolume {
                        unavailableTabs.append(entry)
                    }
                    continue
                }
                if let controller = openDocument(at: url, tabbedIn: groupAnchor) {
                    groupAnchor = controller.window
                    restoredTotal += 1
                }
            }
        }

        return restoredTotal
    }

    private func handleDocumentControllerClosed(_ controller: DocumentWindowController) {
        documentControllers.removeAll { $0 === controller }
        continueReadingViewModel?.reload()
        settingsViewModel?.refreshDiagnostics()
        persistOpenTabsIfNotTerminating()
    }

    private func persistOpenTabsIfNotTerminating() {
        guard !isTerminating, !isRestoringSessionTabs else { return }
        let entries = collectOpenTabEntries()
        do {
            try store.saveOpenTabs(entries)
        } catch {
            Self.logger.error("Failed to persist open tabs: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func collectOpenTabEntries() -> [OpenTabEntry] {
        var controllerByWindowID: [ObjectIdentifier: DocumentWindowController] = [:]
        for controller in documentControllers {
            if let window = controller.window {
                controllerByWindowID[ObjectIdentifier(window)] = controller
            }
        }

        var groupIndexByTabGroup: [ObjectIdentifier: Int] = [:]
        var nextGroupIndex = 0
        var tabCountByGroup: [Int: Int] = [:]
        var seenControllers = Set<ObjectIdentifier>()
        var entries: [OpenTabEntry] = []

        for controller in documentControllers {
            let controllerID = ObjectIdentifier(controller)
            guard !seenControllers.contains(controllerID) else { continue }
            guard let window = controller.window else { continue }

            if let tabGroup = window.tabGroup {
                let groupKey = ObjectIdentifier(tabGroup)
                let groupID: Int
                if let existing = groupIndexByTabGroup[groupKey] {
                    groupID = existing
                } else {
                    groupID = nextGroupIndex
                    nextGroupIndex += 1
                    groupIndexByTabGroup[groupKey] = groupID
                }

                for tabWindow in tabGroup.windows {
                    guard let tabController = controllerByWindowID[ObjectIdentifier(tabWindow)] else {
                        continue
                    }
                    let tabControllerID = ObjectIdentifier(tabController)
                    guard seenControllers.insert(tabControllerID).inserted else { continue }

                    let order = tabCountByGroup[groupID, default: 0]
                    tabCountByGroup[groupID] = order + 1
                    entries.append(
                        OpenTabEntry(
                            windowGroup: groupID,
                            tabOrder: order,
                            fingerprint: tabController.fingerprint,
                            filePath: tabController.fileURL.path
                        )
                    )
                }
            } else {
                seenControllers.insert(controllerID)
                let groupID = nextGroupIndex
                nextGroupIndex += 1
                entries.append(
                    OpenTabEntry(
                        windowGroup: groupID,
                        tabOrder: 0,
                        fingerprint: controller.fingerprint,
                        filePath: controller.fileURL.path
                    )
                )
            }
        }

        let openPaths = Set(entries.map(\.filePath))
        for tab in unavailableTabs where !openPaths.contains(tab.filePath) {
            entries.append(
                OpenTabEntry(
                    windowGroup: nextGroupIndex + tab.windowGroup,
                    tabOrder: tab.tabOrder,
                    fingerprint: tab.fingerprint,
                    filePath: tab.filePath
                )
            )
        }

        return entries
    }

    private func activeDocumentController() -> DocumentWindowController? {
        // Commands must not reach a PDF hidden behind Settings, the launcher or a sheet.
        if let keyWindow = NSApp.keyWindow,
           keyWindow === settingsWindow || keyWindow === continueReadingWindow
                || keyWindow === libraryWindow || keyWindow.isSheet
        {
            return nil
        }
        if let keyWindow = NSApp.keyWindow,
           let match = documentControllers.first(where: { $0.window === keyWindow })
        {
            return match
        }
        if let mainWindow = NSApp.mainWindow,
           let match = documentControllers.first(where: { $0.window === mainWindow })
        {
            return match
        }
        return documentControllers.last
    }

    // MARK: - Continue Reading & Settings Windows

    private func showContinueReadingWindow() {
        if let existing = continueReadingWindow {
            continueReadingViewModel?.reload()
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let viewModel = ContinueReadingViewModel(
            store: store,
            colorThemeEngine: colorThemeEngine,
            pageImageScanner: pageImageScanner,
            defaultTheme: preferences.defaultTheme,
            isFingerprintOpen: { [weak self] fp in
                self?.isFingerprintOpen(fp) ?? false
            },
            onOpenDocument: { [weak self] url in
                self?.openDocument(at: url, tabbedIn: nil)
            },
            onOpenFilePanel: { [weak self] in
                self?.openDocumentPanel(nil)
            }
        )
        self.continueReadingViewModel = viewModel

        let hosting = NSHostingController(rootView: ContinueReadingView(viewModel: viewModel))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Skra — Continue Reading"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 660, height: 500))
        window.minSize = NSSize(width: 540, height: 380)
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)

        self.continueReadingWindow = window
    }

    private static var libraryDatabaseURL: URL {
        defaultDatabaseURL().deletingLastPathComponent().appendingPathComponent("library.sqlite")
    }

    private func loadLibrary() -> LibraryViewModel? {
        if let libraryModel { return libraryModel }
        do {
            let model = LibraryViewModel(
                library: try LibraryStore(databaseURL: Self.libraryDatabaseURL), store: store
            ) { [weak self] url, hit in
                guard let controller = self?.openDocument(at: url), let hit else { return }
                controller.showSearchResult(pageIndex: hit.pageIndex, text: hit.matchedText)
            }
            libraryModel = model
            return model
        } catch {
            NSAlert.presentWarning(title: "Could Not Open Library", message: error.localizedDescription)
            return nil
        }
    }

    @objc func openLibrary(_ sender: Any?) {
        guard let model = loadLibrary() else { return }
        model.reload()
        model.update()
        if let libraryWindow {
            libraryWindow.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: LibraryView(model: model)))
        window.title = "Library"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 720, height: 560))
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        libraryWindow = window
    }

    private func showSettingsWindow() {
        if let existing = settingsWindow {
            settingsViewModel?.refreshDiagnostics()
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let viewModel = SettingsViewModel(
            store: store,
            pageImageScanner: pageImageScanner,
            initialPreferences: preferences,
            isUsingInMemoryFallback: isUsingInMemoryFallback,
            onPreferencesUpdated: { [weak self] updated in
                self?.handlePreferencesUpdated(updated)
            }
        )
        self.settingsViewModel = viewModel

        let hosting = NSHostingController(rootView: SettingsView(viewModel: viewModel))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Skra Settings"
        window.styleMask = [.titled, .closable, .resizable]
        window.minSize = NSSize(width: 480, height: 420)
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)

        self.settingsWindow = window
    }

    private func handlePreferencesUpdated(_ updated: AppPreferences) {
        preferences = updated
        for controller in documentControllers {
            controller.applyUpdatedPreferences(updated)
        }
        continueReadingViewModel?.updateDefaultTheme(updated.defaultTheme)
    }

    // MARK: - Updates

    @objc private func checkForUpdates(_ sender: Any?) {
        guard !isCheckingForUpdates else { return }
        isCheckingForUpdates = true
        Task {
            defer { isCheckingForUpdates = false }
            let answer: Result<Data, any Error>
            do {
                let url = URL(string: "https://api.github.com/repos/shubhmjain30/skra/releases/latest")!
                let session = URLSession(configuration: .ephemeral)
                defer { session.finishTasksAndInvalidate() }
                answer = .success(try await session.data(from: url).0)
            } catch {
                answer = .failure(error)
            }
            let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            if Self.presentUpdateResult(answer, current: current) {
                NSWorkspace.shared.open(Self.downloadPage)
            }
        }
    }

    /// Returns whether the user chose to open the download page.
    static func presentUpdateResult(_ answer: Result<Data, any Error>, current: String) -> Bool {
        let alert = NSAlert()
        do {
            if let version = try UpdateCheck.newerVersion(in: answer.get(), than: current) {
                alert.messageText = "Skra \(version) is available"
                alert.informativeText = "You have Skra \(current). To update, download the new version, quit Skra, "
                    + "and replace the copy in Applications."
                alert.addButton(withTitle: "Open Download Page")
                alert.addButton(withTitle: "Not Now")
                return NSAlert.present(alert) == .alertFirstButtonReturn
            }
            alert.messageText = "Skra is up to date"
            alert.informativeText = "You have Skra \(current), the latest version."
        } catch {
            alert.alertStyle = .warning
            alert.messageText = "Could not check for updates"
            alert.informativeText = error is DecodingError
                ? "GitHub gave an unexpected answer. Try again later."
                : error.localizedDescription
        }
        alert.addButton(withTitle: "OK")
        _ = NSAlert.present(alert)
        return false
    }

    // MARK: - Menu Bar Setup

    private func setupMainMenu() {
        let mainMenu = NSMenu(title: "MainMenu")

        // App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Skra")
        appMenu.addItem(
            withTitle: "About Skra",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        let updateItem = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(checkForUpdates(_:)),
            keyEquivalent: ""
        )
        updateItem.target = self
        appMenu.addItem(updateItem)
        appMenu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(openSettings(_:)),
            keyEquivalent: ","
        )
        settingsItem.target = self
        appMenu.addItem(settingsItem)

        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Hide Skra",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthersItem = NSMenuItem(
            title: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)
        appMenu.addItem(
            withTitle: "Show All",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit Skra",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File Menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")

        let openItem = NSMenuItem(
            title: "Open…",
            action: #selector(openDocumentPanel(_:)),
            keyEquivalent: "o"
        )
        openItem.target = self
        fileMenu.addItem(openItem)

        let continueItem = NSMenuItem(
            title: "Continue Reading",
            action: #selector(showContinueReading(_:)),
            keyEquivalent: "O"
        )
        continueItem.keyEquivalentModifierMask = [.command, .shift]
        continueItem.target = self
        fileMenu.addItem(continueItem)

        let libraryItem = NSMenuItem(title: "Library", action: #selector(openLibrary(_:)), keyEquivalent: "L")
        libraryItem.keyEquivalentModifierMask = [.command, .shift]
        libraryItem.target = self
        fileMenu.addItem(libraryItem)

        fileMenu.addItem(.separator())

        fileMenu.addItem(
            withTitle: "Close Tab",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )

        let saveItem = NSMenuItem(
            title: "Save",
            action: #selector(saveCurrentDocument(_:)),
            keyEquivalent: "s"
        )
        saveItem.target = self
        fileMenu.addItem(saveItem)

        fileMenu.addItem(.separator())
        let printItem = NSMenuItem(
            title: "Print…",
            action: #selector(printCurrentDocument(_:)),
            keyEquivalent: "p"
        )
        printItem.target = self
        fileMenu.addItem(printItem)

        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit Menu (standard text editing for Continue Reading search bar & PDF text selection)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())

        let findItem = NSMenuItem(
            title: "Find…",
            action: #selector(openSearchInCurrentDocument(_:)),
            keyEquivalent: "f"
        )
        findItem.target = self
        editMenu.addItem(findItem)

        let findNextItem = NSMenuItem(
            title: "Find Next",
            action: #selector(findNextInCurrentDocument(_:)),
            keyEquivalent: "g"
        )
        findNextItem.target = self
        editMenu.addItem(findNextItem)

        let findPrevItem = NSMenuItem(
            title: "Find Previous",
            action: #selector(findPreviousInCurrentDocument(_:)),
            keyEquivalent: "G"
        )
        findPrevItem.keyEquivalentModifierMask = [.command, .shift]
        findPrevItem.target = self
        editMenu.addItem(findPrevItem)

        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // View Menu
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")

        let toggleSidebarItem = NSMenuItem(
            title: "Toggle Sidebar",
            action: #selector(toggleSidebar(_:)),
            keyEquivalent: "s"
        )
        toggleSidebarItem.keyEquivalentModifierMask = [.command, .option]
        toggleSidebarItem.target = self
        viewMenu.addItem(toggleSidebarItem)

        viewMenu.addItem(.separator())

        let displayModeItems: [(DisplayMode, String)] = [
            (.continuous, "1"),
            (.single, "2"),
            (.book, "3"),
        ]
        for (mode, key) in displayModeItems {
            let item = NSMenuItem(
                title: mode.displayName,
                action: #selector(selectDisplayMode(_:)),
                keyEquivalent: key
            )
            item.representedObject = mode
            item.target = self
            viewMenu.addItem(item)
        }

        let coverItem = NSMenuItem(
            title: "First Page Is Cover",
            action: #selector(toggleFirstPageIsCover(_:)),
            keyEquivalent: ""
        )
        coverItem.target = self
        viewMenu.addItem(coverItem)

        viewMenu.addItem(.separator())

        let marginCropItem = NSMenuItem(
            title: "Trim Margins",
            action: #selector(toggleMarginCrop(_:)),
            keyEquivalent: "M"
        )
        marginCropItem.keyEquivalentModifierMask = [.command, .shift]
        marginCropItem.target = self
        viewMenu.addItem(marginCropItem)

        viewMenu.addItem(.separator())

        viewMenu.addItem(paletteItem("Split Side by Side", .splitSideBySide, "\\", [.command, .control]))
        viewMenu.addItem(paletteItem("Split Stacked", .splitStacked, "\\", [.command, .option]))
        viewMenu.addItem(paletteItem("Pin Region…", .pinRegion, "p", [.command, .control]))
        viewMenu.addItem(paletteItem("Close Split View", .closeSplit))

        viewMenu.addItem(.separator())

        // Theme submenu
        let themeMenuItem = NSMenuItem(title: "Theme", action: nil, keyEquivalent: "")
        let themeSubmenu = NSMenu(title: "Theme")

        for theme in ColorTheme.allCases {
            let item = NSMenuItem(
                title: theme.displayName,
                action: #selector(selectTheme(_:)),
                keyEquivalent: ""
            )
            item.representedObject = theme
            item.target = self
            themeSubmenu.addItem(item)
        }

        themeSubmenu.addItem(.separator())

        let defaultThemeItem = NSMenuItem(
            title: "Use App Default Theme",
            action: #selector(selectTheme(_:)),
            keyEquivalent: ""
        )
        defaultThemeItem.representedObject = nil
        defaultThemeItem.target = self
        themeSubmenu.addItem(defaultThemeItem)

        themeMenuItem.submenu = themeSubmenu
        viewMenu.addItem(themeMenuItem)

        let preservePhotosItem = NSMenuItem(
            title: "Preserve Photos",
            action: #selector(togglePreservePhotos(_:)),
            keyEquivalent: ""
        )
        preservePhotosItem.target = self
        viewMenu.addItem(preservePhotosItem)

        // Dark-Page Auto/Override submenu
        let darkOverrideMenuItem = NSMenuItem(title: "Dark-Page Detection", action: nil, keyEquivalent: "")
        let darkOverrideSubmenu = NSMenu(title: "Dark-Page Detection")

        let darkOverrideOptions: [(String, Bool?)] = [
            ("Automatic", nil),
            ("Treat as Already Dark (Skip Inversion)", true),
            ("Force Dark Inversion", false),
        ]
        for (title, value) in darkOverrideOptions {
            let item = NSMenuItem(
                title: title,
                action: #selector(selectDarkPageOverride(_:)),
                keyEquivalent: ""
            )
            item.representedObject = value
            item.target = self
            darkOverrideSubmenu.addItem(item)
        }

        darkOverrideMenuItem.submenu = darkOverrideSubmenu
        viewMenu.addItem(darkOverrideMenuItem)

        viewMenu.addItem(.separator())

        let progressBarItem = NSMenuItem(
            title: "Show Progress Bar",
            action: #selector(toggleShowProgressBar(_:)),
            keyEquivalent: ""
        )
        progressBarItem.target = self
        viewMenu.addItem(progressBarItem)

        viewMenu.addItem(.separator())

        let zoomInItem = NSMenuItem(title: "Zoom In", action: #selector(zoomIn(_:)), keyEquivalent: "=")
        zoomInItem.target = self
        viewMenu.addItem(zoomInItem)

        let zoomOutItem = NSMenuItem(title: "Zoom Out", action: #selector(zoomOut(_:)), keyEquivalent: "-")
        zoomOutItem.target = self
        viewMenu.addItem(zoomOutItem)

        let actualSizeItem = NSMenuItem(title: "Actual Size", action: #selector(zoomActualSize(_:)), keyEquivalent: "0")
        actualSizeItem.target = self
        viewMenu.addItem(actualSizeItem)

        let zoomFitItem = NSMenuItem(title: "Zoom to Fit", action: #selector(zoomToFit(_:)), keyEquivalent: "9")
        zoomFitItem.target = self
        viewMenu.addItem(zoomFitItem)

        viewMenu.addItem(.separator())

        let fullscreenItem = NSMenuItem(
            title: "Distraction-Free Fullscreen",
            action: #selector(toggleDistractionFreeFullscreen(_:)),
            keyEquivalent: "f"
        )
        fullscreenItem.keyEquivalentModifierMask = [.command, .control]
        fullscreenItem.target = self
        viewMenu.addItem(fullscreenItem)

        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // Go Menu
        let goMenuItem = NSMenuItem()
        let goMenu = NSMenu(title: "Go")

        let commandPaletteItem = NSMenuItem(
            title: "Command Palette…",
            action: #selector(openCommandPalette(_:)),
            keyEquivalent: "k"
        )
        commandPaletteItem.target = self
        goMenu.addItem(commandPaletteItem)

        let goToPageItem = NSMenuItem(
            title: "Go to Page…",
            action: #selector(openGoToPage(_:)),
            keyEquivalent: "g"
        )
        goToPageItem.keyEquivalentModifierMask = [.command, .option]
        goToPageItem.target = self
        goMenu.addItem(goToPageItem)

        goMenu.addItem(.separator())

        let backItem = NSMenuItem(
            title: "Back",
            action: #selector(navigateBack(_:)),
            keyEquivalent: "["
        )
        backItem.target = self
        goMenu.addItem(backItem)

        let forwardItem = NSMenuItem(
            title: "Forward",
            action: #selector(navigateForward(_:)),
            keyEquivalent: "]"
        )
        forwardItem.target = self
        goMenu.addItem(forwardItem)

        goMenu.addItem(.separator())

        let toggleBookmarkItem = NSMenuItem(
            title: "Toggle Bookmark",
            action: #selector(toggleBookmark(_:)),
            keyEquivalent: "d"
        )
        toggleBookmarkItem.target = self
        goMenu.addItem(toggleBookmarkItem)

        let showBookmarksItem = NSMenuItem(
            title: "Show Bookmarks",
            action: #selector(showBookmarksSidebar(_:)),
            keyEquivalent: "b"
        )
        showBookmarksItem.keyEquivalentModifierMask = [.command, .option]
        showBookmarksItem.target = self
        goMenu.addItem(showBookmarksItem)

        goMenuItem.submenu = goMenu
        mainMenu.addItem(goMenuItem)

        // Annotate Menu
        let annotateMenuItem = NSMenuItem()
        let annotateMenu = NSMenu(title: "Annotate")
        let annotateItems: [(String, Selector, String)] = [
            ("Highlight", #selector(highlightSelection(_:)), "h"),
            ("Underline", #selector(underlineSelection(_:)), "u"),
            ("Strikethrough", #selector(strikeSelection(_:)), ""),
            ("Add Note…", #selector(addNote(_:)), "n"),
            ("Snip Diagram…", #selector(snipRegion(_:)), "s"),
            ("Place Signature…", #selector(placeSignature(_:)), ""),
            ("Draw New Signature…", #selector(drawSignature(_:)), ""),
            ("Export Notes…", #selector(exportNotes(_:)), "e"),
        ]
        for (title, action, key) in annotateItems {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = [.command, .control]
            item.target = self
            annotateMenu.addItem(item)
        }
        annotateMenuItem.submenu = annotateMenu
        mainMenu.addItem(annotateMenuItem)

        // Document Menu
        let documentMenuItem = NSMenuItem()
        let documentMenu = NSMenu(title: "Document")
        documentMenu.addItem(paletteItem("Organize Pages…", .organizePages, "o", [.command, .control]))
        documentMenu.addItem(.separator())
        documentMenu.addItem(paletteItem("Recognize Text on This Page", .recognizePage))
        documentMenu.addItem(paletteItem("Recognize Text in Document", .recognizeDocument))
        documentMenu.addItem(.separator())
        let compressItem = NSMenuItem(title: "Save Compressed Copy", action: nil, keyEquivalent: "")
        let compressMenu = NSMenu(title: "Save Compressed Copy")
        let compressActions: [(CompressionPreset, CommandPaletteActionID)] = [
            (.screen, .compressScreen), (.balanced, .compressBalanced), (.print, .compressPrint),
        ]
        for (preset, action) in compressActions {
            let quality = Int(preset.jpegQuality * 100)
            compressMenu.addItem(paletteItem(
                "\(preset.title) (\(preset.dotsPerInch) dpi, \(quality)% quality)…", action
            ))
        }
        compressItem.submenu = compressMenu
        documentMenu.addItem(compressItem)
        documentMenuItem.submenu = documentMenu
        mainMenu.addItem(documentMenuItem)

        // Window Menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")

        let newTabItem = NSMenuItem(
            title: "New Tab",
            action: #selector(newTabOpenDocument(_:)),
            keyEquivalent: "t"
        )
        newTabItem.target = self
        windowMenu.addItem(newTabItem)

        windowMenu.addItem(
            withTitle: "Merge All Windows",
            action: #selector(NSWindow.mergeAllWindows(_:)),
            keyEquivalent: ""
        )
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: "Minimize",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(
            withTitle: "Zoom",
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: "Bring All to Front",
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )

        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    /// A menu item that runs the same action as the command palette.
    private func paletteItem(
        _ title: String,
        _ action: CommandPaletteActionID,
        _ key: String = "",
        _ modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(runPaletteAction(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.representedObject = action
        item.target = self
        return item
    }

    @objc func runPaletteAction(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? CommandPaletteActionID else { return }
        activeDocumentController()?.executePaletteAction(action)
    }

    // MARK: - Menu Actions

    @objc func openSettings(_ sender: Any?) {
        showSettingsWindow()
    }

    @objc func showContinueReading(_ sender: Any?) {
        showContinueReadingWindow()
    }

    @objc func openDocumentPanel(_ sender: Any?) {
        runOpenPanel(addToCurrentTabGroup: false)
    }

    @objc func newTabOpenDocument(_ sender: Any?) {
        runOpenPanel(addToCurrentTabGroup: true)
    }

    @objc func newWindowForTab(_ sender: Any?) {
        newTabOpenDocument(sender)
    }

    private func runOpenPanel(addToCurrentTabGroup: Bool) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.title = addToCurrentTabGroup ? "Open PDF in New Tab" : "Open PDF"

        if panel.runModal() == .OK {
            openDocuments(at: panel.urls, addToCurrentTabGroup: addToCurrentTabGroup)
        }
    }

    @objc func saveCurrentDocument(_ sender: Any?) {
        activeDocumentController()?.saveDocument()
    }

    @objc func selectDisplayMode(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? DisplayMode else { return }
        activeDocumentController()?.setDisplayMode(mode)
    }

    @objc func toggleFirstPageIsCover(_ sender: Any?) {
        activeDocumentController()?.toggleFirstPageIsCover()
    }

    @objc func toggleMarginCrop(_ sender: Any?) {
        activeDocumentController()?.toggleMarginCrop()
    }

    @objc func selectTheme(_ sender: NSMenuItem) {
        let theme = sender.representedObject as? ColorTheme
        activeDocumentController()?.setThemeOverride(theme)
    }

    @objc func togglePreservePhotos(_ sender: Any?) {
        activeDocumentController()?.togglePreservePhotos()
    }

    @objc func selectDarkPageOverride(_ sender: NSMenuItem) {
        let override = sender.representedObject as? Bool
        activeDocumentController()?.setDarkPageOverride(override)
    }

    @objc func toggleShowProgressBar(_ sender: Any?) {
        var updated = preferences
        updated.showProgressBar.toggle()
        do {
            try store.savePreferences(updated)
            handlePreferencesUpdated(updated)
            settingsViewModel?.preferences = updated
        } catch {
            NSAlert.presentWarning(
                title: "Could Not Save Preference",
                message: error.localizedDescription
            )
        }
    }

    @objc func zoomIn(_ sender: Any?) {
        activeDocumentController()?.zoomIn()
    }

    @objc func zoomOut(_ sender: Any?) {
        activeDocumentController()?.zoomOut()
    }

    @objc func zoomActualSize(_ sender: Any?) {
        activeDocumentController()?.zoomActualSize()
    }

    @objc func zoomToFit(_ sender: Any?) {
        activeDocumentController()?.zoomToFit()
    }

    @objc func toggleDistractionFreeFullscreen(_ sender: Any?) {
        activeDocumentController()?.toggleDistractionFreeFullscreen()
    }

    @objc func openSearchInCurrentDocument(_ sender: Any?) {
        activeDocumentController()?.openSearchBar()
    }

    @objc func findNextInCurrentDocument(_ sender: Any?) {
        activeDocumentController()?.findNextMatch()
    }

    @objc func findPreviousInCurrentDocument(_ sender: Any?) {
        activeDocumentController()?.findPreviousMatch()
    }

    @objc func toggleSidebar(_ sender: Any?) {
        activeDocumentController()?.toggleSidebar()
    }

    @objc func openCommandPalette(_ sender: Any?) {
        activeDocumentController()?.openCommandPalette(initialQuery: "")
    }

    @objc func openGoToPage(_ sender: Any?) {
        activeDocumentController()?.openCommandPalette(initialQuery: ":")
    }

    @objc func navigateBack(_ sender: Any?) {
        activeDocumentController()?.navigateBack()
    }

    @objc func navigateForward(_ sender: Any?) {
        activeDocumentController()?.navigateForward()
    }

    @objc func toggleBookmark(_ sender: Any?) {
        activeDocumentController()?.toggleBookmarkOnCurrentPage()
    }

    @objc func showBookmarksSidebar(_ sender: Any?) {
        activeDocumentController()?.showSidebar(tab: .bookmarks)
    }

    @objc func highlightSelection(_ sender: Any?) {
        activeDocumentController()?.annotations.markUpSelection(.highlight(.yellow))
    }

    @objc func underlineSelection(_ sender: Any?) {
        activeDocumentController()?.annotations.markUpSelection(.underline)
    }

    @objc func strikeSelection(_ sender: Any?) {
        activeDocumentController()?.annotations.markUpSelection(.strikethrough)
    }

    @objc func addNote(_ sender: Any?) {
        activeDocumentController()?.annotations.addNote()
    }

    @objc func snipRegion(_ sender: Any?) {
        activeDocumentController()?.annotations.snip()
    }

    @objc func placeSignature(_ sender: Any?) {
        activeDocumentController()?.annotations.placeSignature()
    }

    @objc func drawSignature(_ sender: Any?) {
        activeDocumentController()?.annotations.drawSignature()
    }

    @objc func exportNotes(_ sender: Any?) {
        activeDocumentController()?.annotations.exportNotes()
    }

    @objc func printCurrentDocument(_ sender: Any?) {
        activeDocumentController()?.printDocument()
    }

    // MARK: - NSMenuItemValidation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let controller = activeDocumentController()
        let action = menuItem.action

        switch action {
        case #selector(openDocumentPanel(_:)),
             #selector(newTabOpenDocument(_:)),
             #selector(showContinueReading(_:)),
             #selector(openLibrary(_:)),
             #selector(openSettings(_:)):
            menuItem.state = .off
            return true

        case #selector(toggleShowProgressBar(_:)):
            menuItem.state = preferences.showProgressBar ? .on : .off
            return true

        case #selector(saveCurrentDocument(_:)),
             #selector(highlightSelection(_:)),
             #selector(underlineSelection(_:)),
             #selector(strikeSelection(_:)),
             #selector(addNote(_:)),
             #selector(printCurrentDocument(_:)),
             #selector(exportNotes(_:)),
             #selector(drawSignature(_:)),
             #selector(placeSignature(_:)),
             #selector(snipRegion(_:)),
             #selector(zoomIn(_:)),
             #selector(zoomOut(_:)),
             #selector(zoomActualSize(_:)),
             #selector(zoomToFit(_:)),
             #selector(toggleDistractionFreeFullscreen(_:)),
             #selector(openSearchInCurrentDocument(_:)),
             #selector(openCommandPalette(_:)),
             #selector(openGoToPage(_:)),
             #selector(showBookmarksSidebar(_:)):
            menuItem.state = .off
            return controller != nil

        case #selector(runPaletteAction(_:)):
            menuItem.state = .off
            switch menuItem.representedObject as? CommandPaletteActionID {
            case .closeSplit:
                return controller?.splitPane.isOpen == true
            case .recognizePage:
                return controller?.isRecognizingText == false
            case .recognizeDocument:
                menuItem.title = controller?.isRecognizingText == true
                    ? "Stop Recognizing Text" : "Recognize Text in Document"
                return controller != nil
            default:
                return controller != nil
            }

        case #selector(findNextInCurrentDocument(_:)),
             #selector(findPreviousInCurrentDocument(_:)):
            menuItem.state = .off
            return controller?.hasSearchMatches == true

        case #selector(toggleSidebar(_:)):
            menuItem.state = (controller?.isSidebarVisible == true) ? .on : .off
            return controller != nil

        case #selector(navigateBack(_:)):
            menuItem.state = .off
            return controller?.canGoBack == true

        case #selector(navigateForward(_:)):
            menuItem.state = .off
            return controller?.canGoForward == true

        case #selector(toggleBookmark(_:)):
            menuItem.state = (controller?.isCurrentPageBookmarked == true) ? .on : .off
            return controller != nil

        case #selector(selectDisplayMode(_:)):
            if let mode = menuItem.representedObject as? DisplayMode {
                menuItem.state = (controller?.readingState.displayMode == mode) ? .on : .off
            } else {
                menuItem.state = .off
            }
            return controller != nil

        case #selector(toggleFirstPageIsCover(_:)):
            menuItem.state = (controller?.readingState.firstPageIsCover == true) ? .on : .off
            return controller != nil

        case #selector(toggleMarginCrop(_:)):
            menuItem.state = (controller?.readingState.marginCropEnabled == true) ? .on : .off
            return controller != nil

        case #selector(selectTheme(_:)):
            if let theme = menuItem.representedObject as? ColorTheme {
                menuItem.state = (controller?.effectiveTheme == theme) ? .on : .off
            } else {
                menuItem.state = (controller != nil && controller?.readingState.themeOverride == nil) ? .on : .off
            }
            return controller != nil

        case #selector(togglePreservePhotos(_:)):
            menuItem.state = (controller?.readingState.preservePhotos == true) ? .on : .off
            return controller != nil

        case #selector(selectDarkPageOverride(_:)):
            let targetOverride = menuItem.representedObject as? Bool
            menuItem.state = (controller != nil && controller?.readingState.darkPageOverride == targetOverride) ? .on : .off
            return controller != nil

        default:
            return true
        }
    }

    // MARK: - Helpers

    private static func defaultDatabaseURL() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support", isDirectory: true)

        return appSupport
            .appendingPathComponent("Skra", isDirectory: true)
            .appendingPathComponent("skra.sqlite")
    }

    private static func parseCommandLinePDFURLs() -> [URL] {
        var urls: [URL] = []
        let args = Array(CommandLine.arguments.dropFirst())
        var skipNext = false

        for arg in args {
            if skipNext {
                skipNext = false
                continue
            }
            if arg.hasPrefix("-") {
                // macOS LaunchServices sometimes passes flags like -psn_... or -AppleLanguages <val>
                if arg == "-AppleLanguages" || arg == "-NSConstraintBasedLayoutVisualizeMutuallyExclusiveConstraints" {
                    skipNext = true
                }
                continue
            }
            let candidate = URL(fileURLWithPath: arg).standardizedFileURL
            if FileManager.default.fileExists(atPath: candidate.path) {
                urls.append(candidate)
            }
        }
        return urls
    }
}
