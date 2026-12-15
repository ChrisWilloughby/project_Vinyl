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
    @State private var selection = VinylDestination.collection.rawValue

    var body: some View {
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
                selection: $selection
            )
        }
    }

    @ViewBuilder
    private func destinationView(_ destination: VinylDestination) -> some View {
        let isActive = selection == destination.rawValue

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
    VinylAppShell()
        .environment(SpotifyAuthManager())
}
