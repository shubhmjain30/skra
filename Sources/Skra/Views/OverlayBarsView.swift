import SkraCore
import SwiftUI

@MainActor
final class OverlayBarModel: ObservableObject {
    @Published var title: String
    @Published var effectiveTheme: ColorTheme
    @Published var themeOverride: ColorTheme?
    @Published var displayMode: DisplayMode
    @Published var firstPageIsCover: Bool
    @Published var marginCropEnabled: Bool
    @Published var preservePhotos: Bool
    @Published var showProgressBar: Bool
    @Published var isTopBarVisible: Bool
    @Published var progressSnapshot: ReadingProgressSnapshot?
    @Published var isSidebarVisible: Bool
    @Published var isCurrentPageBookmarked: Bool
    @Published var canGoBack: Bool
    @Published var canGoForward: Bool
    @Published var statusBadgeText: String?

    let colorThemeEngine: ColorThemeEngine

    var onToggleSidebar: (() -> Void)?
    var onNavigateBack: (() -> Void)?
    var onNavigateForward: (() -> Void)?
    var onOpenSearch: (() -> Void)?
    var onToggleBookmark: (() -> Void)?
    var onOpenCommandPalette: (() -> Void)?
    var onSelectTheme: ((ColorTheme) -> Void)?
    var onClearThemeOverride: (() -> Void)?
    var onSelectDisplayMode: ((DisplayMode) -> Void)?
    var onToggleFirstPageIsCover: (() -> Void)?
    var onToggleMarginCrop: (() -> Void)?
    var onTogglePreservePhotos: (() -> Void)?
    var onToggleFullscreen: (() -> Void)?

    init(
        title: String,
        effectiveTheme: ColorTheme,
        themeOverride: ColorTheme?,
        displayMode: DisplayMode,
        firstPageIsCover: Bool,
        marginCropEnabled: Bool,
        preservePhotos: Bool,
        showProgressBar: Bool,
        isTopBarVisible: Bool = true,
        progressSnapshot: ReadingProgressSnapshot? = nil,
        isSidebarVisible: Bool = false,
        isCurrentPageBookmarked: Bool = false,
        canGoBack: Bool = false,
        canGoForward: Bool = false,
        statusBadgeText: String? = nil,
        colorThemeEngine: ColorThemeEngine
    ) {
        self.title = title
        self.effectiveTheme = effectiveTheme
        self.themeOverride = themeOverride
        self.displayMode = displayMode
        self.firstPageIsCover = firstPageIsCover
        self.marginCropEnabled = marginCropEnabled
        self.preservePhotos = preservePhotos
        self.showProgressBar = showProgressBar
        self.isTopBarVisible = isTopBarVisible
        self.progressSnapshot = progressSnapshot
        self.isSidebarVisible = isSidebarVisible
        self.isCurrentPageBookmarked = isCurrentPageBookmarked
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.statusBadgeText = statusBadgeText
        self.colorThemeEngine = colorThemeEngine
    }
}

struct TopOverlayBarView: View {
    @ObservedObject var model: OverlayBarModel

    var body: some View {
        HStack(spacing: 8) {
            // Sidebar toggle
            Button {
                model.onToggleSidebar?()
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 12, weight: model.isSidebarVisible ? .semibold : .regular))
                    .foregroundStyle(model.isSidebarVisible ? Color.accentColor : Color.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(model.isSidebarVisible ? Color.accentColor.opacity(0.15) : Color.clear)
                    )
            }
            .buttonStyle(.plain)
            .help("Toggle Sidebar (⌥⌘S)")

            // Back / Forward navigation
            HStack(spacing: 2) {
                Button {
                    model.onNavigateBack?()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .disabled(!model.canGoBack)
                .help("Back (⌘[)")

                Button {
                    model.onNavigateForward?()
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .disabled(!model.canGoForward)
                .help("Forward (⌘])")
            }

            Text(model.title)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 220, alignment: .leading)

            Spacer(minLength: 6)

            // Search button
            Button {
                model.onOpenSearch?()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            .help("Find in Document (⌘F)")

            // Bookmark toggle button
            Button {
                model.onToggleBookmark?()
            } label: {
                Image(systemName: model.isCurrentPageBookmarked ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 11.5))
                    .foregroundStyle(model.isCurrentPageBookmarked ? Color.accentColor : Color.primary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            .help(model.isCurrentPageBookmarked ? "Remove Bookmark (⌘D)" : "Bookmark Page (⌘D)")

            // Theme switcher
            Menu {
                ForEach(ColorTheme.allCases, id: \.self) { theme in
                    Button {
                        model.onSelectTheme?(theme)
                    } label: {
                        HStack {
                            Text(theme.displayName)
                            if model.effectiveTheme == theme {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                if model.themeOverride != nil {
                    Divider()
                    Button("Use Default Theme") {
                        model.onClearThemeOverride?()
                    }
                }
                if model.effectiveTheme == .dark {
                    Divider()
                    Button {
                        model.onTogglePreservePhotos?()
                    } label: {
                        HStack {
                            Text("Preserve Photos")
                            if model.preservePhotos {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(model.colorThemeEngine.palette(for: model.effectiveTheme).background.swiftUIColor)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.primary.opacity(0.35), lineWidth: 1)
                        )
                        .frame(width: 11, height: 11)
                    Text(model.effectiveTheme.displayName)
                        .font(.system(size: 11.5, weight: .medium))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Color Theme")

            // Layout picker
            Menu {
                ForEach(DisplayMode.allCases, id: \.self) { mode in
                    Button {
                        model.onSelectDisplayMode?(mode)
                    } label: {
                        HStack {
                            Label(mode.displayName, systemImage: mode.symbolName)
                            if model.displayMode == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                if model.displayMode == .book {
                    Divider()
                    Button {
                        model.onToggleFirstPageIsCover?()
                    } label: {
                        HStack {
                            Text("First Page Is Cover")
                            if model.firstPageIsCover {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: model.displayMode.symbolName)
                        .font(.system(size: 11.5))
                    Text(model.displayMode.shortLabel)
                        .font(.system(size: 11.5, weight: .medium))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Reading Layout")

            // Margin crop toggle
            Button {
                model.onToggleMarginCrop?()
            } label: {
                Image(systemName: "crop")
                    .font(.system(size: 12, weight: model.marginCropEnabled ? .semibold : .regular))
                    .foregroundStyle(model.marginCropEnabled ? Color.accentColor : Color.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(model.marginCropEnabled ? Color.accentColor.opacity(0.15) : Color.clear)
                    )
            }
            .buttonStyle(.plain)
            .help(model.marginCropEnabled ? "Restore Original Margins" : "Trim White Margins")

            // Page counter (click opens Go-to-Page / Command Palette)
            if let snapshot = model.progressSnapshot {
                Button {
                    model.onOpenCommandPalette?()
                } label: {
                    Text("\(snapshot.currentPageNumber) / \(snapshot.totalPages)")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.plain)
                .help("Go to Page / Command Palette (⌘K)")
            }

            // Fullscreen toggle
            Button {
                model.onToggleFullscreen?()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11))
                    .padding(4)
            }
            .buttonStyle(.plain)
            .help("Toggle Distraction-Free Fullscreen")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.14), radius: 8, y: 2)
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .opacity(model.isTopBarVisible ? 1.0 : 0.0)
        .offset(y: model.isTopBarVisible ? 0 : -12)
        .animation(.easeInOut(duration: 0.18), value: model.isTopBarVisible)
        .allowsHitTesting(model.isTopBarVisible)
    }
}

struct BottomProgressBarView: View {
    @ObservedObject var model: OverlayBarModel

    var body: some View {
        VStack(spacing: 6) {
            if let badge = model.statusBadgeText, !badge.isEmpty {
                HStack {
                    Spacer()
                    Text(badge)
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                        )
                        .shadow(color: Color.black.opacity(0.14), radius: 6, y: 2)
                        .padding(.trailing, 14)
                        .padding(.bottom, model.showProgressBar ? 2 : 10)
                }
                .transition(.opacity)
            }

            if model.showProgressBar, let snapshot = model.progressSnapshot {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        if let chapter = snapshot.chapterTitle, !chapter.isEmpty {
                            Text(chapter)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundStyle(.secondary)
                            Text("·")
                                .foregroundStyle(.tertiary)
                        }

                        Text("Page \(snapshot.currentPageNumber) of \(snapshot.totalPages)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)

                        if let minutes = snapshot.estimatedMinutesRemaining {
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text(minutes == 0 ? "Finished" : "~\(minutes) min left")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 0)

                        Text("\(Int((snapshot.progressFraction * 100.0).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 10.5, weight: .regular))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(.ultraThinMaterial)

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle()
                                .fill(Color.primary.opacity(0.08))
                            Rectangle()
                                .fill(Color.accentColor.opacity(0.85))
                                .frame(
                                    width: max(
                                        0,
                                        geo.size.width * CGFloat(min(1.0, max(0.0, snapshot.progressFraction)))
                                    )
                                )
                        }
                    }
                    .frame(height: 2.5)
                }
            }
        }
        .animation(.easeInOut(duration: 0.15), value: model.statusBadgeText)
        .allowsHitTesting(false)
    }
}
