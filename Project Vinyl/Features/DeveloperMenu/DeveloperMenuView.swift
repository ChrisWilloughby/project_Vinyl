#if DEBUG
import SwiftUI

/// DEBUG-only developer entry point for diagnostics and design-system
/// tooling. Reached via a long press on the brand signature in the
/// Collection screen's header. Compiled out entirely in release builds.
struct DeveloperMenuView: View {
    var body: some View {
        NavigationStack {
            List {
                NavigationLink("Spotify Diagnostics") {
                    DiagnosticsView()
                }
                #if canImport(SpotifyiOS)
                NavigationLink("Spotify App Remote PoC") {
                    SpotifyAppRemoteDiagnosticsView()
                }
                #endif
                NavigationLink("Design System Preview") {
                    DesignSystemPreviewView()
                }
            }
            .navigationTitle("Developer Menu")
        }
    }
}

#Preview {
    DeveloperMenuView()
        .environment(SpotifyAuthManager())
        #if canImport(SpotifyiOS)
        .environment(SpotifyAppRemoteManager())
        #endif
}
#endif
