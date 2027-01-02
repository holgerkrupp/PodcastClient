import SwiftUI
import SwiftData
import ESADesignKit
import os
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum PlayerLayoutMode: Equatable {
    case compact
    case compactFull
    case expandedHorizontal
    case expandedVertical
}

enum PlayerLayoutPolicy {
    static let horizontalArrangementMinimumWidth: CGFloat = 820
    static let verticalArrangementMinimumHeight: CGFloat = 700

    /// - Parameter isPhone: iPhones keep the cover-hero player (AGENTS.md
    ///   player requirements). Only the open iPhone Duo, for which the host
    ///   requests the expanded layout, uses both halves of its display.
    static func mode(
        fullSize: Bool,
        size: CGSize,
        horizontalSizeClass: UserInterfaceSizeClass?,
        requestedExpandedLayout: Bool?,
        isPhone: Bool
    ) -> PlayerLayoutMode {
        guard fullSize else { return .compact }
        if isPhone {
            guard requestedExpandedLayout == true else { return .compactFull }
            return size.width >= size.height ? .expandedHorizontal : .expandedVertical
        }

        let isExpanded = requestedExpandedLayout
            ?? (horizontalSizeClass == .regular
                || (horizontalSizeClass == nil && size.width >= horizontalArrangementMinimumWidth))
        guard isExpanded else { return .compactFull }

        if size.width >= horizontalArrangementMinimumWidth, size.width >= size.height * 0.95 {
            return .expandedHorizontal
        }
        // Small iPad windows have no room for fixed controls next to or above
        // the content, so they get the scrolling iPhone player.
        let fitsVerticalArrangement = size.width >= AdaptiveAppLayout.sidebarMinimumWidth
            && size.height >= verticalArrangementMinimumHeight
        return fitsVerticalArrangement ? .expandedVertical : .compactFull
    }
}

extension EnvironmentValues {
    /// True for the pane beside or below fixed player controls on iPad and
    /// Mac, where transcript and chapters are laid out as a page to read.
#if os(macOS)
    @Entry var isReadingPane = true
#else
    @Entry var isReadingPane = false
#endif
}

private struct DisplayFold {
    /// Empty across the fold while the display is flat.
    let frame: CGRect
    /// The display is partly folded.
    let isActive: Bool
}

private extension GeometryProxy {
    /// Where the display of an iPhone Duo folds, in this view's coordinates.
    var displayFold: DisplayFold? {
#if os(iOS)
        if #available(iOS 27.1, *),
           let region = reservedRegions(kind: .division, options: .includeInactive).first {
            return DisplayFold(frame: region.frame, isActive: region.isActive)
        }
#endif
        return nil
    }
}

struct PlayerView: View {
    @Bindable private var player = Player.shared
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @SceneStorage("player.contentTab") private var contentTabRawValue = PlayerContentTab.shownotes.rawValue
    @State private var contentAvailability: PlayerContentAvailability?
    @State private var isTransportPinned = false
    @State private var showTranscriptSheet = false
    /// The scrolled cover hero has grown to about the player's height.
    @State private var isHeroGrown = false
    @State private var expandedControlsHeight: CGFloat = 0
    /// The player's size without the keyboard: typing must neither switch the
    /// arrangement nor push the transport out of sight.
    @State private var sizeWithoutKeyboard: CGSize?
    /// iPhone Duo vertical bar (closed display, inner landscape). While it is
    /// present the pinned transport moves into that strip (HIG, Vertical
    /// controls); elsewhere it pins horizontally to the top.
    @State private var verticalBar = VerticalBarPlacement.none

    let fullSize: Bool
    /// Set by the iOS presentation host because a sheet's local size class can
    /// differ from the scene that presented it.
    var usesExpandedLayout: Bool? = nil
    var onDismiss: (() -> Void)? = nil

    private var contentTab: PlayerContentTab {
        // In the scrolling iPhone player the transcript opens as a sheet and is
        // never an inline tab; a value stored by another layout falls back to
        // show notes.
        let tab = PlayerContentTab(rawValue: contentTabRawValue) ?? .shownotes
        return tab == .transcript ? .shownotes : tab
    }

    private var contentTabSelection: Binding<PlayerContentTab> {
        Binding(
            get: { contentTab },
            set: { newValue in
                if newValue == .transcript {
                    PlayerOpeningPerformance.beginInteraction(.fullTranscript)
                    showTranscriptSheet = true
                    return
                }
                guard newValue != contentTab else { return }
                PlayerOpeningPerformance.beginInteraction(.contentTab)
                contentTabRawValue = newValue.rawValue
            }
        )
    }

    /// iPad and Mac show the transcript inline: their content pane does not sit
    /// inside another scroll view.
    private var expandedContentTabSelection: Binding<PlayerContentTab> {
        Binding(
            get: { PlayerContentTab(rawValue: contentTabRawValue) ?? .shownotes },
            set: { newValue in
                guard newValue.rawValue != contentTabRawValue else { return }
                PlayerOpeningPerformance.beginInteraction(.contentTab)
                contentTabRawValue = newValue.rawValue
            }
        )
    }

    private var currentArtworkSource: ESAImageSource {
        guard let image = player.currentArtworkImage else { return .url(nil) }
#if os(macOS)
        // Player keeps its decoded artwork as UIImage on every platform. The
        // design kit uses NSImage on macOS, so bridge the same pixels without
        // changing which chapter/episode image the player selected.
        if let cgImage = image.cgImage {
            return .platformImage(NSImage(
                cgImage: cgImage,
                size: NSSize(width: image.size.width, height: image.size.height)
            ))
        }
        if let data = image.pngData(), let nsImage = NSImage(data: data) {
            return .platformImage(nsImage)
        }
        return .url(nil)
#else
        return .platformImage(image)
#endif
    }

    var body: some View {
        if let episode = player.currentEpisode {
            // No root-level `episode.refresh` read: reference changes reach the
            // availability snapshot below and the shownotes/chapter tab views
            // through their own revisions, never the whole player (#520).
            GeometryReader { geometry in
#if os(macOS)
                macPlayer(episode: episode, in: geometry.size)
#elseif os(visionOS)
                visionPlayer(episode: episode, in: geometry.size)
#else
                let layoutSize = sizeWithoutKeyboard ?? geometry.size
                Group {
                    switch PlayerLayoutPolicy.mode(
                        fullSize: fullSize,
                        size: layoutSize,
                        horizontalSizeClass: horizontalSizeClass,
                        requestedExpandedLayout: usesExpandedLayout,
                        isPhone: PlatformSupport.isPhone
                    ) {
                    case .compact:
                        compactPlayer(episode: episode)
                    case .compactFull:
                        compactFullPlayer(episode: episode, in: geometry.size)
                    case .expandedHorizontal:
                        expandedPlayer(
                            episode: episode,
                            in: geometry,
                            showsArtwork: geometry.size.height > max(layoutSize.height - 100, 440),
                            arrangement: .horizontal
                        )
                    case .expandedVertical:
                        expandedPlayer(
                            episode: episode,
                            in: geometry,
                            showsArtwork: geometry.size.height > layoutSize.height - 100,
                            arrangement: .vertical
                        )
                    }
                }
#endif
            }
            .background {
                Color.clear
                    .onGeometryChange(for: CGSize.self) { proxy in
                        proxy.size
                    } action: { size in
                        sizeWithoutKeyboard = size
                    }
                    .ignoresSafeArea(.keyboard)
            }
            .sheet(isPresented: $showTranscriptSheet) {
                NavigationStack {
                    TranscriptPane(
                        episode: episode,
                        availability: contentAvailability,
                        startFollowingPlayback: true
                    )
                    .navigationTitle("Captions & Transcript")
                    .platformInlineNavigationTitle()
                    .platformSheetDoneButton()
                }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .onAppear { PlayerOpeningPerformance.interactionVisible(.fullTranscript) }
            }
#if os(iOS)
            .esaResolveTheme(image: currentArtworkSource)
#endif
#if SCREENSHOT_MODE
            .screenshotReady(.player, when: player.currentArtworkImage != nil)
            .onAppear {
                if let screen = ScreenshotSession.shared.request?.scenario {
                    contentTabRawValue = screen.playerTab
#if os(iOS)
                    showTranscriptSheet = screen.playerTab == PlayerContentTab.transcript.rawValue
                        && (PlatformSupport.isPhone ? usesExpandedLayout != true : horizontalSizeClass != .regular)
#endif
                }
            }
#endif
            .onAppear {
                PlayerOpeningPerformance.noteInteraction()
                PlayerOpeningPerformance.firstMeaningfulFrame(artworkReady: player.currentArtworkImage != nil)
            }
#if os(iOS)
            .background {
                // The blurred cover is larger than the player. Clipped, or it covers
                // the list next to the player panel on an open iPhone Duo.
                Color.clear
                    .overlay { ESADesignKit.ESAFullBackground(image: currentArtworkSource) }
                    .clipped()
                    .ignoresSafeArea()
            }
#endif
            .onChange(of: episode.url) { _, _ in
                // The scroll position stays, so the transport stays pinned too.
                contentAvailability = nil
            }
            .task(id: episode.url) {
                await refreshContentAvailability(for: episode)
                await fetchAdvertisedTranscriptIfNeeded(for: episode)
            }
            .onReceive(
                NotificationCenter.default.publisher(for: .episodeReferencesDidChange)
                    .receive(on: DispatchQueue.main)
            ) { notification in
                guard notificationMatchesEpisode(notification, episode: episode) else { return }
                Task { @MainActor in
                    await refreshContentAvailability(for: episode, forceRefresh: true)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .playerChapterDataDidChange)) { _ in
                Task { @MainActor in
                    await refreshContentAvailability(for: episode, forceRefresh: true)
                }
            }
        } else {
            PlayerEmptyView()
        }
    }

#if os(macOS)
    /// The Mac's player window: artwork and controls in a column of their own,
    /// and a plain reading surface beside it. The tabs are in the toolbar.
    private func macPlayer(episode: Episode, in size: CGSize) -> some View {
        let columnWidth = min(380, max(300, size.width * 0.36))
        return HStack(spacing: 0) {
            PlayerControlColumn(
                episode: episode,
                contentAvailability: contentAvailability,
                artworkSide: min(columnWidth - 56, max(140, size.height * 0.44))
            )
            .frame(width: columnWidth)

            Divider()
                .ignoresSafeArea()

            expandedTabContent(episode: episode)
        }
        .toolbar(removing: .title)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Player content", selection: expandedContentTabSelection) {
                    ForEach(PlayerContentTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Player content")
            }
            ToolbarItem(placement: .primaryAction) {
                PlayerMoreActionsMenu(episode: episode)
            }
        }
#if SCREENSHOT_MODE
        .onAppear { ScreenshotSession.shared.hasScrolled = true }
#endif
    }
#endif

#if os(visionOS)
    /// The Vision Pro player window, on the system's glass. Artwork and
    /// controls stay in view while transcript, chapters or notes are read
    /// beside them. A narrow window is a small player without the reading pane.
    private func visionPlayer(episode: Episode, in size: CGSize) -> some View {
        let showsReadingPane = size.width >= 760
        let columnWidth = showsReadingPane ? min(420, size.width * 0.36) : size.width
        return HStack(spacing: 0) {
            PlayerControlColumn(
                episode: episode,
                contentAvailability: contentAvailability,
                artworkSide: min(columnWidth - 56, max(140, size.height * 0.42))
            )
            .frame(width: columnWidth)

            if showsReadingPane {
                Divider()

                playerContentPane(episode: episode)
            }
        }
    }
#endif

    private enum ExpandedArrangement {
        case horizontal
        case vertical
    }

    /// iPad and the open iPhone Duo: the controls never scroll with the
    /// content. Side by side in a wide window, above the content in a tall one.
    /// On iPhone Duo the two parts meet at the fold.
    @ViewBuilder
    private func expandedPlayer(
        episode: Episode,
        in geometry: GeometryProxy,
        showsArtwork: Bool,
        arrangement: ExpandedArrangement
    ) -> some View {
        let size = geometry.size
        let fold = geometry.displayFold
        Group {
            switch arrangement {
            case .horizontal:
                // While the display rotates, the fold can still be the old one.
                let sideFold = fold.flatMap { $0.frame.height > $0.frame.width ? $0.frame : nil }
                let columnWidth = sideFold?.minX ?? size.width * 0.42
                HStack(spacing: sideFold?.width ?? 0) {
                    expandedControlsColumn(
                        episode: episode,
                        showsArtwork: showsArtwork,
                        mediaHeight: min(columnWidth - 64, size.height * (sideFold == nil ? 0.42 : 0.46)),
                        availableHeight: size.height
                    )
                    .padding(.horizontal, 24)
                    .frame(width: columnWidth, height: size.height)

                    if let edge = verticalBar.edge {
                        playerContentPane(episode: episode, showsMoreActions: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .overlay { verticalBarActions(episode: episode, edge: edge) }
                    } else {
                        playerContentPane(episode: episode, onDismiss: onDismiss)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            case .vertical:
                // A flat display needs no gap. Partly folded, each part stays
                // on its own half.
                let bend = fold.flatMap { $0.isActive && $0.frame.width > $0.frame.height ? $0.frame : nil }
                VStack(spacing: bend?.height ?? 0) {
                    // As tall as the controls, so none of them is cut off. Only
                    // very large text or a short window makes them scroll.
                    expandedControlsColumn(
                        episode: episode,
                        showsArtwork: showsArtwork,
                        mediaHeight: bend.map { max(80, $0.minY - 300) }
                            ?? min(size.width * 0.33, size.height * 0.24),
                        availableHeight: bend?.minY ?? size.height * 0.7
                    )
                    .padding(.horizontal, 24)
                    .frame(height: bend?.minY ?? min(expandedControlsHeight, size.height * 0.7))
                    .overlay(alignment: .topTrailing) {
                        if showsArtwork, let onDismiss {
                            closeButton(action: onDismiss)
                                .padding()
                        }
                    }

                    if bend == nil {
                        Divider()
                    }

                    // Without the artwork the corner belongs to the settings button.
                    playerContentPane(episode: episode, onDismiss: showsArtwork ? nil : onDismiss)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        // One continuous surface over the blurred artwork behind both parts.
        .background(.regularMaterial, ignoresSafeAreaEdges: .all)
#if os(iOS)
        .background {
            VerticalBarProbe(placement: $verticalBar)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
#endif
    }

    /// Close and More in the vertical bar strip of the open iPhone Duo, below
    /// the status items. The strip lies outside the safe area.
    private func verticalBarActions(episode: Episode, edge: VerticalBarPlacement.Edge) -> some View {
        GeometryReader { proxy in
            let barWidth = edge == .trailing ? proxy.safeAreaInsets.trailing : proxy.safeAreaInsets.leading
            let windowTop = proxy.frame(in: .global).minY
            VStack(spacing: 16) {
                if let onDismiss {
                    closeButton(action: onDismiss)
                }
                PlayerMoreActionsMenu(episode: episode, isIconOnly: true)
                    .buttonStyle(.glass(.clear))
            }
            .frame(width: max(barWidth, 64))
            .padding(.top, max(VerticalBarPlacement.reservedStatusHeight - windowTop, 0))
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: edge == .trailing ? .topTrailing : .topLeading
            )
            .offset(x: edge == .trailing ? barWidth : -barWidth)
        }
    }

    private func closeButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label("Close player", systemImage: "xmark")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.glass(.clear))
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel("Close player")
    }

    private func expandedControlsColumn(
        episode: Episode,
        showsArtwork: Bool,
        mediaHeight: CGFloat,
        availableHeight: CGFloat
    ) -> some View {
        let fits = expandedControlsHeight <= availableHeight
        return ScrollView {
            PlayerControllView(
                mediaHeight: max(0, mediaHeight),
                showsMedia: showsArtwork,
                showsInlineTranscript: false,
                contentAvailability: contentAvailability
            )
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                expandedControlsHeight = height
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Playback controls for \(episode.title)")
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .simultaneousGesture(
            DragGesture(minimumDistance: 30).onEnded { drag in
                // Like pulling down the iPhone player. Off while the column scrolls.
                guard fits, drag.translation.height > 120,
                      drag.translation.height > abs(drag.translation.width) * 2 else { return }
                onDismiss?()
            }
        )
    }

    private func playerContentPane(
        episode: Episode,
        showsMoreActions: Bool = true,
        onDismiss: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Player content", selection: expandedContentTabSelection) {
                    ForEach(PlayerContentTab.allCases) { tab in
                        Text(tab.title)
                            .tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Player content")

                if showsMoreActions {
                    PlayerMoreActionsMenu(episode: episode)
                }

                if let onDismiss {
                    closeButton(action: onDismiss)
                }
            }
            .padding()

            expandedTabContent(episode: episode)
        }
#if SCREENSHOT_MODE
        // This layout shows the tabs without scrolling.
        .onAppear { ScreenshotSession.shared.hasScrolled = true }
#endif
    }

    private func expandedTabContent(episode: Episode) -> some View {
        Group {
            switch expandedContentTabSelection.wrappedValue {
            case .shownotes:
                ScrollView {
                    PlayerShownotesView(episode: episode)
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            case .transcript:
                TranscriptPane(
                    episode: episode,
                    availability: contentAvailability,
                    startFollowingPlayback: true
                )
                .environment(\.transcriptShowsInlineMatchButtons, true)
            case .chapters:
                PlayerChaptersTabContent(episode: episode)
            case .episodes:
                ScrollView {
                    PlayerMoreEpisodesView(episode: episode)
                        .padding()
                }
            }
        }
        .id(expandedContentTabSelection.wrappedValue)
        .environment(\.isReadingPane, true)
        .onAppear { PlayerOpeningPerformance.interactionVisible(.contentTab) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func compactFullPlayer(episode: Episode, in size: CGSize) -> some View {
        let usesArtworkHero = !player.currentPlaybackIsVideo && colorSchemeContrast != .increased
        // How far to scroll until the cover fills the player's height.
        let artworkSize = player.currentArtworkImage?.size ?? CGSize(width: 1, height: 1)
        let heroGrowth = max(1, size.height - size.width * artworkSize.height / max(1, artworkSize.width))

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                PlayerControllView(
                    showPrimaryTransportControls: false,
                    mediaHeight: min(max(0, size.width - 32), size.height * 0.72),
                    showsMedia: !usesArtworkHero,
                    showsTranscriptOverHero: usesArtworkHero,
                    showsPlaybackUtilities: false,
                    contentAvailability: contentAvailability
                )
                    .frame(maxWidth: .infinity, alignment: .top)

                transportControls
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.frame(in: .named("playerViewport")).minY
                    } action: { _, headerY in
                        isTransportPinned = headerY <= 0
                    }
                    .opacity(isTransportPinned ? 0 : 1)
                    .allowsHitTesting(!isTransportPinned)

                PlayerPlaybackUtilitiesRow()
                    .padding(.horizontal)
                    .padding(.bottom, 12)

#if SCREENSHOT_MODE
                Color.clear.frame(height: 0).id(ScreenshotSession.scrollTargetID)
#endif
                compactPlayerContent(episode: episode)

            }
            .fullPageScreenshotSupport()
            .safeAreaPadding(.horizontal)
            .safeAreaPadding(.bottom)
            .safeAreaPadding(.top, usesArtworkHero ? 0 : nil)
        }
        .coordinateSpace(name: "playerViewport")
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > heroGrowth * 0.7
        } action: { _, isGrown in
            isHeroGrown = isGrown
        }
        .coverHero(
            image: currentArtworkSource,
            enabled: usesArtworkHero,
            placeholderAspectRatio: 1.0
        )
        .overlay(alignment: .top) {
            if isTransportPinned, verticalBar.edge == nil {
                transportControls
                    .safeAreaPadding(.horizontal)
            }
        }
        .overlay(alignment: .topTrailing) {
            // The pinned transport owns the top edge, so the close button
            // steps aside while it is pinned and returns when scrolled back up.
            // Reserving room for it instead shifted and squeezed the row until
            // the clip and bookmark buttons overlapped the skip buttons.
            if let onDismiss, !isTransportPinned {
                closeButton(action: onDismiss)
                    .padding()
            }
        }
        // A square cover should fit within a short landscape iPhone viewport. A
        // short iPad window keeps enough width for the controls instead. Taller
        // than wide on iPhone, the player fills its width without side gaps.
        .frame(width: PlatformSupport.isPhone && size.height > size.width
            ? size.width
            : min(size.width, max(size.height * 0.55, PlatformSupport.isPhone ? 0 : 375)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if usesArtworkHero, let edge = verticalBar.edge {
                verticalBarFrost(edge: edge)
            }
        }
        .overlay {
            if isTransportPinned, let edge = verticalBar.edge {
                verticalTransportColumn(edge: edge)
            }
        }
#if os(iOS)
        .background {
            VerticalBarProbe(placement: $verticalBar)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
#endif
        .scrollIndicators(.automatic)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback controls and shownotes for \(episode.title)")
#if SCREENSHOT_MODE
        .modifier(ScreenshotScroll(screens: [.playerChapters, .playerTranscript], anchor: UnitPoint(x: 0.5, y: 0.28)))
#endif
    }

    /// Continues the player's frosted sheet under the vertical bar, which lies
    /// outside the safe area, so no edge shows between the two.
    private func verticalBarFrost(edge: VerticalBarPlacement.Edge) -> some View {
        GeometryReader { proxy in
            let barWidth = edge == .trailing ? proxy.safeAreaInsets.trailing : proxy.safeAreaInsets.leading
            let heroHeight = proxy.size.height + proxy.safeAreaInsets.top
            Rectangle()
                .fill(.ultraThinMaterial)
                .background {
                    // The grown hero, mirrored at the player's edge like the
                    // system's background extension, so both sides match there.
                    if let artwork = player.currentArtworkImage {
                        Image(uiImage: artwork)
                            .resizable()
                            .scaledToFill()
                            .frame(height: heroHeight)
                            .fixedSize(horizontal: true, vertical: false)
                            .scaleEffect(x: -1)
                            .offset(x: (proxy.size.width - barWidth) / (edge == .trailing ? 2 : -2))
                            .frame(maxHeight: .infinity, alignment: .top)
                            .opacity(isHeroGrown ? 1 : 0)
                            .animation(.smooth, value: isHeroGrown)
                    }
                }
                .frame(width: barWidth)
                .clipped()
                .frame(maxWidth: .infinity, alignment: edge == .trailing ? .trailing : .leading)
                .offset(x: edge == .trailing ? barWidth : -barWidth)
                .ignoresSafeArea(edges: .vertical)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The pinned transport as a column in the vertical bar strip, below the
    /// status items and centred in the rest of the bar, within thumb reach.
    /// The strip lies outside the safe area, so the column is offset past the
    /// content's edge by the bar's inset and never covers content.
    private func verticalTransportColumn(edge: VerticalBarPlacement.Edge) -> some View {
        GeometryReader { proxy in
            let barWidth = edge == .trailing ? proxy.safeAreaInsets.trailing : proxy.safeAreaInsets.leading
            // The status items sit at the top of the window; this view may start lower.
            let windowTop = proxy.frame(in: .global).minY
            let reservedTop = max(VerticalBarPlacement.reservedStatusHeight - windowTop, 0)
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                PlayerPrimaryTransportControlsView(includeBookmark: true, axis: .vertical)
                    .platformPrimaryTint()
                Spacer(minLength: 0)
            }
            .frame(width: max(barWidth, 64))
            .padding(.top, reservedTop)
            .padding(.bottom, proxy.safeAreaInsets.bottom)
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: edge == .trailing ? .trailing : .leading
            )
            .offset(x: edge == .trailing ? barWidth : -barWidth)
        }
        .transition(.opacity)
    }

    private var transportControls: some View {
        PlayerPrimaryTransportControlsView(includeBookmark: true)
            .platformPrimaryTint()
            .padding(.horizontal)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .onAppear {
                PlayerOpeningPerformance.controlsResponsive()
            }
    }

    private func compactPlayerContent(episode: Episode) -> some View {
        VStack(alignment: .leading) {
            HStack(spacing: 12) {
                Picker("Player content", selection: contentTabSelection) {
                    ForEach(PlayerContentTab.allCases) { tab in
                        Text(tab.title)
                            .tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Player content")
            }

            Divider()

            VStack(alignment: .leading) {
                switch contentTab {
                case .shownotes:
                    HStack {
                        Text("Show Notes")
                            .font(.headline)
                        Spacer()
                        PlayerMoreActionsMenu(episode: episode)
                    }
                    .padding(.bottom, 8)

                    PlayerShownotesView(episode: episode)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .transcript:
                    EmptyView()
                case .chapters:
                    PlayerChaptersTabContent(episode: episode)
                case .episodes:
                    PlayerMoreEpisodesView(episode: episode, rowOutset: 20)
                }
            }
            .id(contentTab)
            .onAppear { PlayerOpeningPerformance.interactionVisible(.contentTab) }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func compactPlayer(episode: Episode) -> some View {
        VStack(spacing: 0) {
            PlayerControllView(
                contentAvailability: contentAvailability
            )
                .padding()
#if DEBUG
            NavigationLink(destination: EpisodeDebugMetadataView(episode: episode)) {
                Image(systemName: "ladybug")
                    .imageScale(.small)
                    .foregroundStyle(.blue)
            }
            .buttonStyle(.plain)
            .tint(.blue)
            .accessibilityLabel("Episode debug metadata")
#endif
        }
    }

    /// Episodes whose advertised transcript was already requested this launch,
    /// so a missing or broken file is not fetched on every player open.
    @MainActor private static var advertisedTranscriptRequests: Set<URL> = []

    /// A streamed episode gets its publisher transcript here; downloads still
    /// fetch it after the audio file arrives.
    @MainActor
    private func fetchAdvertisedTranscriptIfNeeded(for episode: Episode) async {
        guard let episodeURL = episode.url,
              let availability = contentAvailability,
              availability.episodeURL == episodeURL,
              availability.hasTranscript == false,
              Self.advertisedTranscriptRequests.insert(episodeURL).inserted else { return }
        let container = modelContext.container
        let fetched = await Task.detached(priority: .utility) {
            let actor = await EpisodeActor.makeOffMain(modelContainer: container)
            return await actor.fetchAdvertisedTranscriptIfNeeded(episodeURL: episodeURL)
        }.value
        guard fetched, !Task.isCancelled, player.currentEpisode?.url == episodeURL else { return }
        await refreshContentAvailability(for: episode, forceRefresh: true)
    }

    @MainActor
    private func refreshContentAvailability(for episode: Episode, forceRefresh: Bool = false) async {
        guard let episodeURL = episode.url else { return }
        if contentAvailability?.episodeURL != episodeURL {
            contentAvailability = nil
        }
        let container = modelContext.container
        let worker = await ModelActorBootstrap.makeOffMain(label: "PlayerContentAvailability") {
            PlayerContentAvailabilityModelActor(modelContainer: container)
        }
        if forceRefresh {
            await worker.invalidate(episodeURL: episodeURL)
        }
        let snapshot = await worker.availability(for: episodeURL)
        guard Task.isCancelled == false, player.currentEpisode?.url == episodeURL else { return }
        // Re-queries after unrelated reference notifications usually return the
        // same value; don't invalidate the player for them.
        if contentAvailability != snapshot {
            contentAvailability = snapshot
        }
    }

    private func notificationMatchesEpisode(_ notification: Notification, episode: Episode) -> Bool {
        PlayerReferenceNotificationPolicy.matches(
            changedURL: notification.userInfo?[EpisodeReferenceNotificationKey.episodeURL] as? URL,
            episodeURL: episode.url
        )
    }

}

struct PlayerContentAvailability: Sendable, Equatable {
    let episodeURL: URL
    let hasTranscript: Bool
    let hasChapterSelectionUI: Bool
    let hasUsableChapters: Bool
    /// A saved live-caption session exists. Read by the background query so
    /// the player never inspects `liveTranscriptData` while rendering.
    var hasSavedLiveTranscript: Bool = false
}


enum PlayerChapterRowPolicy {
    /// The player's chapter array is already selected/deduplicated for playback.
    /// Inspect only its count and first start; never fetch SwiftData relationships
    /// while the player is opening.
    static func hasSelectablePlaybackChapters(
        for episodeURL: URL?,
        activeEpisodeURL: URL?,
        chapterCount: Int?,
        firstStart: Double?
    ) -> Bool {
        guard let episodeURL, episodeURL == activeEpisodeURL else { return false }
        return (chapterCount ?? 0) > 1
            || (chapterCount == 1 && (firstStart ?? 0) > 0.5)
    }

    /// Chapter controls appear for a matching prepared snapshot or for the
    /// chapters the player already loaded for playback. A missing snapshot
    /// never falls back to a relationship fault during body evaluation.
    static func hasChapterSelectionUI(
        availability: PlayerContentAvailability?,
        episodeURL: URL?,
        hasPlaybackChapters: Bool
    ) -> Bool {
        if hasPlaybackChapters { return true }
        guard let availability, let episodeURL, availability.episodeURL == episodeURL else {
            return false
        }
        return availability.hasChapterSelectionUI
    }

    /// A missing availability snapshot is *unknown*, not "no transcript/chapters".
    /// An active playback chapter set must also override a stale negative query.
    static func generationAction(
        availability: PlayerContentAvailability?,
        hasPlaybackChapters: Bool,
        aiAvailable: Bool
    ) -> EpisodeAIGenerationAction? {
        guard let availability else { return nil }
        return EpisodeAIGenerationPolicy.action(
            isAvailable: aiAvailable,
            hasTranscript: availability.hasTranscript,
            hasUsableChapters: availability.hasUsableChapters || hasPlaybackChapters
        )
    }
}

private actor PlayerContentAvailabilitySnapshotCache {
    static let shared = PlayerContentAvailabilitySnapshotCache()

    private var snapshots: [URL: PlayerContentAvailability] = [:]
    private var order: [URL] = []
    private let limit = 24

    func snapshot(for episodeURL: URL) -> PlayerContentAvailability? {
        snapshots[episodeURL]
    }

    func store(_ snapshot: PlayerContentAvailability) {
        snapshots[snapshot.episodeURL] = snapshot
        order.removeAll { $0 == snapshot.episodeURL }
        order.append(snapshot.episodeURL)
        if order.count > limit {
            let evictedURL = order.removeFirst()
            snapshots.removeValue(forKey: evictedURL)
        }
    }

    func invalidate(episodeURL: URL) {
        snapshots.removeValue(forKey: episodeURL)
        order.removeAll { $0 == episodeURL }
    }
}

@ModelActor
actor PlayerContentAvailabilityModelActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "PlayerContentAvailabilityModelActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func availability(for episodeURL: URL) async -> PlayerContentAvailability {
        if let cached = await PlayerContentAvailabilitySnapshotCache.shared.snapshot(for: episodeURL) {
            os_signpost(.event, log: PlayerOpeningPerformance.log, name: "Player availability cache hit")
            return cached
        }

        let signpostID = OSSignpostID(log: PlayerOpeningPerformance.log)
        os_signpost(.begin, log: PlayerOpeningPerformance.log, name: "Player availability query", signpostID: signpostID)
        defer { os_signpost(.end, log: PlayerOpeningPerformance.log, name: "Player availability query", signpostID: signpostID) }

        let episodeDescriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.url == episodeURL }
        )
        let episode = (try? modelContext.fetch(episodeDescriptor))?.first

        // Query children by the episode's foreign key. An optional-chained
        // `$0.episode?.url` predicate compiles to CASE…END and scans the whole
        // transcript/marker table.
        var hasTranscript = false
        var markers: [Marker] = []
        if let episodeID = episode?.persistentModelID {
            var transcriptDescriptor = FetchDescriptor<TranscriptLineAndTime>(
                predicate: #Predicate { $0.episode != nil && $0.episode!.persistentModelID == episodeID }
            )
            transcriptDescriptor.fetchLimit = 1
            hasTranscript = ((try? modelContext.fetchCount(transcriptDescriptor)) ?? 0) > 0

            let markerDescriptor = FetchDescriptor<Marker>(
                predicate: #Predicate { $0.episode != nil && $0.episode!.persistentModelID == episodeID }
            )
            markers = (try? modelContext.fetch(markerDescriptor)) ?? []
        }
        let displayChapters = episode?.chaptersForDisplay(from: markers) ?? []
        let hasChapterSelectionUI = displayChapters.count > 1
            || (displayChapters.first?.start ?? 0) > 0.5
        let hasUsableChapters = hasChapterSelectionUI
            || markers.contains(where: { $0.type == .soundbite })
        let snapshot = PlayerContentAvailability(
            episodeURL: episodeURL,
            hasTranscript: hasTranscript,
            hasChapterSelectionUI: hasChapterSelectionUI,
            hasUsableChapters: hasUsableChapters,
            hasSavedLiveTranscript: episode?.liveTranscriptData != nil
        )

        await PlayerContentAvailabilitySnapshotCache.shared.store(snapshot)
        return snapshot
    }

    func invalidate(episodeURL: URL) async {
        await PlayerContentAvailabilitySnapshotCache.shared.invalidate(episodeURL: episodeURL)
        await PlayerTranscriptSnapshotCache.shared.invalidate(episodeURL: episodeURL)
    }
}

private actor PlayerTranscriptSnapshotCache {
    static let shared = PlayerTranscriptSnapshotCache()

    private var snapshots: [URL: TranscriptPreparedSnapshot] = [:]
    private var order: [URL] = []
    private let limit = 2

    func snapshot(for episodeURL: URL) -> TranscriptPreparedSnapshot? {
        snapshots[episodeURL]
    }

    func store(_ snapshot: TranscriptPreparedSnapshot, for episodeURL: URL) {
        snapshots[episodeURL] = snapshot
        order.removeAll { $0 == episodeURL }
        order.append(episodeURL)
        if order.count > limit {
            let evictedURL = order.removeFirst()
            snapshots.removeValue(forKey: evictedURL)
        }
    }

    func invalidate(episodeURL: URL) {
        snapshots.removeValue(forKey: episodeURL)
        order.removeAll { $0 == episodeURL }
    }
}

@ModelActor
actor PlayerTranscriptModelActor {
    // Own queue: the default executor runs jobs on the calling thread, including main.
    private nonisolated let executorQueue = DispatchSerialQueue(label: "PlayerTranscriptModelActor")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    func preparedSnapshot(for episodeURL: URL) async throws -> TranscriptPreparedSnapshot? {
        if let cached = await PlayerTranscriptSnapshotCache.shared.snapshot(for: episodeURL) {
            os_signpost(.event, log: PlayerOpeningPerformance.log, name: "Transcript snapshot cache hit")
            return cached
        }

        let signpostID = OSSignpostID(log: PlayerOpeningPerformance.log)
        os_signpost(.begin, log: PlayerOpeningPerformance.log, name: "Transcript snapshot load", signpostID: signpostID)
        defer {
            os_signpost(.end, log: PlayerOpeningPerformance.log, name: "Transcript snapshot load", signpostID: signpostID)
        }

        var episodeDescriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.url == episodeURL }
        )
        episodeDescriptor.fetchLimit = 1
        guard let episode = try modelContext.fetch(episodeDescriptor).first else { return nil }
        let episodeID = episode.persistentModelID
        let stableEpisodeID = episode.stableEpisodeIdentity.key
        // Foreign-key predicate so SQLite can use the episode index.
        let descriptor = FetchDescriptor<TranscriptLineAndTime>(
            predicate: #Predicate { $0.episode != nil && $0.episode!.persistentModelID == episodeID },
            sortBy: [SortDescriptor(\.startTime)]
        )
        let sources = try modelContext.fetch(descriptor).map { line in
            TranscriptSegmentSource(
                id: line.id,
                speaker: line.speaker,
                text: line.text,
                startTime: line.startTime,
                endTime: line.endTime,
                sourceRawValue: line.sourceRawValue,
                timedSpans: line.timedSpans
            )
        }
        guard sources.isEmpty == false else { return nil }

        let snapshot = TranscriptPreparedSnapshot.make(
            from: sources, sourcesAreSorted: true, episodeID: stableEpisodeID
        )
        os_signpost(
            .event,
            log: PlayerOpeningPerformance.log,
            name: "Transcript snapshot prepared",
            "lines=%{public}ld segments=%{public}ld publisher=%{public}s",
            sources.count,
            snapshot.segments.count,
            snapshot.sourceMetadata.usesPublisherAlignment ? "true" : "false"
        )
        await PlayerTranscriptSnapshotCache.shared.store(snapshot, for: episodeURL)
        return snapshot
    }
}

private enum PlayerContentTab: String, CaseIterable, Identifiable {
    case shownotes
    case transcript
    case chapters
    case episodes

    var id: Self { self }

    var title: String {
        switch self {
        case .shownotes: String(localized: "Shownotes")
        case .transcript: String(localized: "Transcript")
        case .chapters: String(localized: "Chapters")
        case .episodes: String(localized: "Episodes")
        }
    }
}

private struct PlayerShownotesView: View {
    let episode: Episode
    @State private var revision = 0

    var body: some View {
        let _ = revision
        ShownoteContentView(
            html: episode.content ?? episode.desc ?? "",
            episodeURL: episode.url,
            episodeTitle: episode.title
        )
        .modifier(EpisodeReferenceRevisionModifier(episodeURL: episode.url, revision: $revision))
    }
}

/// The More menu builds its share URL from the playback position, so it lives
/// in its own view: playback ticks rebuild this menu, not the player (#520).
private struct PlayerMoreActionsMenu: View {
    let episode: Episode
    var isIconOnly = false
    private var player: Player { .shared }

    var body: some View {
        Menu {
            if let episodeLink = episode.link {
                Link(destination: episodeLink) {
                    Label("Open Episode Website", systemImage: "safari")
                }
            }

            if let url = episode.deeplinks?.first ?? episode.link {
                ShareLink(item: positionedURL(for: url)) {
                    Label("Share at Current Position", systemImage: "square.and.arrow.up")
                }
            }

            if player.canSwitchCurrentEpisodeMedia {
                Button {
                    Task { await player.switchCurrentEpisodeMedia() }
                } label: {
                    Label(
                        player.currentPlaybackIsVideo ? "Switch to Audio" : "Switch to Video",
                        systemImage: player.currentPlaybackIsVideo ? "waveform" : "play.rectangle"
                    )
                }
            }

            if ListenTogetherController.shared.isInSession {
                Button {
                    ListenTogetherController.shared.leave()
                } label: {
                    Label("Leave SharePlay", systemImage: "shareplay.slash")
                }
            } else if let activity = ListenTogetherActivity(episode: episode) {
                ShareLink(
                    item: ListenTogetherInvitation(activity: activity),
                    preview: SharePreview(episode.title)
                ) {
                    Label("Listen Together", systemImage: "shareplay")
                }
            }

#if DEBUG
            NavigationLink(destination: EpisodeDebugMetadataView(episode: episode)) {
                Label("Episode Debug Metadata", systemImage: "ladybug")
            }
#endif
        } label: {
            if isIconOnly {
                // The ellipsis is flat; this makes the button as tall as Close.
                Label("More", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
                    .frame(minHeight: 22)
            } else {
                Label("More", systemImage: "ellipsis")
                    .labelStyle(.titleAndIcon)
            }
        }
      
        .accessibilityLabel("More episode actions")
        .accessibilityHint("Opens website, sharing, media, and developer actions")
    }

    private func positionedURL(for url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var queryItems = components.queryItems ?? []
        queryItems.removeAll { $0.name == "t" }
        queryItems.append(URLQueryItem(name: "t", value: "\(Int(player.playPosition))"))
        components.queryItems = queryItems
        return components.url ?? url
    }
}

/// Chapter tab content. It reads the chapter relationship only while the tab is
/// visible and re-reads it on this episode's reference/chapter revisions.
private struct PlayerChaptersTabContent: View {
    let episode: Episode
    @State private var revision = 0

    var body: some View {
        let _ = revision
        let chapterMarkers = episode.chapters ?? []
        Group {
            if hasDisplayableChapters(in: chapterMarkers, for: episode) {
                ChapterListView(
                    episode: episode,
                    showsTitle: false,
                    markersOverride: chapterMarkers
                )
#if SCREENSHOT_MODE
                .screenshotReady(.playerChapters)
#endif
            } else {
                missingChaptersView
            }
        }
        .modifier(EpisodeReferenceRevisionModifier(
            episodeURL: episode.url,
            includesChapterData: true,
            revision: $revision
        ))
    }

    private var missingChaptersView: some View {
        ContentUnavailableView {
            Label("No Chapters", systemImage: "list.bullet.rectangle")
        } description: {
            Text("Generate a transcript and use it to create chapter markers.")
        } actions: {
            Text("Use the chapter row to generate chapters on this device.")
        }
    }

    private func hasDisplayableChapters(in markers: [Marker], for episode: Episode) -> Bool {
        if markers.contains(where: { $0.type == .soundbite }) {
            return true
        }

        if Player.shared.currentEpisodeURL == episode.url,
           Player.shared.chapterTimeline.isEmpty == false {
            return true
        }

        let displayChapters = episode.chaptersForDisplay(from: markers)
        return displayChapters.count > 1 || (displayChapters.first?.start ?? 0) > 0.5
    }
}


#Preview {
    @Previewable @State var fullSize: Bool = false
    let episode = Episode(
        title: "Test Episode",
        url: URL(string: "https://www.apple.com/podcasts/feed/id1491111222")!,
        podcast: Podcast(feed: URL(string: "https://www.apple.com/podcasts/feed/id1491111222")!)
    )
    let _: () = Player.shared.currentEpisode = episode

    Toggle("Full Size", isOn: $fullSize)
    PlayerView(fullSize: fullSize)
}
