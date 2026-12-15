import SwiftUI

@main struct MyApp: App {
    @State private var authManager = SpotifyAuthManager()

    var body: some Scene {
        WindowGroup {
            DiagnosticsView()
                .environment(authManager)
        }
    }
}
