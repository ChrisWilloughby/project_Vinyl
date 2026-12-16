import SwiftUI
import SwiftData

@main struct MyApp: App {
    @State private var authManager = SpotifyAuthManager()
    private let cacheContainer = VinylCacheStore.makeContainer()

    var body: some Scene {
        WindowGroup {
            VinylRootRouter()
                .environment(authManager)
        }
        .modelContainer(cacheContainer)
    }
}
