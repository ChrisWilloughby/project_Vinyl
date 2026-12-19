import SwiftUI
import SwiftData
import os

@main struct MyApp: App {
    @State private var authManager: SpotifyAuthManager
    @State private var tabSelection = VinylTabSelection()
    // Shares the same `SpotifyAuthManager` instance as `authManager` above,
    // so its underlying `SpotifyAPIClient` goes through the exact same
    // token/refresh and rate-limit handling as every other screen.
    @State private var playbackManager: PlaybackManager
    // Promoted from diagnostic-only (Phase 04B.1b) to the primary iOS
    // playback transport (Phase 04B.1c), after physical-device validation.
    // Still compiled out entirely on platforms this app target also runs on
    // where the App Remote SDK isn't available (e.g. native Mac).
    #if canImport(SpotifyiOS)
    @State private var appRemoteManager: SpotifyAppRemoteManager
    @Environment(\.scenePhase) private var scenePhase
    #endif

    init() {
        let authManager = SpotifyAuthManager()
        _authManager = State(initialValue: authManager)
        #if canImport(SpotifyiOS)
        let appRemoteManager = SpotifyAppRemoteManager()
        _appRemoteManager = State(initialValue: appRemoteManager)
        _playbackManager = State(initialValue: PlaybackManager(authManager: authManager, appRemoteManager: appRemoteManager))
        #else
        _playbackManager = State(initialValue: PlaybackManager(authManager: authManager))
        #endif
    }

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
                .environment(tabSelection)
                .environment(playbackManager)
                #if canImport(SpotifyiOS)
                .environment(appRemoteManager)
                .onOpenURL { url in
                    appRemoteManager.handleOpenURL(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    appRemoteManager.handleScenePhaseChange(newPhase)
                    playbackManager.handleScenePhaseChange(newPhase)
                }
                #endif
        }
        .modelContainer(cacheContainer)
    }
}
