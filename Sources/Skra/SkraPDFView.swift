import AppKit
import CoreGraphics
import PDFKit
import SkraCore
import SwiftUI

@MainActor
extension NSAlert {
    /// Tests replace this, since ending a real modal session stops their run loop.
    static var present: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }

    static func presentWarning(
        title: String,
        message: String,
        buttonTitle: String = "OK"
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: buttonTitle)
        _ = present(alert)
    }
}

extension RGBAColor {
    var nsColor: NSColor {
        NSColor(
            srgbRed: CGFloat(r),
            green: CGFloat(g),
            blue: CGFloat(b),
            alpha: CGFloat(a)
        )
    }

    var swiftUIColor: Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

extension ColorTheme {
    var displayName: String {
        switch self {
        case .light: return "Light"
        case .dark: return "Dark"
        case .sepia: return "Sepia"
        case .softPaper: return "Soft Paper"
        }
    }
}

extension DisplayMode {
    var displayName: String {
        switch self {
        case .continuous: return "Continuous Scroll"
        case .single: return "Single Page"
        case .book: return "Book Mode"
        }
    }

    var shortLabel: String {
        switch self {
        case .continuous: return "Continuous"
        case .single: return "Single"
        case .book: return "Book"
        }
    }

    var symbolName: String {
        switch self {
        case .continuous: return "rectangle.grid.1x2"
        case .single: return "doc"
        case .book: return "book"
        }
    }
}

@MainActor
struct CapturedScrollPosition {
    let pageIndex: Int
    let pointX: Double
    let pointY: Double
    let scaleFactor: Double
    let autoScales: Bool

    var navigationLocation: NavigationLocation {
        NavigationLocation(pageIndex: pageIndex, pointX: pointX, pointY: pointY)
    }
}

@MainActor
final class SkraPDFView: PDFView {
    var documentKey: String = ""
    var pageImageScanner: PageImageScanner?
    var colorThemeEngine: ColorThemeEngine?
    var onInternalLinkJump: ((NavigationLocation, NavigationLocation) -> Void)?
    var onExternalLinkRequest: ((URL) -> Void)?
    var onFormReset: (() -> Void)?
    var onKeyDown: ((NSEvent) -> Bool)?
    /// Ignores clicks on form fields, for views whose edits would not be saved.
    var isReadOnly = false

    private var activeTheme: ColorTheme = .light
    private var isAlreadyDarkPage: Bool = false
    private var preservePhotos: Bool = true
    private var appliedTheme: ColorTheme?
    private var appliedIsAlreadyDarkPage: Bool?
    private var hasActiveFilters: Bool = false
    private var isManagedNavigation: Bool = false

    private let photoOverlayView = PhotoPreservationOverlayView()
    private weak var observedClipView: NSClipView?
    private weak var filteredScrollView: NSScrollView?

    private var horizontalSwipeAccumulator: CGFloat = 0
    private var didTriggerSwipeInCurrentGesture: Bool = false

    private var isPagedDisplayMode: Bool {
        displayMode == .singlePage || displayMode == .twoUp
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureOverlay()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureOverlay()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func configureOverlay() {
        photoOverlayView.pdfView = self
        photoOverlayView.isHidden = true
        photoOverlayView.wantsLayer = true
        photoOverlayView.layer?.masksToBounds = true

        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handlePDFViewLayoutChange(_:)),
            name: .PDFViewPageChanged,
            object: self
        )
        center.addObserver(
            self,
            selector: #selector(handlePDFViewLayoutChange(_:)),
            name: .PDFViewScaleChanged,
            object: self
        )
        center.addObserver(
            self,
            selector: #selector(handlePDFViewLayoutChange(_:)),
            name: .PDFViewVisiblePagesChanged,
            object: self
        )
        center.addObserver(
            self,
            selector: #selector(handlePDFViewLayoutChange(_:)),
            name: .PDFViewDisplayModeChanged,
            object: self
        )
        center.addObserver(
            self,
            selector: #selector(handlePDFViewLayoutChange(_:)),
            name: .PDFViewDisplayBoxChanged,
            object: self
        )
    }

    var internalScrollView: NSScrollView? {
        Self.findScrollView(in: self)
    }

    private static func findScrollView(in view: NSView) -> NSScrollView? {
        for subview in view.subviews {
            if let scrollView = subview as? NSScrollView {
                return scrollView
            }
            if let nested = findScrollView(in: subview) {
                return nested
            }
        }
        return nil
    }

    override func layout() {
        super.layout()
        if let scrollView = internalScrollView, scrollView !== filteredScrollView {
            reapplyScrollViewFilters()
        }
        ensurePhotoOverlayAttached()
        if photoOverlayView.isActive {
            photoOverlayView.needsDisplay = true
        }
    }

    override func layoutDocumentView() {
        super.layoutDocumentView()
        reapplyScrollViewFilters()
        ensurePhotoOverlayAttached()
        refreshPhotoOverlay()
    }

    func applyDisplayMode(_ mode: DisplayMode, firstPageIsCover: Bool) {
        switch mode {
        case .continuous:
            displayMode = .singlePageContinuous
            displaysAsBook = false
        case .single:
            displayMode = .singlePage
            displaysAsBook = false
        case .book:
            displayMode = .twoUp
            displaysAsBook = firstPageIsCover
        }
        reapplyScrollViewFilters()
        refreshPhotoOverlay()
    }

    func applyTheme(
        _ theme: ColorTheme,
        isAlreadyDarkPage: Bool,
        preservePhotos: Bool
    ) {
        self.activeTheme = theme
        self.isAlreadyDarkPage = isAlreadyDarkPage
        self.preservePhotos = preservePhotos

        reapplyScrollViewFilters()
        syncBackgroundColor()

        let shouldPreserve = (theme == .dark) && !isAlreadyDarkPage && preservePhotos
        photoOverlayView.isActive = shouldPreserve
        photoOverlayView.isHidden = !shouldPreserve
        if shouldPreserve {
            ensurePhotoOverlayAttached()
            photoOverlayView.needsDisplay = true
        }
    }

    private func syncBackgroundColor() {
        guard let engine = colorThemeEngine else { return }
        let palette = engine.palette(for: activeTheme)
        if hasActiveFilters {
            // `PDFView.backgroundColor` paints inside `PDFScrollView`, which carries the
            // Core Image theme filters. Supply pre-filter white/off-white so the filtered
            // gutter lands in the intended palette instead of double-inverting.
            switch activeTheme {
            case .dark:
                backgroundColor = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
            case .sepia, .softPaper:
                backgroundColor = NSColor(srgbRed: 0.95, green: 0.95, blue: 0.96, alpha: 1.0)
            case .light:
                backgroundColor = NSColor(srgbRed: 0.91, green: 0.91, blue: 0.93, alpha: 1.0)
            }
        } else {
            switch activeTheme {
            case .light:
                backgroundColor = NSColor(srgbRed: 0.91, green: 0.91, blue: 0.93, alpha: 1.0)
            case .dark, .sepia, .softPaper:
                backgroundColor = palette.background.nsColor
            }
        }
    }

    func refreshPhotoOverlay() {
        ensurePhotoOverlayAttached()
        let shouldPreserve = (activeTheme == .dark) && !isAlreadyDarkPage && preservePhotos
        photoOverlayView.isActive = shouldPreserve
        photoOverlayView.isHidden = !shouldPreserve
        if shouldPreserve {
            photoOverlayView.needsDisplay = true
        }
    }

    func captureTopLeftScrollPosition() -> CapturedScrollPosition? {
        guard let document else { return nil }
        guard bounds.width > 0, bounds.height > 0 else { return nil }

        let topLeft = isFlipped
            ? CGPoint(x: bounds.minX, y: bounds.minY)
            : CGPoint(x: bounds.minX, y: bounds.maxY)

        guard let page = page(for: topLeft, nearest: true) ?? currentPage else {
            return nil
        }

        let pageIndex = document.index(for: page)
        guard pageIndex != NSNotFound, pageIndex >= 0, pageIndex < document.pageCount else {
            return nil
        }

        let pagePoint = convert(topLeft, to: page)
        let currentScale = Double(scaleFactor)
        guard pagePoint.x.isFinite,
              pagePoint.y.isFinite,
              currentScale.isFinite,
              currentScale > 0
        else {
            return nil
        }

        return CapturedScrollPosition(
            pageIndex: pageIndex,
            pointX: Double(pagePoint.x),
            pointY: Double(pagePoint.y),
            scaleFactor: currentScale,
            autoScales: autoScales
        )
    }

    // MARK: - Managed Navigation & Internal Link Interception

    func performManagedNavigation(_ body: () -> Void) {
        let wasManaged = isManagedNavigation
        isManagedNavigation = true
        defer { isManagedNavigation = wasManaged }
        body()
    }

    override func goToNextPage(_ sender: Any?) {
        performManagedNavigation {
            super.goToNextPage(sender)
        }
    }

    override func goToPreviousPage(_ sender: Any?) {
        performManagedNavigation {
            super.goToPreviousPage(sender)
        }
    }

    override func perform(_ action: PDFAction) {
        if let urlAction = action as? PDFActionURL {
            if let url = urlAction.url {
                onExternalLinkRequest?(url)
            } else {
                NSSound.beep()
            }
            return
        }

        if let remoteAction = action as? PDFActionRemoteGoTo {
            onExternalLinkRequest?(remoteAction.url)
            return
        }

        guard Self.isAllowedSuperAction(action) else {
            NSSound.beep()
            return
        }

        guard !isManagedNavigation, Self.isInternalNavigatingAction(action) else {
            super.perform(action)
            if action is PDFActionResetForm {
                onFormReset?()
            }
            return
        }

        let origin = captureTopLeftScrollPosition()?.navigationLocation
        performManagedNavigation {
            super.perform(action)
        }
        let destination = captureTopLeftScrollPosition()?.navigationLocation
        if let origin, let destination {
            onInternalLinkJump?(origin, destination)
        }
    }

    override func go(to destination: PDFDestination) {
        guard !isManagedNavigation else {
            super.go(to: destination)
            return
        }

        let origin = captureTopLeftScrollPosition()?.navigationLocation
        performManagedNavigation {
            super.go(to: destination)
        }
        let actualDestination = captureTopLeftScrollPosition()?.navigationLocation
        if let origin, let actualDestination {
            onInternalLinkJump?(origin, actualDestination)
        }
    }

    private static func isAllowedSuperAction(_ action: PDFAction) -> Bool {
        action is PDFActionGoTo || action is PDFActionNamed || action is PDFActionResetForm
    }

    private static func isInternalNavigatingAction(_ action: PDFAction) -> Bool {
        if action is PDFActionGoTo {
            return true
        }
        if let named = action as? PDFActionNamed {
            switch named.name {
            case .nextPage, .previousPage, .firstPage, .lastPage:
                return true
            default:
                return false
            }
        }
        return false
    }

    func smoothScrollVertically(byPoints deltaY: CGFloat) {
        guard let scrollView = internalScrollView,
              let documentView = scrollView.documentView
        else {
            return
        }
        let clipView = scrollView.contentView
        let currentOrigin = clipView.bounds.origin
        let docBounds = documentView.bounds
        let clipHeight = clipView.bounds.height

        let signedDelta = documentView.isFlipped ? deltaY : -deltaY
        let minY = docBounds.minY
        let maxY = max(minY, docBounds.maxY - clipHeight)
        let targetY = min(max(currentOrigin.y + signedDelta, minY), maxY)
        let targetOrigin = NSPoint(x: currentOrigin.x, y: targetY)

        guard abs(targetOrigin.y - currentOrigin.y) >= 0.5 else {
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = true
            clipView.animator().setBoundsOrigin(targetOrigin)
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let sv = self.internalScrollView else { return }
                sv.reflectScrolledClipView(sv.contentView)
            }
        }
        scrollView.reflectScrolledClipView(clipView)
    }

    override func mouseDown(with event: NSEvent) {
        if isReadOnly {
            let point = convert(event.locationInWindow, from: nil)
            if let page = page(for: point, nearest: false),
               page.annotation(at: convert(point, to: page))?.type == "Widget"
            {
                return
            }
        }
        super.mouseDown(with: event)
    }

    // MARK: - Keyboard & Trackpad Paged Navigation

    override func keyDown(with event: NSEvent) {
        if onKeyDown?(event) == true {
            return
        }

        let disallowedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        if isPagedDisplayMode && event.modifierFlags.intersection(disallowedModifiers).isEmpty {
            switch event.keyCode {
            case 123: // Left Arrow
                if canGoToPreviousPage {
                    goToPreviousPage(nil)
                }
                return
            case 124: // Right Arrow
                if canGoToNextPage {
                    goToNextPage(nil)
                }
                return
            default:
                break
            }
        }

        super.keyDown(with: event)
    }

    override func swipe(with event: NSEvent) {
        guard isPagedDisplayMode else {
            super.swipe(with: event)
            return
        }

        if event.deltaX > 0 {
            if canGoToPreviousPage {
                goToPreviousPage(nil)
            }
        } else if event.deltaX < 0 {
            if canGoToNextPage {
                goToNextPage(nil)
            }
        } else {
            super.swipe(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard isPagedDisplayMode,
              event.hasPreciseScrollingDeltas,
              event.phase != [] || event.momentumPhase != []
        else {
            super.scrollWheel(with: event)
            return
        }

        let canTurnByHorizontalSwipe: Bool = {
            guard let scrollView = internalScrollView,
                  let docView = scrollView.documentView
            else {
                return true
            }
            let clipWidth = scrollView.contentView.bounds.width
            return docView.bounds.width <= clipWidth + 2.0
        }()

        guard canTurnByHorizontalSwipe else {
            super.scrollWheel(with: event)
            return
        }

        if event.phase == .began || event.phase == .mayBegin {
            horizontalSwipeAccumulator = 0
            didTriggerSwipeInCurrentGesture = false
        }

        if event.momentumPhase != [] {
            if didTriggerSwipeInCurrentGesture {
                if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                    didTriggerSwipeInCurrentGesture = false
                }
                return
            }
            super.scrollWheel(with: event)
            return
        }

        let absX = abs(event.scrollingDeltaX)
        let absY = abs(event.scrollingDeltaY)

        if absX > absY * 1.5 && absX > 0.5 {
            if !didTriggerSwipeInCurrentGesture {
                horizontalSwipeAccumulator += event.scrollingDeltaX
                let threshold: CGFloat = 48.0
                if horizontalSwipeAccumulator <= -threshold {
                    didTriggerSwipeInCurrentGesture = true
                    if canGoToNextPage {
                        goToNextPage(nil)
                    }
                } else if horizontalSwipeAccumulator >= threshold {
                    didTriggerSwipeInCurrentGesture = true
                    if canGoToPreviousPage {
                        goToPreviousPage(nil)
                    }
                }
            }

            if event.phase == .ended || event.phase == .cancelled {
                horizontalSwipeAccumulator = 0
            }
            return
        }

        if event.phase == .ended || event.phase == .cancelled {
            horizontalSwipeAccumulator = 0
            if didTriggerSwipeInCurrentGesture {
                return
            }
        }

        if didTriggerSwipeInCurrentGesture {
            return
        }

        super.scrollWheel(with: event)
    }

    // MARK: - Internal Filter & Overlay Sync

    private func reapplyScrollViewFilters() {
        guard let engine = colorThemeEngine, let scrollView = internalScrollView else { return }
        if filteredScrollView === scrollView,
           appliedTheme == activeTheme,
           appliedIsAlreadyDarkPage == isAlreadyDarkPage
        {
            return
        }
        // Attach Core Image filters to `PDFScrollView` (viewport-sized, native Retina scale,
        // positioned after `PDFClipView`'s zoom transform) rather than `PDFDocumentView`
        // (which stays at 1.0x unzoomed scale and rasterizes blurry when magnified).
        let filters = engine.makeContentFilters(
            for: activeTheme,
            isAlreadyDarkPage: isAlreadyDarkPage
        )
        scrollView.wantsLayer = true
        scrollView.layerUsesCoreImageFilters = !filters.isEmpty
        scrollView.contentFilters = filters
        filteredScrollView = scrollView
        appliedTheme = activeTheme
        appliedIsAlreadyDarkPage = isAlreadyDarkPage
        hasActiveFilters = !filters.isEmpty
        syncBackgroundColor()
    }

    private func ensurePhotoOverlayAttached() {
        guard let scrollView = internalScrollView,
              let parent = scrollView.superview
        else {
            return
        }

        // Keep overlay as a sibling positioned directly above NSScrollView (outside documentView).
        let needsReposition: Bool
        if photoOverlayView.superview !== parent {
            needsReposition = true
        } else if let scrollIndex = parent.subviews.firstIndex(of: scrollView),
                  let overlayIndex = parent.subviews.firstIndex(of: photoOverlayView)
        {
            needsReposition = overlayIndex <= scrollIndex
        } else {
            needsReposition = true
        }

        if needsReposition {
            photoOverlayView.removeFromSuperview()
            parent.addSubview(photoOverlayView, positioned: .above, relativeTo: scrollView)
        }

        let clipView = scrollView.contentView
        let clipFrame = parent.convert(clipView.bounds, from: clipView)
        if photoOverlayView.frame != clipFrame {
            photoOverlayView.frame = clipFrame
        }

        if observedClipView !== clipView {
            if let previous = observedClipView {
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSView.boundsDidChangeNotification,
                    object: previous
                )
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSView.frameDidChangeNotification,
                    object: previous
                )
            }

            clipView.postsBoundsChangedNotifications = true
            clipView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleScrollOrClipChange(_:)),
                name: NSView.boundsDidChangeNotification,
                object: clipView
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleScrollOrClipChange(_:)),
                name: NSView.frameDidChangeNotification,
                object: clipView
            )
            observedClipView = clipView
        }
    }

    @objc private func handleScrollOrClipChange(_ notification: Notification) {
        if let scrollView = internalScrollView, let parent = scrollView.superview {
            let clipFrame = parent.convert(scrollView.contentView.bounds, from: scrollView.contentView)
            if photoOverlayView.frame != clipFrame {
                photoOverlayView.frame = clipFrame
            }
        }
        if photoOverlayView.isActive {
            photoOverlayView.needsDisplay = true
        }
    }

    @objc private func handlePDFViewLayoutChange(_ notification: Notification) {
        ensurePhotoOverlayAttached()
        if photoOverlayView.isActive {
            photoOverlayView.needsDisplay = true
        }
    }
}

@MainActor
private final class PhotoPreservationOverlayView: NSView {
    weak var pdfView: SkraPDFView?
    var isActive: Bool = false

    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isActive,
              let pdfView,
              let document = pdfView.document,
              let scanner = pdfView.pageImageScanner,
              !pdfView.documentKey.isEmpty,
              let cgContext = NSGraphicsContext.current?.cgContext
        else {
            return
        }

        cgContext.interpolationQuality = .high

        for page in pdfView.visiblePages {
            let pageIndex = document.index(for: page)
            guard pageIndex != NSNotFound else { continue }

            let cacheKey = PageCacheKey(
                documentKey: pdfView.documentKey,
                pageIndex: pageIndex
            )
            let pdfImageRects = scanner.photoRects(on: page, cacheKey: cacheKey)
            guard !pdfImageRects.isEmpty else { continue }

            guard let geometry = try? PDFPageRenderer.cropGeometry(for: page) else {
                continue
            }
            let pageViewRect = convert(
                pdfView.convert(geometry.cropBox, from: page),
                from: pdfView
            ).standardized

            guard pageViewRect.width > 0, pageViewRect.height > 0 else {
                continue
            }

            var cutoutRects: [CGRect] = []
            cutoutRects.reserveCapacity(pdfImageRects.count)
            for pdfRect in pdfImageRects {
                let viewRect = pdfView.convert(pdfRect, from: page)
                let overlayRect = convert(viewRect, from: pdfView)
                    .standardized
                    .intersection(pageViewRect)
                let visibleCutout = overlayRect.intersection(dirtyRect)
                if !overlayRect.isNull && !overlayRect.isEmpty
                    && !visibleCutout.isNull && !visibleCutout.isEmpty
                    && visibleCutout.width >= 1.0 && visibleCutout.height >= 1.0
                {
                    cutoutRects.append(overlayRect)
                }
            }
            guard !cutoutRects.isEmpty else { continue }

            PDFPageRenderer.drawCroppedPage(
                page,
                geometry: geometry,
                in: cgContext,
                targetRect: pageViewRect,
                prefillWhite: true,
                clipAndFillRects: cutoutRects
            )
        }
    }
}
