import SwiftUI

/// Root routing: picks which top-level screen to show based on the shared
/// `SpotifyAuthManager`'s state, and kicks off session restoration exactly
/// once at launch. `.disconnected`, `.authenticating`, and `.error` all
/// route to the same connect screen, which reflects the exact sub-state
/// (idle button / progress / recoverable error) itself.
struct VinylRootRouter: View {
    @Environment(SpotifyAuthManager.self) private var authManager

    var body: some View {
        Group {
            switch authManager.state {
            case .initializing:
                VinylLoadingView()
            case .connected:
                VinylAppShell()
            case .disconnected, .authenticating, .error:
                SpotifyConnectView()
            }
        }
        .task {
            await authManager.restoreSession()
        }
    }
}

#Preview {
    VinylRootRouter()
        .environment(SpotifyAuthManager())
}
