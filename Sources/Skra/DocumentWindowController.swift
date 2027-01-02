import AppKit
import CoreGraphics
import os
import PDFKit
import SkraCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class DocumentWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate, PDFViewDelegate {
    private static let topHoverZoneHeight: CGFloat = 68.0
    private static let defaultSidebarWidth: CGFloat = 260.0
    private static let logger = Logger(subsystem: "dev.skra.Skra", category: "DocumentWindowController")

    private(set) var fileURL: URL
    private(set) var fingerprint: String
    private(set) var documentTitle: String
    private(set) var readingState: ReadingState

    private let store: SQLiteStore
    private let colorThemeEngine: ColorThemeEngine
    private let pageImageScanner: PageImageScanner
    private let marginCropEngine: MarginCropEngine
    private var appPreferences: AppPreferences

    private let pdfDocument: PDFDocument
    private let progressIndex: ReadingProgressIndex
    private var wordCountTask: Task<Void, Never>?
    private let pdfView: SkraPDFView

    private let splitView: NSSplitView
    private let sidebarContainerView: NSView
    let sidebarModel: SidebarViewModel
    private let readerContainerView: HoverTrackingContainerView

    let overlayModel: OverlayBarModel
    private let topBarHostingView: VisibilityHitHostingView<TopOverlayBarView>
    private let bottomBarHostingView: VisibilityHitHostingView<BottomProgressBarView>

    let searchModel: SearchBarModel
    /// Built when search is first opened, to keep launch fast.
    private var searchBarHostingView: VisibilityHitHostingView<SearchBarView>?
    private var searchBarTopConstraint: NSLayoutConstraint?

    private let commandPaletteController = CommandPalettePanelController()
    let annotations: AnnotationController
    let splitPane: SplitPaneController
    let linkPreview: LinkPreviewController

    private var navigationHistory: NavigationHistory
    private var shortcutEngine = KeyboardShortcutEngine()
    private var outlineItems: [OutlineItem] = []
    private var bookmarks: [BookmarkRecord] = []
    private var cachedPageTexts: [String]?
    private var pageTextsGeneration: UInt64 = 0
    private var searchMatchesByPage: [Int: [SearchMatch]] = [:]
    private var lastHighlightedPageRange: Set<Int> = []
    private var searchSessionOrigin: NavigationLocation?
    private var hasLoadedAnnotations: Bool = false

    private var formEdits = FormEditTracker()
    private var hasOtherEdits: Bool = false
    /// Set while pages here differ from the file, so background work must not read the file.
    private var hasReplacedPages: Bool = false
    private var textRecognitionTask: Task<Void, Never>?
    private(set) var organizer: PageOrganizerModel?
    private var diskRevision: FileRevision?
    private var fileBookmark: Data?

    private var originalCropBoxes: [Int: CGRect] = [:]
    private var detectedDarkPageCache: [Int: Bool] = [:]
    private var darkPageTask: Task<Void, Never>?
    /// Runs while the window is being built, so that launch does not have to wait for it.
    private var firstDarkPageCheck: DarkPageCheck?
    private var activeTrackedMenus = Set<ObjectIdentifier>()
    private var hadSavedPosition: Bool = false
    private var hasCompletedInitialRestore: Bool = false
    private var isRestoringState: Bool = false
    private var isClosing: Bool = false
    private var lastSidebarWidth: CGFloat = DocumentWindowController.defaultSidebarWidth
    private var lastNonSearchSidebarTab: SidebarTab = .contents

    private var saveDebounceTask: Task<Void, Never>?
    private var autoHideTopBarTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var marginCropTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0
    private var statusBadgeTask: Task<Void, Never>?
    private var isShowingPendingPrefixBadge: Bool = false
    private weak var observedScrollClipView: NSClipView?

    var onWindowClosed: ((DocumentWindowController) -> Void)?
    var onDocumentStateMutated: (() -> Void)?
    var isFingerprintInUseByOtherController: ((String, DocumentWindowController) -> Bool)?

    init(
        fileURL: URL,
        store: SQLiteStore,
        colorThemeEngine: ColorThemeEngine,
        pageImageScanner: PageImageScanner,
        marginCropEngine: MarginCropEngine,
        preferences: AppPreferences
    ) throws {
        let standardizedURL = fileURL.standardizedFileURL
        // Taken before loading, so a file replaced mid-load counts as changed.
        let loadedRevision = FileRevision.current(of: standardizedURL)
        let computedFingerprint = try FileFingerprint.compute(for: standardizedURL)

        guard let loadedDocument = PDFDocument(url: standardizedURL),
              loadedDocument.pageCount > 0
        else {
            throw SkraError.invalidPDF(path: standardizedURL.path)
        }

        let resolvedTitle = Self.resolveTitle(for: loadedDocument, url: standardizedURL)

        // Lookup existing reading state by fingerprint first, falling back to path match if bytes changed externally.
        var restoredState: ReadingState?
        var foundSavedState = false
        var migratedFromFingerprint: String?

        if (try? store.document(fingerprint: computedFingerprint)) != nil {
            if let stateByFP = try? store.readingState(fingerprint: computedFingerprint) {
                restoredState = stateByFP
                foundSavedState = true
            }
        } else if let fallbackDoc = try? store.document(byPath: standardizedURL.path),
                  fallbackDoc.isLikelyEarlierVersion(
                      ofTitle: resolvedTitle,
                      pageCount: loadedDocument.pageCount
                  )
        {
            migratedFromFingerprint = fallbackDoc.fingerprint
            if let fallbackState = try? store.readingState(fingerprint: fallbackDoc.fingerprint) {
                restoredState = Self.migratedReadingState(
                    from: fallbackState,
                    toFingerprint: computedFingerprint,
                    pageCount: loadedDocument.pageCount
                )
                foundSavedState = true
            }
        }

        let firstPageTopLeft: CGPoint = {
            if let firstPage = loadedDocument.page(at: 0) {
                let cropBox = firstPage.bounds(for: .cropBox).standardized
                if cropBox.minX.isFinite && cropBox.maxY.isFinite {
                    return CGPoint(x: cropBox.minX, y: cropBox.maxY)
                }
            }
            return .zero
        }()

        var initialState = restoredState ?? ReadingState(
            fingerprint: computedFingerprint,
            pointX: Double(firstPageTopLeft.x),
            pointY: Double(firstPageTopLeft.y),
            displayMode: preferences.defaultDisplayMode
        )
        initialState.pageIndex = min(max(0, initialState.pageIndex), loadedDocument.pageCount - 1)
        if !initialState.scaleFactor.isFinite || initialState.scaleFactor <= 0 {
            initialState.scaleFactor = 1.0
        }
        if !initialState.pointX.isFinite {
            initialState.pointX = Double(firstPageTopLeft.x)
        }
        if !initialState.pointY.isFinite {
            initialState.pointY = Double(firstPageTopLeft.y)
        }

        if (initialState.themeOverride ?? preferences.defaultTheme) == .dark, initialState.darkPageOverride == nil,
           let page = loadedDocument.page(at: initialState.pageIndex)
        {
            firstDarkPageCheck = DarkPageCheck(page: page, document: loadedDocument, engine: colorThemeEngine)
        }

        let nowMillis = Int64(Date().timeIntervalSince1970 * 1000)
        let record = DocumentRecord(
            fingerprint: computedFingerprint,
            lastPath: standardizedURL.path,
            title: resolvedTitle,
            pageCount: loadedDocument.pageCount,
            lastOpenedAt: nowMillis
        )
        do {
            if let oldFingerprint = migratedFromFingerprint, oldFingerprint != computedFingerprint {
                // Keep the old record: the original file may have been moved, not replaced.
                try store.migrateDocumentFingerprint(
                    from: oldFingerprint,
                    to: record,
                    state: initialState,
                    deleteOldIfUnused: false
                )
            } else {
                try store.upsertDocument(record)
                try store.saveReadingState(initialState)
            }
        } catch {
            Self.logger.error(
                "Failed to persist initial document state for \(standardizedURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }

        self.navigationHistory = try NavigationHistory()
        self.fileURL = standardizedURL
        self.diskRevision = loadedRevision
        self.fileBookmark = try? standardizedURL.bookmarkData()
        self.fingerprint = computedFingerprint
        self.documentTitle = resolvedTitle
        self.readingState = initialState
        self.hadSavedPosition = foundSavedState
        self.store = store
        self.colorThemeEngine = colorThemeEngine
        self.pageImageScanner = pageImageScanner
        self.marginCropEngine = marginCropEngine
        self.appPreferences = preferences
        self.pdfDocument = loadedDocument
        self.progressIndex = ReadingProgressIndex(document: loadedDocument)
        self.pdfView = SkraPDFView(frame: .zero)

        let effectiveTheme = initialState.themeOverride ?? preferences.defaultTheme
        let initialSnapshot = self.progressIndex.snapshot(
            currentPageIndex: initialState.pageIndex,
            wordsPerMinute: preferences.wordsPerMinute,
            countingWords: false
        )

        self.overlayModel = OverlayBarModel(
            title: resolvedTitle,
            effectiveTheme: effectiveTheme,
            themeOverride: initialState.themeOverride,
            displayMode: initialState.displayMode,
            firstPageIsCover: initialState.firstPageIsCover,
            marginCropEnabled: initialState.marginCropEnabled,
            preservePhotos: initialState.preservePhotos,
            showProgressBar: preferences.showProgressBar,
            isTopBarVisible: true,
            progressSnapshot: initialSnapshot,
            isSidebarVisible: false,
            isCurrentPageBookmarked: false,
            canGoBack: false,
            canGoForward: false,
            statusBadgeText: nil,
            colorThemeEngine: colorThemeEngine
        )

        self.topBarHostingView = VisibilityHitHostingView(
            rootView: TopOverlayBarView(model: overlayModel),
            isInteractive: overlayModel.isTopBarVisible
        )
        self.bottomBarHostingView = VisibilityHitHostingView(
            rootView: BottomProgressBarView(model: overlayModel),
            isInteractive: false
        )

        self.searchModel = SearchBarModel()

        self.sidebarModel = SidebarViewModel(
            fileURL: standardizedURL,
            documentKey: computedFingerprint,
            pageCount: loadedDocument.pageCount,
            activeTheme: effectiveTheme,
            darkPageOverride: initialState.darkPageOverride,
            preservePhotos: initialState.preservePhotos,
            colorThemeEngine: colorThemeEngine,
            pageImageScanner: pageImageScanner
        )
        self.sidebarContainerView = NSView(frame: .zero)
        self.readerContainerView = HoverTrackingContainerView(frame: .zero)
        self.annotations = AnnotationController(pdfView: pdfView, container: readerContainerView)
        self.splitPane = SplitPaneController(reader: readerContainerView)
        self.linkPreview = LinkPreviewController(pdfView: pdfView, engine: colorThemeEngine)
        self.splitView = NSSplitView(frame: .zero)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = resolvedTitle
        window.representedURL = standardizedURL
        window.tabbingMode = .preferred
        window.tabbingIdentifier = "SkraDocumentWindow"
        window.collectionBehavior = [.fullScreenPrimary]
        window.minSize = NSSize(width: 480, height: 360)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        setupViewHierarchy(in: window)
        wireCallbacks()
        configurePDFViewInitialState()
        reloadDocumentMetadata(reloadThumbnailDocument: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    var effectiveTheme: ColorTheme {
        readingState.themeOverride ?? appPreferences.defaultTheme
    }

    var isSidebarVisible: Bool {
        overlayModel.isSidebarVisible
    }

    var isCurrentPageBookmarked: Bool {
        overlayModel.isCurrentPageBookmarked
    }

    var canGoBack: Bool {
        navigationHistory.canGoBack
    }

    var canGoForward: Bool {
        navigationHistory.canGoForward
    }

    var hasSearchMatches: Bool {
        !searchModel.matches.isEmpty
    }

    @objc override func newWindowForTab(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.newTabOpenDocument(sender)
    }

    // MARK: - Window & View Setup

    private func setupViewHierarchy(in window: NSWindow) {
        let initialBounds = window.contentLayoutRect

        splitView.frame = initialBounds
        splitView.autoresizingMask = [.width, .height]
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.delegate = self

        // Leading pane: collapsible SidebarView (collapsed by default)
        sidebarContainerView.frame = NSRect(
            x: 0,
            y: 0,
            width: Self.defaultSidebarWidth,
            height: initialBounds.height
        )
        sidebarContainerView.autoresizingMask = [.height]
        sidebarContainerView.isHidden = true

        // Trailing pane: readerContainerView (HoverTrackingContainerView)
        readerContainerView.frame = initialBounds
        readerContainerView.autoresizingMask = [.width, .height]
        readerContainerView.onMouseMoved = { [weak self] pointInContainer in
            self?.handleMouseMoved(at: pointInContainer)
        }
        readerContainerView.onMouseExited = { [weak self] in
            self?.scheduleTopBarAutoHide(delaySeconds: 0.8)
            self?.linkPreview.scheduleHide()
        }

        pdfView.translatesAutoresizingMaskIntoConstraints = false
        pdfView.displaysPageBreaks = true
        pdfView.pageBreakMargins = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        pdfView.documentKey = fingerprint
        pdfView.pageImageScanner = pageImageScanner
        pdfView.colorThemeEngine = colorThemeEngine
        pdfView.delegate = self

        topBarHostingView.translatesAutoresizingMaskIntoConstraints = false
        topBarHostingView.isInteractive = overlayModel.isTopBarVisible
        bottomBarHostingView.translatesAutoresizingMaskIntoConstraints = false

        readerContainerView.addSubview(pdfView)
        readerContainerView.addSubview(bottomBarHostingView)
        readerContainerView.addSubview(topBarHostingView)

        NSLayoutConstraint.activate([
            pdfView.leadingAnchor.constraint(equalTo: readerContainerView.leadingAnchor),
            pdfView.trailingAnchor.constraint(equalTo: readerContainerView.trailingAnchor),
            pdfView.topAnchor.constraint(equalTo: readerContainerView.topAnchor),
            pdfView.bottomAnchor.constraint(equalTo: readerContainerView.bottomAnchor),

            topBarHostingView.leadingAnchor.constraint(equalTo: readerContainerView.leadingAnchor),
            topBarHostingView.trailingAnchor.constraint(equalTo: readerContainerView.trailingAnchor),
            topBarHostingView.topAnchor.constraint(equalTo: readerContainerView.topAnchor),

            bottomBarHostingView.leadingAnchor.constraint(equalTo: readerContainerView.leadingAnchor),
            bottomBarHostingView.trailingAnchor.constraint(equalTo: readerContainerView.trailingAnchor),
            bottomBarHostingView.bottomAnchor.constraint(equalTo: readerContainerView.bottomAnchor),
        ])

        splitView.addArrangedSubview(sidebarContainerView)
        splitView.addArrangedSubview(splitPane.splitView)
        window.contentView = splitView
        splitView.adjustSubviews()
    }

    private func wireCallbacks() {
        // Overlay bars
        overlayModel.onToggleSidebar = { [weak self] in
            self?.toggleSidebar()
        }
        overlayModel.onNavigateBack = { [weak self] in
            self?.navigateBack()
        }
        overlayModel.onNavigateForward = { [weak self] in
            self?.navigateForward()
        }
        overlayModel.onOpenSearch = { [weak self] in
            self?.openSearchBar()
        }
        overlayModel.onToggleBookmark = { [weak self] in
            self?.toggleBookmarkOnCurrentPage()
        }
        overlayModel.onOpenCommandPalette = { [weak self] in
            self?.openCommandPalette(initialQuery: ":")
        }
        overlayModel.onSelectTheme = { [weak self] theme in
            self?.setThemeOverride(theme)
        }
        overlayModel.onClearThemeOverride = { [weak self] in
            self?.setThemeOverride(nil)
        }
        overlayModel.onSelectDisplayMode = { [weak self] mode in
            self?.setDisplayMode(mode)
        }
        overlayModel.onToggleFirstPageIsCover = { [weak self] in
            self?.toggleFirstPageIsCover()
        }
        overlayModel.onToggleMarginCrop = { [weak self] in
            self?.toggleMarginCrop()
        }
        overlayModel.onTogglePreservePhotos = { [weak self] in
            self?.togglePreservePhotos()
        }
        overlayModel.onToggleFullscreen = { [weak self] in
            self?.toggleDistractionFreeFullscreen()
        }

        // PDFView internal link interception, external link policy & keyboard shortcuts
        pdfView.onInternalLinkJump = { [weak self] origin, destination in
            guard let self else { return }
            self.recordNavigationJump(from: origin, to: destination)
            if self.searchModel.isVisible {
                self.searchSessionOrigin = destination
            }
        }
        pdfView.onExternalLinkRequest = { [weak self] url in
            self?.handleExternalLinkClick(url)
        }
        pdfView.onFormReset = { [weak self] in
            self?.markEdited()
        }
        pdfView.onKeyDown = { [weak self] event in
            self?.handlePDFKeyDown(event) ?? false
        }

        // Search bar
        searchModel.onQueryChanged = { [weak self] in
            self?.scheduleSearch()
        }
        searchModel.onNextMatch = { [weak self] in
            self?.findNextMatch()
        }
        searchModel.onPreviousMatch = { [weak self] in
            self?.findPreviousMatch()
        }
        searchModel.onShowInSidebar = { [weak self] in
            self?.showSidebar(tab: .search)
        }
        searchModel.onDismiss = { [weak self] in
            self?.dismissSearchBar()
        }

        // Sidebar
        sidebarModel.onActiveTabChanged = { [weak self] tab in
            guard let self else { return }
            if tab != .search {
                self.lastNonSearchSidebarTab = tab
            }
            if tab == .annotations && self.isSidebarVisible {
                self.loadAnnotationsIfNeeded()
            }
        }
        sidebarModel.onSelectOutlineItem = { [weak self] item in
            guard let self else { return }
            self.jumpToLocation(
                pageIndex: item.pageIndex,
                pointX: item.pointX,
                pointY: item.pointY,
                recordHistory: true
            )
            self.restoreFocusToPDFView()
        }
        sidebarModel.onSelectPage = { [weak self] pageIndex in
            guard let self else { return }
            self.jumpToPage(pageIndex, recordHistory: true)
            self.restoreFocusToPDFView()
        }
        sidebarModel.onSelectBookmark = { [weak self] record in
            guard let self else { return }
            self.jumpToLocation(
                pageIndex: record.pageIndex,
                pointX: nil,
                pointY: record.pointY,
                recordHistory: true
            )
            self.restoreFocusToPDFView()
        }
        sidebarModel.onToggleCurrentPageBookmark = { [weak self] in
            guard let self else { return }
            self.toggleBookmarkOnCurrentPage()
            self.restoreFocusToPDFView()
        }
        sidebarModel.onRenameBookmark = { [weak self] id, label in
            self?.renameBookmark(id: id, label: label)
        }
        sidebarModel.onDeleteBookmark = { [weak self] id in
            self?.deleteBookmark(id: id)
        }
        sidebarModel.onCancelBookmarkEdit = { [weak self] in
            self?.restoreFocusToPDFView()
        }
        sidebarModel.onSelectAnnotation = { [weak self] annotation in
            guard let self else { return }
            self.jumpToLocation(
                pageIndex: annotation.pageIndex,
                pointX: Double(annotation.bounds.minX),
                pointY: Double(annotation.bounds.maxY),
                recordHistory: true
            )
            self.restoreFocusToPDFView()
        }
        sidebarModel.onEditAnnotationNote = { [weak self] item in
            self?.annotations.editNote(of: item)
        }
        sidebarModel.onDeleteAnnotation = { [weak self] item in
            self?.annotations.delete(item)
        }
        sidebarModel.onSelectSearchMatch = { [weak self] matchIndex in
            guard let self else { return }
            self.jumpToSearchMatch(at: matchIndex, recordHistory: true)
            self.restoreFocusToPDFView()
        }

        // Annotations
        annotations.onChange = { [weak self] pages in
            guard let self else { return }
            self.annotationsDidChange()
            self.splitPane.copyAnnotations(from: pages, of: self.pdfDocument)
        }
        annotations.onStatus = { [weak self] text in
            self?.showTransientStatusBadge(text)
        }

        // Split view
        splitPane.makeCopy = { [weak self] in
            self?.makeUntrimmedCopy()
        }
        splitPane.onExternalLink = { [weak self] url in
            self?.handleExternalLinkClick(url)
        }
        splitPane.onLayoutChange = { [weak self] in
            self?.pdfView.refreshPhotoOverlay()
        }

        // Link previews
        linkPreview.theme = { [weak self] in
            self?.effectiveTheme ?? .light
        }
        linkPreview.onOpen = { [weak self] location in
            guard let self else { return }
            self.splitPane.open(at: location, style: self.referencePaneStyle)
        }

        // Command palette
        commandPaletteController.onExecuteItem = { [weak self] item in
            self?.executeCommandPaletteItem(item)
        }
        commandPaletteController.onDismissed = { [weak self] in
            self?.restoreFocusToPDFView(makeKey: true)
        }
    }

    private func configurePDFViewInitialState() {
        isRestoringState = true
        pdfView.document = pdfDocument

        // Apply display mode, margin crop, scale, and color theme before post-layout scroll restore.
        pdfView.applyDisplayMode(
            readingState.displayMode,
            firstPageIsCover: readingState.firstPageIsCover
        )

        if readingState.marginCropEnabled, !pdfDocument.isLocked {
            applyMarginCropInMemory(enabled: true)
        }

        if readingState.autoScales {
            pdfView.autoScales = true
        } else {
            pdfView.autoScales = false
            pdfView.scaleFactor = CGFloat(readingState.scaleFactor)
        }

        applyCurrentTheme()
        observeScrollAndNavigationNotifications()
    }

    func presentAndRestoreScrollPosition() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        scheduleInitialScrollRestore()
    }

    func scheduleInitialScrollRestore() {
        guard !hasCompletedInitialRestore else { return }
        hasCompletedInitialRestore = true
        isRestoringState = true
        scheduleTopBarAutoHide(delaySeconds: 2.5)

        window?.layoutIfNeeded()
        pdfView.layoutDocumentView()

        // Restore exact top-left coordinate strictly after initial window + PDFView layout completes.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isClosing else { return }
            self.window?.layoutIfNeeded()
            self.pdfView.layoutDocumentView()

            if self.readingState.autoScales {
                self.pdfView.autoScales = true
            } else {
                self.pdfView.autoScales = false
                self.pdfView.scaleFactor = CGFloat(self.readingState.scaleFactor)
            }

            if self.hadSavedPosition {
                self.goToClampedPage(
                    pageIndex: self.readingState.pageIndex,
                    pointX: self.readingState.pointX,
                    pointY: self.readingState.pointY
                )
            } else {
                let targetIndex = min(max(0, self.readingState.pageIndex), self.pdfDocument.pageCount - 1)
                if let targetPage = self.pdfDocument.page(at: targetIndex) {
                    self.pdfView.performManagedNavigation {
                        self.pdfView.go(to: targetPage)
                    }
                }
            }

            self.applyCurrentTheme()
            self.pdfView.refreshPhotoOverlay()
            self.updateProgressSnapshot()
            self.syncSidebarCurrentPage()
            self.refreshBookmarkState()

            // Allow PDFView's synchronous layout notifications to drain before enabling saves.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isClosing else { return }
                self.isRestoringState = false
                self.countWords()
                if self.effectiveTheme == .dark {
                    // PDFKit can report the new page late, and page changes are ignored while restoring.
                    self.applyCurrentTheme()
                    self.detectDarkPagesNearby()
                }
                self.trackVisibleFormFields()
                self.pdfView.refreshPhotoOverlay()
                self.restoreFocusToPDFView()
            }
        }
    }

    // MARK: - Sidebar Management

    func toggleSidebar() {
        setSidebarVisible(!isSidebarVisible)
    }

    func showSidebar(tab: SidebarTab) {
        sidebarModel.activeTab = tab
        setSidebarVisible(true)
    }

    /// Built when first shown, since it is closed at launch and takes time to create.
    private func installSidebarIfNeeded() {
        guard sidebarContainerView.subviews.isEmpty else { return }
        let hosting = NSHostingView(rootView: SidebarView(viewModel: sidebarModel))
        hosting.frame = sidebarContainerView.bounds
        hosting.autoresizingMask = [.width, .height]
        sidebarContainerView.addSubview(hosting)
    }

    func setSidebarVisible(_ visible: Bool) {
        if !visible {
            sidebarModel.clearRenameState()
        }
        let currentlyVisible = !splitView.isSubviewCollapsed(sidebarContainerView) && !sidebarContainerView.isHidden
        if visible == currentlyVisible {
            overlayModel.isSidebarVisible = visible
            return
        }

        if visible {
            installSidebarIfNeeded()
            sidebarContainerView.isHidden = false
            splitView.adjustSubviews()
            let maxWidth = max(220.0, min(420.0, splitView.bounds.width * 0.45))
            let targetWidth = min(max(200.0, lastSidebarWidth), maxWidth)
            splitView.setPosition(targetWidth, ofDividerAt: 0)
            overlayModel.isSidebarVisible = true
            if sidebarModel.activeTab == .annotations {
                loadAnnotationsIfNeeded()
            }
        } else {
            if sidebarContainerView.frame.width >= 180.0 {
                lastSidebarWidth = sidebarContainerView.frame.width
            }
            sidebarContainerView.isHidden = true
            splitView.adjustSubviews()
            overlayModel.isSidebarVisible = false
            restoreFocusToPDFView()
        }

        pdfView.refreshPhotoOverlay()
    }

    // MARK: - NSSplitViewDelegate

    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        subview === sidebarContainerView
    }

    func splitView(
        _ splitView: NSSplitView,
        constrainMinCoordinate proposedMinimumPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        200.0
    }

    func splitView(
        _ splitView: NSSplitView,
        constrainMaxCoordinate proposedMaximumPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        min(420.0, max(220.0, splitView.bounds.width * 0.45))
    }

    func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
        view !== sidebarContainerView
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        let collapsed = splitView.isSubviewCollapsed(sidebarContainerView)
            || sidebarContainerView.isHidden
            || sidebarContainerView.frame.width <= 1.0
        if collapsed {
            sidebarModel.clearRenameState()
        }
        if !collapsed && sidebarContainerView.frame.width >= 180.0 {
            lastSidebarWidth = sidebarContainerView.frame.width
        }
        if overlayModel.isSidebarVisible == collapsed {
            overlayModel.isSidebarVisible = !collapsed
            if !collapsed && sidebarModel.activeTab == .annotations {
                loadAnnotationsIfNeeded()
            }
        }
        pdfView.refreshPhotoOverlay()
    }

    // MARK: - Split View

    private var referencePaneStyle: ReferencePane.Style {
        ReferencePane.Style(
            theme: effectiveTheme,
            isAlreadyDarkPage: resolveIsAlreadyDarkPage(for: currentPageIndex()),
            preservePhotos: readingState.preservePhotos,
            documentKey: fingerprint,
            engine: colorThemeEngine,
            scanner: pageImageScanner
        )
    }

    /// The view the user last clicked in, for commands that apply to either half of a split.
    private var focusedPDFView: SkraPDFView {
        if let pane = splitPane.pane,
           let focused = window?.firstResponder as? NSView,
           focused.isDescendant(of: pane)
        {
            return pane.pdfView
        }
        return pdfView
    }

    func openSplit(sideBySide: Bool) {
        guard !pdfDocument.isLocked else {
            NSSound.beep()
            return
        }
        splitPane.open(at: currentNavigationLocation(), sideBySide: sideBySide, style: referencePaneStyle)
    }

    func pinRegion() {
        guard !pdfDocument.isLocked else {
            NSSound.beep()
            return
        }
        annotations.pickRegion(hint: "Drag around what to keep in view") { [weak self] page, rect in
            guard let self else { return }
            self.splitPane.pin(rect, pageIndex: self.pdfDocument.index(for: page), style: self.referencePaneStyle)
        }
    }

    private func makeUntrimmedCopy() -> PDFDocument? {
        guard !pdfDocument.isLocked, let copy = pdfDocument.copy() as? PDFDocument else { return nil }
        marginCropEngine.restoreOriginalCropBoxes(originalCropBoxes, on: copy)
        return copy
    }

    // MARK: - Navigation History & Jumps

    private func syncNavigationOverlayState() {
        overlayModel.canGoBack = navigationHistory.canGoBack
        overlayModel.canGoForward = navigationHistory.canGoForward
    }

    private func recordNavigationJump(
        from origin: NavigationLocation?,
        to destination: NavigationLocation?
    ) {
        guard let origin, let destination else { return }
        _ = try? navigationHistory.recordJump(from: origin, to: destination)
        syncNavigationOverlayState()
    }

    func navigateBack() {
        let current = currentNavigationLocation()
        guard let target = try? navigationHistory.goBack(from: current) else { return }
        syncNavigationOverlayState()
        jumpToLocation(
            pageIndex: target.pageIndex,
            pointX: target.pointX,
            pointY: target.pointY,
            recordHistory: false
        )
        if searchModel.isVisible {
            searchSessionOrigin = currentNavigationLocation()
        }
        restoreFocusToPDFView()
    }

    func navigateForward() {
        let current = currentNavigationLocation()
        guard let target = try? navigationHistory.goForward(from: current) else { return }
        syncNavigationOverlayState()
        jumpToLocation(
            pageIndex: target.pageIndex,
            pointX: target.pointX,
            pointY: target.pointY,
            recordHistory: false
        )
        if searchModel.isVisible {
            searchSessionOrigin = currentNavigationLocation()
        }
        restoreFocusToPDFView()
    }

    func jumpToPage(_ pageIndex: Int, recordHistory: Bool) {
        jumpToLocation(
            pageIndex: pageIndex,
            pointX: nil,
            pointY: nil,
            recordHistory: recordHistory
        )
    }

    private func goToClampedPage(
        pageIndex: Int,
        pointX: Double?,
        pointY: Double?
    ) {
        guard pdfDocument.pageCount > 0 else { return }
        let clampedPageIndex = min(max(0, pageIndex), pdfDocument.pageCount - 1)
        guard let targetPage = pdfDocument.page(at: clampedPageIndex) else { return }

        let cropBox = targetPage.bounds(for: .cropBox).standardized
        let hasValidCropBox = !cropBox.isNull
            && !cropBox.isEmpty
            && cropBox.minX.isFinite
            && cropBox.maxX.isFinite
            && cropBox.minY.isFinite
            && cropBox.maxY.isFinite

        pdfView.performManagedNavigation {
            if hasValidCropBox {
                let rawX = (pointX?.isFinite == true) ? CGFloat(pointX!) : cropBox.minX
                let rawY = (pointY?.isFinite == true) ? CGFloat(pointY!) : cropBox.maxY
                let clampedX = min(max(rawX, cropBox.minX), cropBox.maxX)
                let clampedY = min(max(rawY, cropBox.minY), cropBox.maxY)
                let destination = PDFDestination(
                    page: targetPage,
                    at: CGPoint(x: clampedX, y: clampedY)
                )
                pdfView.go(to: destination)
            } else {
                pdfView.go(to: targetPage)
            }
        }
    }

    func jumpToLocation(
        pageIndex: Int,
        pointX: Double?,
        pointY: Double?,
        recordHistory: Bool
    ) {
        guard pdfDocument.pageCount > 0 else { return }
        let origin = pdfView.captureTopLeftScrollPosition()?.navigationLocation
        goToClampedPage(pageIndex: pageIndex, pointX: pointX, pointY: pointY)

        let destination = pdfView.captureTopLeftScrollPosition()?.navigationLocation
        if recordHistory {
            recordNavigationJump(from: origin, to: destination)
            if searchModel.isVisible, let destination {
                searchSessionOrigin = destination
            }
        }

        updateProgressSnapshot()
        syncSidebarCurrentPage()
        refreshBookmarkState()
        pdfView.refreshPhotoOverlay()
        scheduleDebouncedSave()
    }

    private func currentNavigationLocation() -> NavigationLocation {
        if let captured = pdfView.captureTopLeftScrollPosition() {
            return captured.navigationLocation
        }
        return NavigationLocation(
            pageIndex: currentPageIndex(),
            pointX: readingState.pointX,
            pointY: readingState.pointY
        )
    }

    // MARK: - Bookmarks & Jump Marks

    func toggleBookmarkOnCurrentPage() {
        let pageIndex = currentPageIndex()
        let captured = pdfView.captureTopLeftScrollPosition()
        let pointY = (captured?.pageIndex == pageIndex) ? captured?.pointY : nil
        let nowMillis = Int64(Date().timeIntervalSince1970 * 1000)

        do {
            let added = try store.toggleBookmark(
                fingerprint: fingerprint,
                pageIndex: pageIndex,
                pointY: pointY,
                defaultLabel: nil,
                createdAt: nowMillis
            )
            reloadBookmarks()
            if added != nil {
                showTransientStatusBadge("Bookmarked Page \(pageIndex + 1)")
            } else {
                showTransientStatusBadge("Removed bookmark on Page \(pageIndex + 1)")
            }
            onDocumentStateMutated?()
        } catch {
            Self.logger.error("Failed to toggle bookmark: \(error.localizedDescription, privacy: .public)")
            showTransientStatusBadge("Could not update bookmark")
        }
    }

    private func renameBookmark(id: Int64, label: String) {
        do {
            try store.updateBookmarkLabel(id: id, label: label)
            reloadBookmarks()
            onDocumentStateMutated?()
        } catch {
            Self.logger.error("Failed to rename bookmark: \(error.localizedDescription, privacy: .public)")
        }
        restoreFocusToPDFView()
    }

    private func deleteBookmark(id: Int64) {
        do {
            try store.removeBookmark(id: id)
            reloadBookmarks()
            onDocumentStateMutated?()
        } catch {
            Self.logger.error("Failed to delete bookmark: \(error.localizedDescription, privacy: .public)")
        }
        restoreFocusToPDFView()
    }

    private func reloadBookmarks() {
        bookmarks = (try? store.bookmarks(fingerprint: fingerprint)) ?? []
        sidebarModel.bookmarks = bookmarks
        refreshBookmarkState()
    }

    private func refreshBookmarkState() {
        let page = currentPageIndex()
        overlayModel.isCurrentPageBookmarked = bookmarks.contains { $0.pageIndex == page }
    }

    private func setJumpMark(key: String) {
        let location = currentNavigationLocation()
        let nowMillis = Int64(Date().timeIntervalSince1970 * 1000)
        let record = JumpMarkRecord(
            fingerprint: fingerprint,
            markKey: key,
            pageIndex: location.pageIndex,
            pointX: location.pointX,
            pointY: location.pointY,
            updatedAt: nowMillis
        )
        do {
            try store.setJumpMark(record)
            showTransientStatusBadge("Mark '\(key)' set (Page \(location.pageIndex + 1))")
        } catch {
            Self.logger.error("Failed to set jump mark '\(key, privacy: .public)': \(error.localizedDescription, privacy: .public)")
            showTransientStatusBadge("Could not set mark '\(key)'")
        }
    }

    private func jumpToMark(key: String) {
        do {
            guard let mark = try store.jumpMark(fingerprint: fingerprint, markKey: key) else {
                NSSound.beep()
                showTransientStatusBadge("Mark '\(key)' not set")
                return
            }
            let clampedPage = min(max(0, mark.pageIndex), max(0, pdfDocument.pageCount - 1))
            jumpToLocation(
                pageIndex: clampedPage,
                pointX: mark.pointX,
                pointY: mark.pointY,
                recordHistory: true
            )
            showTransientStatusBadge("Jumped to mark '\(key)' (Page \(clampedPage + 1))")
            restoreFocusToPDFView()
        } catch {
            Self.logger.error("Failed to load jump mark '\(key, privacy: .public)': \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Search (Off-Main-Thread via DocumentSearchEngine)

    private func installSearchBar() -> VisibilityHitHostingView<SearchBarView> {
        if let searchBarHostingView { return searchBarHostingView }
        let bar = VisibilityHitHostingView(rootView: SearchBarView(model: searchModel), isInteractive: false)
        bar.translatesAutoresizingMaskIntoConstraints = false
        readerContainerView.addSubview(bar, positioned: .above, relativeTo: topBarHostingView)
        let top = bar.topAnchor.constraint(
            equalTo: readerContainerView.topAnchor,
            constant: overlayModel.isTopBarVisible ? 54 : 14
        )
        NSLayoutConstraint.activate([
            top, bar.trailingAnchor.constraint(equalTo: readerContainerView.trailingAnchor, constant: -14),
        ])
        searchBarTopConstraint = top
        searchBarHostingView = bar
        return bar
    }

    func openSearchBar() {
        if commandPaletteController.isVisible {
            commandPaletteController.dismiss(notifyDelegate: false)
        }
        window?.makeKeyAndOrderFront(nil)

        shortcutEngine.reset()
        clearPendingPrefixBadgeIfNeeded()

        if !searchModel.isVisible || searchSessionOrigin == nil {
            searchSessionOrigin = currentNavigationLocation()
        }

        searchModel.isVisible = true
        let searchBar = installSearchBar()
        searchBar.isInteractive = true
        searchBar.isHidden = false
        searchModel.focusRequestToken += 1

        if !searchModel.queryText.isEmpty && searchModel.matches.isEmpty && !searchModel.isSearching {
            scheduleSearch()
        }
    }

    /// Goes to a page found by a library search, with its text highlighted.
    func showSearchResult(pageIndex: Int, text: String) {
        Task { [weak self] in
            // A newly opened document first returns to where it was last read.
            while let self, self.isRestoringState, !self.isClosing {
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard let self, !self.isClosing else { return }
            self.jumpToPage(pageIndex, recordHistory: true)
            self.searchModel.isRegex = false
            self.searchModel.isCaseSensitive = false
            self.searchModel.queryText = text
            self.openSearchBar()
            self.searchSessionOrigin = self.currentNavigationLocation()
            self.scheduleSearch()
        }
    }

    func dismissSearchBar() {
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        searchSessionOrigin = nil

        searchModel.isVisible = false
        searchModel.isSearching = false
        searchModel.matches = []
        searchModel.currentMatchIndex = 0
        searchModel.isTruncated = false
        searchModel.errorMessage = nil
        searchBarHostingView?.isInteractive = false
        searchBarHostingView?.isHidden = true

        clearSearchHighlights()

        sidebarModel.searchQuery = ""
        sidebarModel.searchMatches = []
        sidebarModel.activeSearchMatchID = nil
        sidebarModel.searchIsTruncated = false
        sidebarModel.isSearching = false
        sidebarModel.searchError = nil
        if sidebarModel.activeTab == .search {
            sidebarModel.activeTab = lastNonSearchSidebarTab
        }

        restoreFocusToPDFView()
    }

    func findNextMatch() {
        guard !searchModel.matches.isEmpty else {
            if !searchModel.isVisible {
                openSearchBar()
            }
            return
        }
        let nextIndex = (searchModel.currentMatchIndex + 1) % searchModel.matches.count
        jumpToSearchMatch(at: nextIndex, recordHistory: true)
    }

    func findPreviousMatch() {
        guard !searchModel.matches.isEmpty else {
            if !searchModel.isVisible {
                openSearchBar()
            }
            return
        }
        let count = searchModel.matches.count
        let prevIndex = (searchModel.currentMatchIndex - 1 + count) % count
        jumpToSearchMatch(at: prevIndex, recordHistory: true)
    }

    private func clearSearchHighlights() {
        searchMatchesByPage.removeAll()
        lastHighlightedPageRange.removeAll()
        pdfView.highlightedSelections = nil
        pdfView.setCurrentSelection(nil, animate: false)
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        let generation = searchGeneration

        let pattern = searchModel.queryText
        sidebarModel.searchQuery = pattern

        if pattern.isEmpty {
            searchModel.isSearching = false
            searchModel.matches = []
            searchModel.currentMatchIndex = 0
            searchModel.isTruncated = false
            searchModel.errorMessage = nil

            sidebarModel.isSearching = false
            sidebarModel.searchMatches = []
            sidebarModel.activeSearchMatchID = nil
            sidebarModel.searchIsTruncated = false
            sidebarModel.searchError = nil

            clearSearchHighlights()
            return
        }

        let query = SearchQuery(
            pattern: pattern,
            isRegex: searchModel.isRegex,
            isCaseSensitive: searchModel.isCaseSensitive
        )
        let existingPageTexts = cachedPageTexts
        let textGeneration = pageTextsGeneration
        let documentURL = fileURL
        let unlockedCopy = existingPageTexts == nil ? makeUnlockedCopy() : nil

        searchModel.isSearching = true
        searchModel.errorMessage = nil
        sidebarModel.isSearching = true
        sidebarModel.searchError = nil

        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }

            let detached = Task.detached(priority: .userInitiated) { () -> Result<([String], SearchResult), Error> in
                do {
                    let pageTexts: [String]
                    if let existingPageTexts {
                        pageTexts = existingPageTexts
                    } else {
                        guard !Task.isCancelled else {
                            return .success(([], SearchResult(matches: [], isTruncated: false, wasCancelled: true)))
                        }
                        guard let readOnlyDocument = unlockedCopy?.document
                            ?? PDFDocument(url: documentURL)
                        else {
                            throw SkraError.invalidPDF(path: documentURL.path)
                        }
                        guard let extracted = DocumentSearchEngine.extractPageTexts(
                            from: readOnlyDocument,
                            isCancelled: { Task.isCancelled }
                        ) else {
                            return .success(([], SearchResult(matches: [], isTruncated: false, wasCancelled: true)))
                        }
                        pageTexts = extracted
                    }

                    let result = try DocumentSearchEngine.search(
                        pageTexts: pageTexts,
                        query: query,
                        isCancelled: { Task.isCancelled }
                    )
                    return .success((pageTexts, result))
                } catch {
                    return .failure(error)
                }
            }

            let outcome = await withTaskCancellationHandler {
                await detached.value
            } onCancel: {
                detached.cancel()
            }

            guard !Task.isCancelled, let self, self.searchGeneration == generation else {
                return
            }
            switch outcome {
            case .success(let (extractedTexts, result)):
                if !result.wasCancelled,
                   self.cachedPageTexts == nil,
                   self.pageTextsGeneration == textGeneration,
                   (!extractedTexts.isEmpty || self.pdfDocument.pageCount == 0)
                {
                    self.cachedPageTexts = extractedTexts
                }
                self.applySearchOutcome(.success(result))
            case .failure(let error):
                self.applySearchOutcome(.failure(error))
            }
        }
    }

    private func applySearchOutcome(_ outcome: Result<SearchResult, Error>) {
        searchModel.isSearching = false
        sidebarModel.isSearching = false

        switch outcome {
        case .failure(let error):
            let message: String
            if case let SkraError.invalidInput(_, reason) = error {
                message = reason
            } else {
                message = error.localizedDescription
            }
            searchModel.errorMessage = message
            searchModel.matches = []
            searchModel.currentMatchIndex = 0
            searchModel.isTruncated = false

            sidebarModel.searchError = message
            sidebarModel.searchMatches = []
            sidebarModel.activeSearchMatchID = nil
            sidebarModel.searchIsTruncated = false

            clearSearchHighlights()

        case .success(let result):
            guard !result.wasCancelled else { return }
            searchModel.errorMessage = nil
            searchModel.matches = result.matches
            searchModel.isTruncated = result.isTruncated

            sidebarModel.searchError = nil
            sidebarModel.searchMatches = result.matches
            sidebarModel.searchIsTruncated = result.isTruncated

            if result.matches.isEmpty {
                searchModel.currentMatchIndex = 0
                sidebarModel.activeSearchMatchID = nil
                clearSearchHighlights()
                return
            }

            searchMatchesByPage = Dictionary(grouping: result.matches, by: \.pageIndex)
            lastHighlightedPageRange.removeAll()

            let anchorPage = searchSessionOrigin?.pageIndex ?? currentPageIndex()
            let initialIndex = result.matches.firstIndex { $0.pageIndex >= anchorPage } ?? 0
            jumpToSearchMatch(at: initialIndex, recordHistory: false)
            if let origin = searchSessionOrigin,
               let destination = pdfView.captureTopLeftScrollPosition()?.navigationLocation
            {
                recordNavigationJump(from: origin, to: destination)
            }
            updateVisibleSearchHighlights(force: true)
        }
    }

    private func updateVisibleSearchHighlights(force: Bool = false) {
        guard !searchMatchesByPage.isEmpty else {
            if !lastHighlightedPageRange.isEmpty {
                lastHighlightedPageRange.removeAll()
                pdfView.highlightedSelections = nil
            }
            return
        }

        let pageCount = pdfDocument.pageCount
        guard pageCount > 0 else { return }

        var targetPages = Set<Int>()
        for page in pdfView.visiblePages {
            let idx = pdfDocument.index(for: page)
            if idx != NSNotFound && idx >= 0 && idx < pageCount {
                targetPages.insert(idx)
                if idx > 0 { targetPages.insert(idx - 1) }
                if idx + 1 < pageCount { targetPages.insert(idx + 1) }
            }
        }
        if targetPages.isEmpty {
            let current = currentPageIndex()
            targetPages.insert(current)
            if current > 0 { targetPages.insert(current - 1) }
            if current + 1 < pageCount { targetPages.insert(current + 1) }
        }

        if !force && targetPages == lastHighlightedPageRange {
            return
        }
        lastHighlightedPageRange = targetPages

        var selections: [PDFSelection] = []
        for pageIndex in targetPages.sorted() {
            guard let pageMatches = searchMatchesByPage[pageIndex] else { continue }
            for match in pageMatches {
                if let selection = makePDFSelection(for: match) {
                    selections.append(selection)
                }
            }
        }
        pdfView.highlightedSelections = selections.isEmpty ? nil : selections
    }

    private func makePDFSelection(for match: SearchMatch) -> PDFSelection? {
        guard match.pageIndex >= 0,
              match.pageIndex < pdfDocument.pageCount,
              let page = pdfDocument.page(at: match.pageIndex),
              let selection = page.selection(for: match.rangeUTF16)
        else {
            return nil
        }
        selection.color = NSColor.systemYellow.withAlphaComponent(0.45)
        return selection
    }

    private func jumpToSearchMatch(at index: Int, recordHistory: Bool) {
        guard index >= 0, index < searchModel.matches.count else { return }
        let match = searchModel.matches[index]
        searchModel.currentMatchIndex = index
        sidebarModel.activeSearchMatchID = match.id

        let historyOrigin = recordHistory
            ? pdfView.captureTopLeftScrollPosition()?.navigationLocation
            : nil

        pdfView.performManagedNavigation {
            if let selection = makePDFSelection(for: match) {
                annotations.searchSelection = selection
                pdfView.setCurrentSelection(selection, animate: true)
                pdfView.go(to: selection)
            } else if match.pageIndex >= 0,
                      match.pageIndex < pdfDocument.pageCount,
                      let page = pdfDocument.page(at: match.pageIndex)
            {
                pdfView.setCurrentSelection(nil, animate: false)
                pdfView.go(to: page)
            }
        }

        let destination = pdfView.captureTopLeftScrollPosition()?.navigationLocation
        if recordHistory {
            recordNavigationJump(from: historyOrigin, to: destination)
            if let destination {
                searchSessionOrigin = destination
            }
        }

        updateVisibleSearchHighlights()
        updateProgressSnapshot()
        syncSidebarCurrentPage()
        refreshBookmarkState()
        pdfView.refreshPhotoOverlay()
        scheduleDebouncedSave()
    }

    // MARK: - Command Palette

    func openCommandPalette(initialQuery: String = "") {
        if commandPaletteController.isVisible && initialQuery.isEmpty {
            commandPaletteController.dismiss(notifyDelegate: true)
            return
        }

        shortcutEngine.reset()
        clearPendingPrefixBadgeIfNeeded()

        let actions = CommandPaletteEngine.defaultActionItems(preferences: appPreferences)
        let recents = (try? store.recentDocuments(limit: 50)) ?? []
        let items = CommandPaletteEngine.buildItems(
            actions: actions,
            outlineItems: outlineItems,
            bookmarks: bookmarks,
            recentDocuments: recents,
            currentFingerprint: fingerprint
        )

        commandPaletteController.present(
            relativeTo: window,
            items: items,
            pageCount: pdfDocument.pageCount,
            initialQuery: initialQuery,
            appearance: readerContainerView.appearance
        )
    }

    private func executeCommandPaletteItem(_ item: CommandPaletteItem) {
        var shouldRestoreFocus = true

        switch item.payload {
        case .jumpToPage(let pageIndex):
            jumpToPage(pageIndex, recordHistory: true)

        case .jumpToOutline(let pageIndex, let pointX, let pointY):
            jumpToLocation(
                pageIndex: pageIndex,
                pointX: pointX,
                pointY: pointY,
                recordHistory: true
            )

        case .jumpToBookmark(_, let pageIndex, let pointY):
            jumpToLocation(
                pageIndex: pageIndex,
                pointX: nil,
                pointY: pointY,
                recordHistory: true
            )

        case .openRecentDocument(_, let filePath):
            shouldRestoreFocus = false
            (NSApp.delegate as? AppDelegate)?.openDocument(
                at: URL(fileURLWithPath: filePath),
                tabbedIn: window
            )

        case .action(let actionID):
            shouldRestoreFocus = executePaletteAction(actionID)
        }

        if shouldRestoreFocus {
            restoreFocusToPDFView(makeKey: true)
        }
    }

    /// Executes a `CommandPaletteActionID` and returns `true` if focus should be restored to `pdfView`.
    @discardableResult
    func executePaletteAction(_ actionID: CommandPaletteActionID) -> Bool {
        switch actionID {
        case .themeLight:
            setThemeOverride(.light)
            return true
        case .themeDark:
            setThemeOverride(.dark)
            return true
        case .themeSepia:
            setThemeOverride(.sepia)
            return true
        case .themeSoftPaper:
            setThemeOverride(.softPaper)
            return true
        case .themeUseDefault:
            setThemeOverride(nil)
            return true
        case .cycleTheme:
            cycleColorTheme()
            return true
        case .modeContinuous:
            setDisplayMode(.continuous)
            return true
        case .modeSingle:
            setDisplayMode(.single)
            return true
        case .modeBook:
            setDisplayMode(.book)
            return true
        case .toggleFirstPageIsCover:
            toggleFirstPageIsCover()
            return true
        case .toggleMarginCrop:
            toggleMarginCrop()
            return true
        case .togglePreservePhotos:
            togglePreservePhotos()
            return true
        case .toggleSidebar:
            toggleSidebar()
            return true
        case .showSidebarContents:
            showSidebar(tab: .contents)
            return true
        case .showSidebarThumbnails:
            showSidebar(tab: .thumbnails)
            return true
        case .showSidebarBookmarks:
            showSidebar(tab: .bookmarks)
            return true
        case .showSidebarAnnotations:
            showSidebar(tab: .annotations)
            return true
        case .toggleBookmark:
            toggleBookmarkOnCurrentPage()
            return true
        case .openSearch:
            openSearchBar()
            return false
        case .navigateBack:
            navigateBack()
            return true
        case .navigateForward:
            navigateForward()
            return true
        case .toggleFullscreen:
            toggleDistractionFreeFullscreen()
            return true
        case .zoomIn:
            zoomIn()
            return true
        case .zoomOut:
            zoomOut()
            return true
        case .zoomActualSize:
            zoomActualSize()
            return true
        case .zoomToFit:
            zoomToFit()
            return true
        case .highlightSelection:
            annotations.markUpSelection(.highlight(.yellow))
            return true
        case .addNote:
            annotations.addNote()
            return true
        case .snipRegion:
            annotations.snip()
            return false
        case .placeSignature:
            annotations.placeSignature()
            return false
        case .drawSignature:
            annotations.drawSignature()
            return false
        case .exportNotes:
            annotations.exportNotes()
            return false
        case .splitSideBySide:
            openSplit(sideBySide: true)
            return true
        case .splitStacked:
            openSplit(sideBySide: false)
            return true
        case .pinRegion:
            pinRegion()
            return false
        case .closeSplit:
            splitPane.close()
            return true
        case .recognizePage:
            recognizeText(onCurrentPageOnly: true)
            return true
        case .recognizeDocument:
            recognizeText(onCurrentPageOnly: false)
            return true
        case .organizePages:
            openPageOrganizer()
            return false
        case .compressScreen:
            saveCompressedCopy(.screen)
            return false
        case .compressBalanced:
            saveCompressedCopy(.balanced)
            return false
        case .compressPrint:
            saveCompressedCopy(.print)
            return false
        case .openLibrary:
            (NSApp.delegate as? AppDelegate)?.openLibrary(nil)
            return false
        case .saveDocument:
            saveDocument()
            return true
        case .printDocument:
            printDocument()
            return false
        case .openFile:
            (NSApp.delegate as? AppDelegate)?.openDocumentPanel(nil)
            return false
        case .openContinueReading:
            (NSApp.delegate as? AppDelegate)?.showContinueReading(nil)
            return false
        case .openSettings:
            (NSApp.delegate as? AppDelegate)?.openSettings(nil)
            return false
        }
    }

    // MARK: - Keyboard Shortcuts (KeyboardShortcutEngine)

    override func keyDown(with event: NSEvent) {
        if handlePDFKeyDown(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if shortcutEngine.pendingPrefix != nil {
            shortcutEngine.reset()
            clearPendingPrefixBadgeIfNeeded()
            return
        }
        if searchModel.isVisible && !isCurrentlyEditingText() {
            dismissSearchBar()
            return
        }
        super.cancelOperation(sender)
    }

    private func isInteractivePDFWidgetFocused() -> Bool {
        guard let responderView = window?.firstResponder as? NSView,
              responderView !== pdfView,
              responderView.isDescendant(of: pdfView)
        else {
            return false
        }
        var current: NSView? = responderView
        while let view = current, view !== pdfView {
            if view is NSText {
                return true
            }
            if let control = view as? NSControl, !(control is NSScroller) {
                return true
            }
            current = view.superview
        }
        return false
    }

    private func isCurrentlyEditingText() -> Bool {
        if commandPaletteController.isVisible {
            return true
        }
        guard let responder = window?.firstResponder else {
            return false
        }
        if responder is NSText {
            return true
        }
        if let textField = responder as? NSTextField, textField.isEditable {
            return true
        }
        return isInteractivePDFWidgetFocused()
    }

    private func handlePDFKeyDown(_ event: NSEvent) -> Bool {
        linkPreview.hide()
        let characters = event.characters ?? ""
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var modifiers: KeyModifierFlags = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }

        let editingText = isCurrentlyEditingText()

        // Allow Escape to dismiss an open SearchBar when no two-key prefix is pending.
        if !editingText,
           shortcutEngine.pendingPrefix == nil,
           characters == "\u{1B}",
           searchModel.isVisible
        {
            dismissSearchBar()
            return true
        }

        let outcome = shortcutEngine.handleKey(
            characters: characters,
            modifiers: modifiers,
            isEditingText: editingText,
            preferences: appPreferences
        )

        switch outcome {
        case .ignored:
            clearPendingPrefixBadgeIfNeeded()
            return false

        case .awaitingMarkKey(let prefix):
            switch prefix {
            case .setJumpMark:
                showPendingPrefixBadge("Set mark (a–z)…")
            case .gotoJumpMark:
                showPendingPrefixBadge("Jump to mark (a–z)…")
            }
            return true

        case .cancelledPrefix:
            clearPendingPrefixBadgeIfNeeded()
            return true

        case .setJumpMark(let key):
            isShowingPendingPrefixBadge = false
            setJumpMark(key: key)
            return true

        case .gotoJumpMark(let key):
            isShowingPendingPrefixBadge = false
            jumpToMark(key: key)
            return true

        case .action(let action):
            clearPendingPrefixBadgeIfNeeded()
            executeShortcutAction(action)
            return true
        }
    }

    private func executeShortcutAction(_ action: ShortcutAction) {
        switch action {
        case .scrollDown:
            focusedPDFView.smoothScrollVertically(byPoints: 120.0)
        case .scrollUp:
            focusedPDFView.smoothScrollVertically(byPoints: -120.0)
        case .previousPage:
            if focusedPDFView.canGoToPreviousPage {
                focusedPDFView.goToPreviousPage(nil)
            }
        case .nextPage:
            if focusedPDFView.canGoToNextPage {
                focusedPDFView.goToNextPage(nil)
            }
        case .search:
            openSearchBar()
        case .goToPage:
            openCommandPalette(initialQuery: ":")
        case .toggleBookmark:
            toggleBookmarkOnCurrentPage()
        case .cycleTheme:
            cycleColorTheme()
        case .toggleDistractionFree:
            toggleDistractionFreeFullscreen()
        case .setJumpMarkPrefix, .gotoJumpMarkPrefix:
            break
        }
    }

    private func restoreFocusToPDFView(makeKey: Bool = false) {
        if makeKey {
            window?.makeKeyAndOrderFront(nil)
        }
        window?.makeFirstResponder(pdfView)
    }

    // MARK: - Transient Status Badge

    private func showPendingPrefixBadge(_ text: String) {
        statusBadgeTask?.cancel()
        statusBadgeTask = nil
        isShowingPendingPrefixBadge = true
        overlayModel.statusBadgeText = text
    }

    private func clearPendingPrefixBadgeIfNeeded() {
        guard isShowingPendingPrefixBadge else { return }
        isShowingPendingPrefixBadge = false
        statusBadgeTask?.cancel()
        statusBadgeTask = nil
        overlayModel.statusBadgeText = nil
    }

    private func showTransientStatusBadge(_ text: String, durationSeconds: Double = 1.8) {
        statusBadgeTask?.cancel()
        isShowingPendingPrefixBadge = false
        overlayModel.statusBadgeText = text
        statusBadgeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(durationSeconds * 1000)))
            guard !Task.isCancelled, let self, !self.isShowingPendingPrefixBadge else { return }
            self.overlayModel.statusBadgeText = nil
        }
    }

    // MARK: - Document Metadata (Outline, Bookmarks, Lazy Annotations)

    private func loadAnnotationsIfNeeded(force: Bool = false) {
        guard force || !hasLoadedAnnotations else { return }
        sidebarModel.annotations = PDFAnnotationExtractor.extract(from: pdfDocument)
        hasLoadedAnnotations = true
    }

    private func annotationsDidChange() {
        markEdited()
        if isSidebarVisible && sidebarModel.activeTab == .annotations {
            loadAnnotationsIfNeeded(force: true)
        } else {
            hasLoadedAnnotations = false
        }
    }

    private func reloadDocumentMetadata(reloadThumbnailDocument: Bool) {
        outlineItems = PDFOutlineExtractor.extract(from: pdfDocument)
        sidebarModel.unlockedCopy = makeUnlockedCopy()
        sidebarModel.pageCount = pdfDocument.pageCount
        sidebarModel.outlineItems = outlineItems
        if reloadThumbnailDocument {
            if isSidebarVisible && sidebarModel.activeTab == .annotations {
                loadAnnotationsIfNeeded(force: true)
            } else if hasLoadedAnnotations {
                hasLoadedAnnotations = false
                sidebarModel.annotations = []
            }
        }
        reloadBookmarks()
        syncSidebarCurrentPage()
        sidebarModel.updateRenderingStyle(
            documentKey: fingerprint,
            theme: effectiveTheme,
            darkPageOverride: readingState.darkPageOverride,
            preservePhotos: readingState.preservePhotos,
            cropBoxes: currentActiveCropBoxes(),
            forceDocumentReload: reloadThumbnailDocument
        )
    }

    private func syncSidebarCurrentPage() {
        sidebarModel.currentPageIndex = currentPageIndex()
    }

    private func currentActiveCropBoxes() -> [Int: CGRect] {
        guard readingState.marginCropEnabled, !originalCropBoxes.isEmpty else {
            return [:]
        }
        var active: [Int: CGRect] = [:]
        active.reserveCapacity(originalCropBoxes.count)
        for pageIndex in originalCropBoxes.keys {
            if let page = pdfDocument.page(at: pageIndex) {
                active[pageIndex] = page.bounds(for: .cropBox)
            }
        }
        return active
    }

    // MARK: - Preferences & Reading Controls

    func applyUpdatedPreferences(_ preferences: AppPreferences) {
        self.appPreferences = preferences
        if !preferences.singleKeyShortcutsEnabled {
            shortcutEngine.reset()
            clearPendingPrefixBadgeIfNeeded()
        }
        overlayModel.showProgressBar = preferences.showProgressBar
        applyCurrentTheme()
        updateProgressSnapshot()
    }

    func setDisplayMode(_ mode: DisplayMode) {
        readingState.displayMode = mode
        pdfView.applyDisplayMode(mode, firstPageIsCover: readingState.firstPageIsCover)
        overlayModel.displayMode = mode
        updateProgressSnapshot()
        flushReadingStateSync()
    }

    func toggleFirstPageIsCover() {
        readingState.firstPageIsCover.toggle()
        pdfView.applyDisplayMode(
            readingState.displayMode,
            firstPageIsCover: readingState.firstPageIsCover
        )
        if readingState.marginCropEnabled {
            applyMarginCropInMemory(enabled: true)
        }
        overlayModel.firstPageIsCover = readingState.firstPageIsCover
        flushReadingStateSync()
    }

    func toggleMarginCrop() {
        setMarginCropEnabled(!readingState.marginCropEnabled)
    }

    func setMarginCropEnabled(_ enabled: Bool) {
        applyMarginCropInMemory(enabled: enabled)
        overlayModel.marginCropEnabled = readingState.marginCropEnabled
        flushReadingStateSync()
    }

    /// Turns trimming off at once, or on as soon as every page has been checked in the background.
    private func applyMarginCropInMemory(enabled: Bool) {
        marginCropTask?.cancel()
        marginCropTask = nil
        readingState.marginCropEnabled = enabled

        guard enabled else {
            updateCropBoxes {
                marginCropEngine.restoreOriginalCropBoxes(originalCropBoxes, on: pdfDocument)
                originalCropBoxes.removeAll()
            }
            return
        }

        let url = fileURL
        let unlockedCopy = makeUnlockedCopy()
        let trimmedPages = originalCropBoxes
        let engine = marginCropEngine
        let skipCoverPage = readingState.firstPageIsCover && pdfDocument.pageCount > 2
        marginCropTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<MarginCropPlan, Error> in
                Result {
                    guard let document = unlockedCopy?.document ?? PDFDocument(url: url) else {
                        throw SkraError.invalidPDF(path: url.path)
                    }
                    if unlockedCopy != nil {
                        engine.restoreOriginalCropBoxes(trimmedPages, on: document)
                    }
                    return try engine.computeCropPlan(for: document, skipCoverPage: skipCoverPage)
                }
            }.value

            while let self, self.isRestoringState, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard !Task.isCancelled, let self, !self.isClosing else { return }
            switch result {
            case .success(let plan):
                self.updateCropBoxes {
                    engine.restoreOriginalCropBoxes(self.originalCropBoxes, on: self.pdfDocument)
                    self.originalCropBoxes = engine.applyCropPlan(plan, to: self.pdfDocument)
                }
            case .failure(let error):
                self.setMarginCropEnabled(false)
                NSAlert.presentWarning(
                    title: "Margin Trimming Failed",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func updateCropBoxes(_ change: () -> Void) {
        let wasRestoring = isRestoringState
        let savedPosition = wasRestoring ? nil : pdfView.captureTopLeftScrollPosition()
        isRestoringState = true
        defer { isRestoringState = wasRestoring }

        change()

        // Immediately recalculate PDFView inner page frames, restore scroll position, and
        // invalidate dark-page cache & photo cutouts.
        pdfView.layoutDocumentView()
        if let savedPosition {
            restoreScrollPosition(savedPosition)
        }

        detectedDarkPageCache.removeAll()
        if effectiveTheme == .dark && readingState.darkPageOverride == nil {
            applyCurrentTheme()
        } else {
            sidebarModel.updateRenderingStyle(
                documentKey: fingerprint,
                theme: effectiveTheme,
                darkPageOverride: readingState.darkPageOverride,
                preservePhotos: readingState.preservePhotos,
                cropBoxes: currentActiveCropBoxes()
            )
        }
        pdfView.refreshPhotoOverlay()
        updateProgressSnapshot()
    }

    private func restoreScrollPosition(_ position: CapturedScrollPosition) {
        goToClampedPage(
            pageIndex: position.pageIndex,
            pointX: position.pointX,
            pointY: position.pointY
        )
    }

    func setThemeOverride(_ theme: ColorTheme?) {
        readingState.themeOverride = theme
        overlayModel.themeOverride = theme
        applyCurrentTheme()
        flushReadingStateSync()
        onDocumentStateMutated?()
    }

    func cycleColorTheme() {
        let allThemes = ColorTheme.allCases
        let current = effectiveTheme
        let nextIndex = ((allThemes.firstIndex(of: current) ?? 0) + 1) % allThemes.count
        let nextTheme = allThemes[nextIndex]
        setThemeOverride(nextTheme)
        showTransientStatusBadge("Theme: \(nextTheme.displayName)")
    }

    func togglePreservePhotos() {
        readingState.preservePhotos.toggle()
        overlayModel.preservePhotos = readingState.preservePhotos
        applyCurrentTheme()
        flushReadingStateSync()
        onDocumentStateMutated?()
    }

    func setDarkPageOverride(_ override: Bool?) {
        readingState.darkPageOverride = override
        applyCurrentTheme()
        flushReadingStateSync()
        onDocumentStateMutated?()
    }

    func zoomIn() {
        focusedPDFView.autoScales = false
        focusedPDFView.zoomIn(nil)
        scheduleDebouncedSave()
    }

    func zoomOut() {
        focusedPDFView.autoScales = false
        focusedPDFView.zoomOut(nil)
        scheduleDebouncedSave()
    }

    func zoomActualSize() {
        focusedPDFView.autoScales = false
        focusedPDFView.scaleFactor = 1.0
        scheduleDebouncedSave()
    }

    func zoomToFit() {
        focusedPDFView.autoScales = true
        scheduleDebouncedSave()
    }

    func toggleDistractionFreeFullscreen() {
        window?.toggleFullScreen(nil)
    }

    private func applyCurrentTheme() {
        let theme = effectiveTheme
        overlayModel.effectiveTheme = theme
        // The bars let the page show through, so they must match it rather than the Mac's appearance.
        readerContainerView.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)

        // Until the saved position is restored, the view is still on the first page.
        let isDarkPage = resolveIsAlreadyDarkPage(
            for: hasCompletedInitialRestore ? currentPageIndex() : readingState.pageIndex
        )
        pdfView.applyTheme(
            theme,
            isAlreadyDarkPage: isDarkPage,
            preservePhotos: readingState.preservePhotos
        )
        splitPane.pane?.apply(referencePaneStyle)

        sidebarModel.updateRenderingStyle(
            documentKey: fingerprint,
            theme: theme,
            darkPageOverride: readingState.darkPageOverride,
            preservePhotos: readingState.preservePhotos,
            cropBoxes: currentActiveCropBoxes()
        )

        let palette = colorThemeEngine.palette(for: theme)
        window?.backgroundColor = (theme == .light)
            ? NSColor.windowBackgroundColor
            : palette.background.nsColor
    }

    private func resolveIsAlreadyDarkPage(for pageIndex: Int) -> Bool {
        if let override = readingState.darkPageOverride {
            return override
        }
        if let cached = detectedDarkPageCache[pageIndex] {
            return cached
        }
        guard let page = pdfDocument.page(at: pageIndex) else {
            return false
        }
        let detected: Bool
        if let check = firstDarkPageCheck, check.page === page {
            detected = check.wait()
        } else {
            detected = (try? colorThemeEngine.isDarkPage(page)) ?? false
        }
        firstDarkPageCheck = nil
        detectedDarkPageCache[pageIndex] = detected
        return detected
    }

    /// Checks the current page and the ones around it in the background, so that turning to an
    /// already dark page is smooth and does not invert it first.
    private func detectDarkPagesNearby() {
        darkPageTask?.cancel()
        let current = currentPageIndex()
        let unknown = [current, current + 1, current - 1, current + 2].filter {
            $0 >= 0 && $0 < pdfDocument.pageCount && detectedDarkPageCache[$0] == nil
        }
        guard !unknown.isEmpty else { return }
        let source = BackgroundDocument(document: pdfDocument)
        let engine = colorThemeEngine
        let generation = pageTextsGeneration
        darkPageTask = Task { [weak self] in
            for index in unknown {
                let work = Task.detached(priority: .userInitiated) {
                    source.document.page(at: index).flatMap { try? engine.isDarkPage($0) } ?? false
                }
                let isDark = await work.value
                guard let self, !Task.isCancelled, generation == self.pageTextsGeneration else { return }
                self.detectedDarkPageCache[index] = isDark
                if index == self.currentPageIndex(), self.effectiveTheme == .dark {
                    self.applyCurrentTheme()
                }
            }
        }
    }

    // MARK: - Save & Fingerprint Migration

    @discardableResult
    func saveDocument() -> Bool {
        guard !pdfDocument.isLocked else {
            NSSound.beep()
            return false
        }
        commitFieldEditing()
        followRenamedFile()

        if FileRevision.current(of: fileURL) != diskRevision {
            switch askAboutChangedFile() {
            case .overwrite: break
            case .saveCopy: return saveCopy()
            case .cancel: return false
            }
        }

        flushReadingStateSync()

        do {
            let willMutateCropBoxes = !originalCropBoxes.isEmpty
            let wasRestoring = isRestoringState
            let savedPosition = (!wasRestoring && willMutateCropBoxes)
                ? pdfView.captureTopLeftScrollPosition()
                : nil

            do {
                isRestoringState = true
                defer {
                    if willMutateCropBoxes {
                        pdfView.layoutDocumentView()
                        if let savedPosition {
                            restoreScrollPosition(savedPosition)
                        }
                        pdfView.refreshPhotoOverlay()
                        updateProgressSnapshot()
                    }
                    isRestoringState = wasRestoring
                }

                try SafePDFWriter.writeAtomically(
                    document: pdfDocument,
                    to: fileURL,
                    originalCropBoxes: originalCropBoxes
                )
            }
            diskRevision = FileRevision.current(of: fileURL)
            fileBookmark = try? fileURL.bookmarkData()
            markSaved()
            hasReplacedPages = false

            let newFingerprint = try FileFingerprint.compute(for: fileURL)
            let nowMillis = Int64(Date().timeIntervalSince1970 * 1000)

            if newFingerprint != fingerprint {
                let oldFingerprint = fingerprint
                let newRecord = DocumentRecord(
                    fingerprint: newFingerprint,
                    lastPath: fileURL.path,
                    title: documentTitle,
                    pageCount: pdfDocument.pageCount,
                    lastOpenedAt: nowMillis
                )
                let migratedState = Self.migratedReadingState(
                    from: readingState,
                    toFingerprint: newFingerprint,
                    pageCount: pdfDocument.pageCount
                )
                let deleteOld = !(isFingerprintInUseByOtherController?(oldFingerprint, self) ?? false)
                try store.migrateDocumentFingerprint(
                    from: oldFingerprint,
                    to: newRecord,
                    state: migratedState,
                    deleteOldIfUnused: deleteOld
                )
                if deleteOld {
                    pageImageScanner.clearCache(forDocumentKey: oldFingerprint)
                }

                self.fingerprint = newFingerprint
                self.readingState = migratedState
                self.pdfView.documentKey = newFingerprint
                self.pdfView.refreshPhotoOverlay()
            } else {
                let updatedRecord = DocumentRecord(
                    fingerprint: fingerprint,
                    lastPath: fileURL.path,
                    title: documentTitle,
                    pageCount: pdfDocument.pageCount,
                    lastOpenedAt: nowMillis
                )
                try store.migrateDocumentFingerprint(
                    from: fingerprint,
                    to: updatedRecord,
                    state: readingState,
                    deleteOldIfUnused: false
                )
            }

            cachedPageTexts = nil
            pageTextsGeneration &+= 1
            progressIndex.invalidate()
            countWords()
            navigationHistory.pruneOutOfRange(pageCount: pdfDocument.pageCount)
            syncNavigationOverlayState()
            reloadDocumentMetadata(reloadThumbnailDocument: true)
            updateProgressSnapshot()

            if searchModel.isVisible && !searchModel.queryText.isEmpty {
                scheduleSearch()
            }

            onDocumentStateMutated?()
            return true
        } catch {
            NSAlert.presentWarning(title: "Could Not Save PDF", message: error.localizedDescription)
            return false
        }
    }

    // MARK: - Text Recognition

    var isRecognizingText: Bool { textRecognitionTask != nil }

    /// Makes scanned pages searchable. Calling it again while it runs stops it, keeping finished pages.
    func recognizeText(onCurrentPageOnly: Bool) {
        if let textRecognitionTask {
            textRecognitionTask.cancel()
            return
        }
        guard !pdfDocument.isLocked, pdfDocument.allowsDocumentChanges, let copy = makeUntrimmedCopy() else {
            showTransientStatusBadge("This PDF does not allow changes")
            NSSound.beep()
            return
        }
        let source = BackgroundDocument(document: copy)
        let indices = onCurrentPageOnly ? [currentPageIndex()] : Array(0..<pdfDocument.pageCount)

        textRecognitionTask = Task { [weak self] in
            var pages: [(index: Int, document: PDFDocument)] = []
            var scanCount = 0
            var failure: Error?
            for (position, index) in indices.enumerated() where !Task.isCancelled {
                self?.showPendingPrefixBadge("Recognizing text… \(position + 1) of \(indices.count)")
                let result = await Task.detached(priority: .userInitiated) { () -> Result<Data?, Error>? in
                    guard let page = source.document.page(at: index), TextRecognizer.needsText(page) else { return nil }
                    return Result { try TextRecognizer.addText(to: page) }
                }.value
                guard let result else { continue }
                scanCount += 1
                switch result {
                case .success(let data):
                    if let data, let document = PDFDocument(data: data) { pages.append((index, document)) }
                case .failure(let error):
                    failure = error
                }
            }
            guard let self, !self.isClosing else { return }
            self.textRecognitionTask = nil
            self.clearPendingPrefixBadgeIfNeeded()
            if !pages.isEmpty {
                self.annotations.forgetUndoHistory()
                self.replacePages(pages.compactMap { entry in
                    entry.document.page(at: 0).map { ReplacementPage(index: entry.index, page: $0, owner: entry.document) }
                })
                self.showTransientStatusBadge("Text added to \(pages.count) page\(pages.count == 1 ? "" : "s")")
            } else if let failure {
                NSAlert.presentWarning(title: "Could Not Recognize Text", message: failure.localizedDescription)
            } else if !Task.isCancelled {
                self.showTransientStatusBadge(scanCount == 0 ? "No scanned pages to recognize" : "No text found")
            }
        }
    }

    private struct ReplacementPage {
        let index: Int
        let page: PDFPage
        /// PDFKit cannot draw a page after the document it came from is gone.
        let owner: PDFDocument
    }

    private func replacePages(_ replacements: [ReplacementPage]) {
        let previous = replacements.compactMap { replacement in
            pdfDocument.page(at: replacement.index).map {
                ReplacementPage(index: replacement.index, page: $0, owner: pdfDocument)
            }
        }
        pdfDocument.keepAlive(replacements.map(\.owner))
        updateCropBoxes {
            for replacement in replacements {
                pdfDocument.replacePage(at: replacement.index, with: replacement.page)
            }
        }
        window?.undoManager?.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.replacePages(previous) }
        }
        window?.undoManager?.setActionName("Recognize Text")

        hasReplacedPages = true
        markEdited()
        pageContentDidChange()
    }

    /// Reloads everything derived from the pages after they were replaced or rearranged.
    private func pageContentDidChange() {
        cachedPageTexts = nil
        pageTextsGeneration &+= 1
        progressIndex.invalidate()
        countWords()
        pageImageScanner.clearCache(forDocumentKey: fingerprint)
        reloadDocumentMetadata(reloadThumbnailDocument: true)
        updateProgressSnapshot()
        if effectiveTheme == .dark {
            detectDarkPagesNearby()
        }
        splitPane.reload(style: referencePaneStyle)
        if searchModel.isVisible && !searchModel.queryText.isEmpty {
            scheduleSearch()
        }
    }

    // MARK: - Page Organizer

    func openPageOrganizer() {
        guard organizer == nil, let window, pdfDocument.allowsDocumentAssembly, !isRecognizingText,
              let copy = makeUntrimmedCopy()
        else {
            showTransientStatusBadge(isRecognizingText ? "Wait for text recognition to finish" : "This PDF does not allow changes")
            NSSound.beep()
            return
        }
        let model = PageOrganizerModel(copy: BackgroundDocument(document: copy))
        organizer = model
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: PageOrganizerView(model: model)))
        sheet.styleMask = [.titled, .resizable]
        sheet.setContentSize(NSSize(
            width: max(640, window.frame.width - 40), height: max(420, window.frame.height - 60)
        ))
        let close = { [weak self, weak window, weak sheet] in
            self?.organizer = nil
            if let sheet { window?.endSheet(sheet) }
        }
        model.onCancel = close
        model.onSave = { [weak self] arrangement, imports in
            guard let self, self.confirmDeletion(of: arrangement.deletedPageCount) else { return }
            if self.savePages(arrangement, imports: imports) { close() }
        }
        model.onSaveCopy = { [weak self] arrangement, imports in
            self?.saveCopyOfPages(arrangement, imports: imports)
        }
        window.beginSheet(sheet)
    }

    private func confirmDeletion(of count: Int) -> Bool {
        guard count > 0 else { return true }
        let alert = NSAlert()
        alert.messageText = "Delete \(count) page\(count == 1 ? "" : "s") from “\(fileURL.lastPathComponent)”?"
        alert.informativeText = "Saving removes them from the file. This can’t be undone."
        alert.addButton(withTitle: "Delete and Save").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return NSAlert.present(alert) == .alertFirstButtonReturn
    }

    /// Rearranges the pages and saves. The file is written first, so that if this fails the open
    /// document still matches it.
    func savePages(_ arrangement: PageArrangement, imports: [PDFDocument]) -> Bool {
        commitFieldEditing()
        followRenamedFile()
        if hasUnsavedEdits || FileRevision.current(of: fileURL) != diskRevision {
            // Settles conflicts with a newer file before anything is rearranged.
            guard saveDocument(), FileRevision.current(of: fileURL) == diskRevision else { return false }
        }
        do {
            guard let copy = makeUntrimmedCopy() else { return false }
            try copy.apply(arrangement, imports: imports)
            try SafePDFWriter.writeAtomically(document: copy, to: fileURL)
            diskRevision = FileRevision.current(of: fileURL)

            let wasTrimmed = readingState.marginCropEnabled
            applyMarginCropInMemory(enabled: false)
            let position = pdfView.captureTopLeftScrollPosition()
            annotations.hideSelectionBar()
            window?.undoManager?.removeAllActions()
            pdfDocument.keepAlive(imports)
            isRestoringState = true
            try pdfDocument.apply(arrangement, imports: imports)
            pdfView.layoutDocumentView()
            isRestoringState = false

            let newIndices = arrangement.newIndices
            try store.movePages(fingerprint: fingerprint, newIndices: newIndices)
            formEdits = FormEditTracker()
            navigationHistory = try NavigationHistory()
            detectedDarkPageCache.removeAll()
            if let position {
                goToClampedPage(
                    pageIndex: newIndices[position.pageIndex] ?? position.pageIndex,
                    pointX: position.pointX,
                    pointY: position.pointY
                )
            }
            guard saveDocument() else { return false }
            applyMarginCropInMemory(enabled: wasTrimmed)
            trackVisibleFormFields()
            pageContentDidChange()
            return true
        } catch {
            isRestoringState = false
            NSAlert.presentWarning(title: "Could Not Save Pages", message: error.localizedDescription)
            return false
        }
    }

    private func saveCopyOfPages(_ arrangement: PageArrangement, imports: [PDFDocument]) {
        chooseCopyLocation(suffix: "pages") { url in
            guard let copy = self.makeUntrimmedCopy() else { return }
            try copy.apply(arrangement, imports: imports)
            try SafePDFWriter.writeAtomically(document: copy, to: url)
        }
    }

    private func saveCompressedCopy(_ preset: CompressionPreset) {
        commitFieldEditing()
        guard pdfDocument.allowsDocumentChanges, let copy = makeUntrimmedCopy() else {
            showTransientStatusBadge("This PDF does not allow changes")
            NSSound.beep()
            return
        }
        showPendingPrefixBadge("Compressing…")
        let source = BackgroundDocument(document: copy)
        // Falls back to zero, which reports the result as not smaller, if the file has gone.
        let originalSize = FileRevision.current(of: fileURL)?.size ?? 0
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try PDFCompressor.compress(source.document, preset: preset) }
            }.value
            guard let self, !self.isClosing else { return }
            self.clearPendingPrefixBadgeIfNeeded()
            switch result {
            case .success(let data):
                guard data.count < originalSize else {
                    self.showTransientStatusBadge("\(preset.title) would not make this PDF smaller")
                    return
                }
                if self.chooseCopyLocation(suffix: "compressed", write: { try data.write(to: $0, options: .atomic) }) != nil {
                    let style = ByteCountFormatStyle(style: .file)
                    self.showTransientStatusBadge(
                        "\(Int64(originalSize).formatted(style)) → \(Int64(data.count).formatted(style))",
                        durationSeconds: 4
                    )
                }
            case .failure(let error):
                NSAlert.presentWarning(title: "Could Not Compress PDF", message: error.localizedDescription)
            }
        }
    }

    /// Asks where to save a new PDF, then runs `write`. This document's own file is refused.
    @discardableResult
    private func chooseCopyLocation(suffix: String, write: (URL) throws -> Void) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "\(fileURL.deletingPathExtension().lastPathComponent) \(suffix).pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            guard url.resolvingSymlinksInPath() != fileURL.resolvingSymlinksInPath() else {
                throw SkraError.saveFailed(path: url.path, reason: "Choose a name other than the open PDF’s")
            }
            try write(url)
            showTransientStatusBadge("Saved \(url.lastPathComponent)")
            return url
        } catch {
            NSAlert.presentWarning(title: "Could Not Save PDF", message: error.localizedDescription)
            return nil
        }
    }

    // MARK: - Printing

    func printDocument() {
        guard let window, let operation = makePrintOperation() else {
            showTransientStatusBadge("This PDF does not allow printing")
            NSSound.beep()
            return
        }
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    /// Prints a copy, so trimmed margins are printed in full and unsaved edits are included.
    func makePrintOperation(printInfo: NSPrintInfo = .shared) -> NSPrintOperation? {
        commitFieldEditing()
        guard pdfDocument.allowsPrinting, let copy = makeUntrimmedCopy() else { return nil }
        let operation = copy.printOperation(for: printInfo, scalingMode: .pageScaleDownToFit, autoRotate: true)
        operation?.jobTitle = documentTitle
        return operation
    }

    // MARK: - Unsaved Edits & Disk Conflicts

    private enum ChangedFileChoice { case overwrite, saveCopy, cancel }

    var hasUnsavedEdits: Bool {
        hasOtherEdits || formEdits.hasChanges(in: pdfDocument)
    }

    private func markEdited() {
        hasOtherEdits = true
        window?.isDocumentEdited = true
    }

    private func markSaved() {
        hasOtherEdits = false
        formEdits.markSaved(in: pdfDocument)
        window?.isDocumentEdited = false
    }

    private func trackVisibleFormFields() {
        for page in pdfView.visiblePages {
            formEdits.trackPage(at: pdfDocument.index(for: page), in: pdfDocument)
        }
    }

    /// PDFKit only stores typed form text once the field gives up focus.
    private func commitFieldEditing() {
        if isInteractivePDFWidgetFocused() {
            window?.makeFirstResponder(pdfView)
        }
    }

    /// Offers to save unsaved edits. Returns `false` if the window should stay open.
    func confirmClose() -> Bool {
        commitFieldEditing()
        guard hasUnsavedEdits else { return true }
        window?.makeKeyAndOrderFront(nil)

        let alert = NSAlert()
        alert.messageText = "Save changes to “\(fileURL.lastPathComponent)”?"
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don’t Save").hasDestructiveAction = true
        switch NSAlert.present(alert) {
        case .alertFirstButtonReturn: return saveDocument()
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    private func followRenamedFile() {
        var isStale = false
        guard !FileManager.default.fileExists(atPath: fileURL.path),
              let fileBookmark,
              let moved = try? URL(
                  resolvingBookmarkData: fileBookmark,
                  options: [.withoutUI, .withoutMounting],
                  bookmarkDataIsStale: &isStale
              ).standardizedFileURL,
              !moved.pathComponents.contains(".Trash")
        else {
            return
        }
        fileURL = moved
        window?.representedURL = moved
        sidebarModel.fileURL = moved
    }

    private func askAboutChangedFile() -> ChangedFileChoice {
        let isMissing = FileRevision.current(of: fileURL) == nil
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isMissing
            ? "“\(fileURL.lastPathComponent)” is no longer there"
            : "“\(fileURL.lastPathComponent)” was changed by another app"
        alert.informativeText = isMissing
            ? "The file was deleted or its disk is unavailable. Save a copy to keep your changes."
            : "Replacing it will discard the newer version on disk."
        alert.addButton(withTitle: "Save a Copy…")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: isMissing ? "Save Here Anyway" : "Replace").hasDestructiveAction = true
        switch NSAlert.present(alert) {
        case .alertFirstButtonReturn: return .saveCopy
        case .alertThirdButtonReturn: return .overwrite
        default: return .cancel
        }
    }

    private func saveCopy() -> Bool {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "\(fileURL.deletingPathExtension().lastPathComponent) copy.pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        do {
            try SafePDFWriter.writeAtomically(
                document: pdfDocument,
                to: url,
                originalCropBoxes: originalCropBoxes
            )
            markSaved()
            showTransientStatusBadge("Saved a copy as \(url.lastPathComponent)")
            return true
        } catch {
            NSAlert.presentWarning(title: "Could Not Save PDF", message: error.localizedDescription)
            return false
        }
    }

    // MARK: - Scroll Capture & Debounced Persistence

    private func observeScrollAndNavigationNotifications() {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handlePDFPageChanged(_:)),
            name: .PDFViewPageChanged,
            object: pdfView
        )
        center.addObserver(
            self,
            selector: #selector(handlePDFScaleChanged(_:)),
            name: .PDFViewScaleChanged,
            object: pdfView
        )
        center.addObserver(
            self,
            selector: #selector(handlePDFVisiblePagesChanged(_:)),
            name: .PDFViewVisiblePagesChanged,
            object: pdfView
        )
        center.addObserver(
            self,
            selector: #selector(handleMenuDidBeginTracking(_:)),
            name: NSMenu.didBeginTrackingNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleMenuDidEndTracking(_:)),
            name: NSMenu.didEndTrackingNotification,
            object: nil
        )

        center.addObserver(
            self,
            selector: #selector(handleDocumentUnlocked(_:)),
            name: .PDFDocumentDidUnlock,
            object: pdfDocument
        )

        attachScrollClipObserverIfNeeded()
    }

    /// Everything read from the document while it was locked was empty, so load it again.
    @objc private func handleDocumentUnlocked(_ notification: Notification) {
        cachedPageTexts = nil
        pageTextsGeneration &+= 1
        progressIndex.invalidate()
        detectedDarkPageCache.removeAll()
        reloadDocumentMetadata(reloadThumbnailDocument: true)
        if readingState.marginCropEnabled {
            applyMarginCropInMemory(enabled: true)
        }
        hasCompletedInitialRestore = false
        scheduleInitialScrollRestore()
        if searchModel.isVisible {
            scheduleSearch()
        }
    }

    private func makeUnlockedCopy() -> BackgroundDocument? {
        guard pdfDocument.isEncrypted || hasReplacedPages, !pdfDocument.isLocked,
              let copy = pdfDocument.copy() as? PDFDocument
        else {
            return nil
        }
        return BackgroundDocument(document: copy)
    }

    private func attachScrollClipObserverIfNeeded() {
        guard let clipView = pdfView.internalScrollView?.contentView else { return }
        guard observedScrollClipView !== clipView else { return }

        if let previous = observedScrollClipView {
            NotificationCenter.default.removeObserver(
                self,
                name: NSView.boundsDidChangeNotification,
                object: previous
            )
        }

        clipView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScrollBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: clipView
        )
        observedScrollClipView = clipView
    }

    @objc private func handlePDFPageChanged(_ notification: Notification) {
        attachScrollClipObserverIfNeeded()
        updateVisibleSearchHighlights()
        updateProgressSnapshot()
        syncSidebarCurrentPage()
        refreshBookmarkState()
        // Whatever moves the view while restoring applies the theme itself once it is done.
        if !isRestoringState, effectiveTheme == .dark, readingState.darkPageOverride == nil {
            if detectedDarkPageCache[currentPageIndex()] != nil {
                applyCurrentTheme()
            }
            detectDarkPagesNearby()
        }
        pdfView.refreshPhotoOverlay()
        scheduleDebouncedSave()
    }

    @objc private func handlePDFVisiblePagesChanged(_ notification: Notification) {
        updateVisibleSearchHighlights()
        trackVisibleFormFields()
    }

    @objc private func handlePDFScaleChanged(_ notification: Notification) {
        attachScrollClipObserverIfNeeded()
        pdfView.refreshPhotoOverlay()
        scheduleDebouncedSave()
    }

    @objc private func handleScrollBoundsChanged(_ notification: Notification) {
        annotations.hideSelectionBar()
        linkPreview.hide()
        scheduleDebouncedSave()
    }

    private func scheduleDebouncedSave() {
        guard !isRestoringState, !isClosing else { return }
        saveDebounceTask?.cancel()
        saveDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.flushReadingStateSync()
        }
    }

    func flushReadingStateSync() {
        saveDebounceTask?.cancel()
        saveDebounceTask = nil

        if !isRestoringState, !pdfDocument.isLocked, let captured = pdfView.captureTopLeftScrollPosition() {
            readingState.pageIndex = captured.pageIndex
            readingState.pointX = captured.pointX
            readingState.pointY = captured.pointY
            readingState.scaleFactor = captured.scaleFactor
            readingState.autoScales = captured.autoScales
        }

        do {
            if try store.document(fingerprint: fingerprint) == nil {
                let record = DocumentRecord(
                    fingerprint: fingerprint,
                    lastPath: fileURL.path,
                    title: documentTitle,
                    pageCount: pdfDocument.pageCount,
                    lastOpenedAt: Int64(Date().timeIntervalSince1970 * 1000)
                )
                try store.upsertDocument(record)
            }
            try store.saveReadingState(readingState)
        } catch {
            Self.logger.error(
                "Failed to save reading state for \(self.fileURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    // MARK: - Progress & Auto-Hiding Top Bar

    private func currentPageIndex() -> Int {
        if let current = pdfView.currentPage {
            let idx = pdfDocument.index(for: current)
            if idx != NSNotFound && idx >= 0 && idx < pdfDocument.pageCount {
                return idx
            }
        }
        return min(max(0, readingState.pageIndex), pdfDocument.pageCount - 1)
    }

    private func updateProgressSnapshot() {
        let index = currentPageIndex()
        overlayModel.progressSnapshot = progressIndex.snapshot(
            currentPageIndex: index,
            wordsPerMinute: appPreferences.wordsPerMinute,
            countingWords: false
        )
    }

    /// Fills in the "minutes left" estimate. Reading page text is too slow for the main thread.
    private func countWords() {
        wordCountTask?.cancel()
        guard !pdfDocument.isLocked else { return }
        let copy = makeUnlockedCopy()
        let url = fileURL
        wordCountTask = Task { [weak self] in
            let work = Task.detached(priority: .utility) {
                (copy?.document ?? PDFDocument(url: url)).map(ReadingProgressCalculator.wordCounts(in:)) ?? [:]
            }
            let counts = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled else { return }
            self.progressIndex.setWordCounts(counts)
            self.updateProgressSnapshot()
        }
    }

    @objc private func handleMenuDidBeginTracking(_ notification: Notification) {
        if let menu = notification.object as? NSMenu {
            activeTrackedMenus.insert(ObjectIdentifier(menu))
        }
        autoHideTopBarTask?.cancel()
        autoHideTopBarTask = nil
    }

    @objc private func handleMenuDidEndTracking(_ notification: Notification) {
        if let menu = notification.object as? NSMenu {
            activeTrackedMenus.remove(ObjectIdentifier(menu))
        } else {
            activeTrackedMenus.removeAll()
        }
        if activeTrackedMenus.isEmpty && overlayModel.isTopBarVisible && !isCursorInTopHoverZone() {
            scheduleTopBarAutoHide(delaySeconds: 1.5)
        }
    }

    private func isCursorInTopHoverZone() -> Bool {
        guard let window else { return false }
        let mouseInWindow = window.mouseLocationOutsideOfEventStream
        let localPoint = readerContainerView.convert(mouseInWindow, from: nil)
        guard readerContainerView.bounds.contains(localPoint) else { return false }
        return (readerContainerView.bounds.height - localPoint.y) <= Self.topHoverZoneHeight
    }

    private func handleMouseMoved(at pointInContainer: NSPoint) {
        linkPreview.pointerMoved(to: pdfView.convert(pointInContainer, from: readerContainerView))
        let containerHeight = readerContainerView.bounds.height
        guard containerHeight > 0 else { return }
        let distanceFromTop = containerHeight - pointInContainer.y
        if distanceFromTop <= Self.topHoverZoneHeight {
            setTopBarVisible(true)
            autoHideTopBarTask?.cancel()
        } else if overlayModel.isTopBarVisible {
            scheduleTopBarAutoHide(delaySeconds: 1.5)
        }
    }

    private func setTopBarVisible(_ visible: Bool) {
        guard overlayModel.isTopBarVisible != visible else { return }
        overlayModel.isTopBarVisible = visible
        topBarHostingView.isInteractive = visible
        searchBarTopConstraint?.constant = visible ? 54 : 14
    }

    private func scheduleTopBarAutoHide(delaySeconds: Double) {
        autoHideTopBarTask?.cancel()
        guard activeTrackedMenus.isEmpty else { return }
        autoHideTopBarTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delaySeconds * 1000)))
            guard !Task.isCancelled, let self, self.activeTrackedMenus.isEmpty else { return }
            self.setTopBarVisible(false)
        }
    }

    // MARK: - PDFViewDelegate (External Link Security)

    nonisolated func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        MainActor.assumeIsolated {
            self.handleExternalLinkClick(url)
        }
    }

    nonisolated func pdfViewOpenPDF(_ sender: PDFView, forRemoteGoToAction action: PDFActionRemoteGoTo) {
        let url = action.url
        MainActor.assumeIsolated {
            self.handleExternalLinkClick(url)
        }
    }

    private func handleExternalLinkClick(_ url: URL) {
        switch ExternalLinkPolicy.decision(for: url) {
        case .openDirectly:
            NSWorkspace.shared.open(url)
        case .block:
            NSSound.beep()
        case .confirm(let scheme, let displayURL):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Open External Link?"
            alert.informativeText =
                "This PDF wants to open a link using the \"\(scheme):\" handler:\n\n\(displayURL)"
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Open Link")

            let response = NSAlert.present(alert)
            if response == .alertSecondButtonReturn {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        linkPreview.hide()
        shortcutEngine.reset()
        clearPendingPrefixBadgeIfNeeded()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        scheduleTopBarAutoHide(delaySeconds: 1.0)
        pdfView.refreshPhotoOverlay()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        setTopBarVisible(true)
        scheduleTopBarAutoHide(delaySeconds: 2.0)
        pdfView.refreshPhotoOverlay()
    }

    func windowDidResize(_ notification: Notification) {
        pdfView.refreshPhotoOverlay()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        confirmClose()
    }

    func windowWillClose(_ notification: Notification) {
        isClosing = true
        linkPreview.hide()
        autoHideTopBarTask?.cancel()
        autoHideTopBarTask = nil
        searchTask?.cancel()
        searchTask = nil
        marginCropTask?.cancel()
        marginCropTask = nil
        textRecognitionTask?.cancel()
        textRecognitionTask = nil
        statusBadgeTask?.cancel()
        statusBadgeTask = nil
        commandPaletteController.close()

        flushReadingStateSync()
        if !(isFingerprintInUseByOtherController?(fingerprint, self) ?? false) {
            pageImageScanner.clearCache(forDocumentKey: fingerprint)
        }
        onWindowClosed?(self)
    }

    // MARK: - Helpers

    private static func resolveTitle(for document: PDFDocument, url: URL) -> String {
        if let rawTitle = document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String {
            let trimmed = rawTitle
                .replacingOccurrences(of: "\0", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        let stem = url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? url.lastPathComponent : stem
    }

    private static func migratedReadingState(
        from state: ReadingState,
        toFingerprint newFingerprint: String,
        pageCount: Int
    ) -> ReadingState {
        ReadingState(
            fingerprint: newFingerprint,
            pageIndex: min(max(0, state.pageIndex), max(0, pageCount - 1)),
            pointX: state.pointX,
            pointY: state.pointY,
            scaleFactor: state.scaleFactor,
            autoScales: state.autoScales,
            displayMode: state.displayMode,
            firstPageIsCover: state.firstPageIsCover,
            marginCropEnabled: state.marginCropEnabled,
            preservePhotos: state.preservePhotos,
            themeOverride: state.themeOverride,
            darkPageOverride: state.darkPageOverride
        )
    }
}

// MARK: - Container & Hosting Views

@MainActor
private final class HoverTrackingContainerView: NSView {
    var onMouseMoved: ((NSPoint) -> Void)?
    var onMouseExited: (() -> Void)?

    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        onMouseMoved?(localPoint)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExited?()
        super.mouseExited(with: event)
    }
}

private final class DarkPageCheck: @unchecked Sendable {
    let page: PDFPage
    private let document: PDFDocument
    private let done = DispatchGroup()
    private var isDark = false

    init(page: PDFPage, document: PDFDocument, engine: ColorThemeEngine) {
        self.page = page
        self.document = document
        DispatchQueue.global(qos: .userInteractive).async(group: done) { [self] in
            isDark = (try? engine.isDarkPage(self.page)) ?? false
        }
    }

    func wait() -> Bool {
        done.wait()
        return isDark
    }
}
