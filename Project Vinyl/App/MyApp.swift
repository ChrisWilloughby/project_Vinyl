import SwiftUI
import SwiftData
import os

@main struct MyApp: App {
    @State private var authManager = SpotifyAuthManager()
    // Runs synchronously on the main thread before the first frame is ever
    // drawn — SwiftUI's `.modelContainer()` scene modifier needs a
    // container up front, so this can't be deferred without restructuring
    // how the container is supplied to the rest of the app. Timed here
    // (DEBUG-only) to confirm whether store setup is a meaningful share of
    // "slow initial app loading" on a physical device with a sizeable
    // cache.
    private let cacheContainer: ModelContainer = {
        #if DEBUG
        let perfStart = PerfLog.begin()
        defer {
            Logger(subsystem: "com.projectvinyl.app", category: "Startup")
                .debug("ModelContainer creation: \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms")
        }
        #endif
        return VinylCacheStore.makeContainer()
    }()

    var body: some Scene {
        WindowGroup {
            VinylRootRouter()
                .environment(authManager)
        }
        .modelContainer(cacheContainer)
    }
}
