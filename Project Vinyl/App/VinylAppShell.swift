import SwiftUI

private enum VinylDestination: String, CaseIterable {
    case collection
    case discover
    case nowPlaying

    var title: String {
        switch self {
        case .collection: return "Collection"
        case .discover: return "Discover"
        case .nowPlaying: return "Now Playing"
        }
    }

    var icon: VinylTabBarIcon {
        switch self {
        case .collection: return .asset(name: "VinylCollectionIcon")
        case .discover: return .system("magnifyingglass")
        case .nowPlaying: return .system("waveform")
        }
    }

    var tabBarItem: VinylTabBarItem {
        VinylTabBarItem(id: rawValue, title: title, icon: icon)
    }
}

/// Root application shell: three primary destinations behind a custom bottom
/// navigation bar. All destination views stay instantiated simultaneously
/// (hidden rather than torn down when not selected) so each one's local
/// state — scroll position, filter selection, in-progress search — survives
/// switching tabs.
struct VinylAppShell: View {
    // Lifted out to `VinylTabSelection` (shared via `.environment()`) rather
    // than owned locally, so a screen nested inside one tab's own navigation
    // stack — e.g. the Album Sleeve, after starting playback — can switch
    // the active tab itself.
    @Environment(VinylTabSelection.self) private var tabSelection
    // Phase 04B.2c: tab selection is the only reliable "Now Playing is
    // actually visible" signal, since all three destinations below stay
    // mounted simultaneously — live synchronization's adaptive interval
    // can't be driven by any one destination view's own appear/disappear.
    @Environment(PlaybackManager.self) private var playbackManager

    var body: some View {
        @Bindable var tabSelection = tabSelection

        ZStack {
            destinationView(.collection)
            destinationView(.discover)
            destinationView(.nowPlaying)
        }
        // `safeAreaInset` reserves exactly the tab bar's own height as a
        // bottom inset for the content above it (no manual height
        // bookkeeping) and places the bar natively above the home
        // indicator, with no duplicate/manual bottom padding needed.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VinylTabBar(
                items: VinylDestination.allCases.map(\.tabBarItem),
                selection: $tabSelection.selection
            )
        }
        .onAppear { updateVisibleScreen(for: tabSelection.selection) }
        .onChange(of: tabSelection.selection) { _, newValue in
            updateVisibleScreen(for: newValue)
        }
    }

    private func updateVisibleScreen(for selection: String) {
        playbackManager.updateVisibleScreen(selection == VinylDestination.nowPlaying.rawValue ? .nowPlaying : .other)
    }

    @ViewBuilder
    private func destinationView(_ destination: VinylDestination) -> some View {
        let isActive = tabSelection.selection == destination.rawValue

        Group {
            switch destination {
            case .collection: CollectionView()
            case .discover: DiscoverView()
            case .nowPlaying: NowPlayingView()
            }
        }
        .opacity(isActive ? 1 : 0)
        .allowsHitTesting(isActive)
        .accessibilityHidden(!isActive)
    }
}

#Preview {
    let authManager = SpotifyAuthManager()
    #if canImport(SpotifyiOS)
    let appRemoteManager = SpotifyAppRemoteManager()
    #endif
    VinylAppShell()
        .environment(authManager)
        .environment(VinylTabSelection())
        #if canImport(SpotifyiOS)
        .environment(PlaybackManager(authManager: authManager, appRemoteManager: appRemoteManager))
        .environment(appRemoteManager)
        #else
        .environment(PlaybackManager(authManager: authManager))
        #endif
}
