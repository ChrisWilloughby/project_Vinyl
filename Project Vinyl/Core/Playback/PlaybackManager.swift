import Foundation
import Observation
import os

/// Confirmed now-playing info surfaced once a "Play Album" request has
/// actually been verified as playing — not just requested.
struct NowPlayingAlbumInfo: Equatable {
    let albumTitle: String
    let artistName: String
}

/// Everything the UI needs to know about an in-flight or completed "Play
/// Album" request, independent of whichever screen triggered it.
enum AlbumPlaybackStatus: Equatable {
    case idle
    case starting
    case confirmed(NowPlayingAlbumInfo)
    /// Web API fallback only (non-iOS) — App Remote activates Spotify
    /// itself, so this never occurs on the iOS transport.
    case noActiveDevice
    case rateLimited(cooldownUntil: Date)
    case error(message: String)
}

/// Application-level, observable playback state — a single shared instance
/// (injected via `.environment()` from `MyApp`) rather than something owned
/// by any one screen, so starting playback from the Album Sleeve and
/// reading it back from the Now Playing tab both talk to the same state.
///
/// On iOS, the primary transport is `SpotifyAppRemoteManager` (the Spotify
/// App Remote SDK), which can activate Spotify itself rather than requiring
/// an already-active device. On other platforms this app target also runs
/// on (where the App Remote SDK isn't available), playback falls back to
/// the original Web-API-based flow, which requires an already-active
/// Spotify Connect device.
@MainActor
@Observable
final class PlaybackManager {
    private(set) var status: AlbumPlaybackStatus = .idle

    private let service: SpotifyService
    #if canImport(SpotifyiOS)
    private let appRemoteManager: SpotifyAppRemoteManager
    /// The album URI the most recent `playAlbum` call is tracking — lets
    /// the reconciliation observer below recognize a *late* confirmation
    /// (one that arrives after `performPlayAlbumViaAppRemote`'s own await
    /// already returned, e.g. past the confirmation timeout) as still
    /// belonging to this request, and ignore ambient Spotify state that
    /// doesn't match anything Vinyl itself asked to play.
    private var trackingAlbumURI: String?
    #endif
    private var playTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "PlaybackManager")

    #if canImport(SpotifyiOS)
    init(authManager: SpotifyAuthManager, appRemoteManager: SpotifyAppRemoteManager) {
        self.service = SpotifyService(client: SpotifyAPIClient(authManager: authManager))
        self.appRemoteManager = appRemoteManager
        observeAppRemoteManager()
    }
    #else
    init(authManager: SpotifyAuthManager) {
        self.service = SpotifyService(client: SpotifyAPIClient(authManager: authManager))
    }
    #endif

    var isStarting: Bool {
        if case .starting = status { return true }
        return false
    }

    /// Starts playback of an album's full tracklist from its first track,
    /// with shuffle and repeat off, then verifies it's actually playing
    /// before reporting success. Only ever called in response to explicit
    /// user interaction (the Play Album button) — a request already in
    /// flight absorbs any repeated button presses rather than firing a
    /// duplicate.
    func playAlbum(uri: String, title: String, artistName: String) {
        guard playTask == nil else { return }

        status = .starting
        playTask = Task { [weak self] in
            await self?.performPlayAlbum(uri: uri, title: title, artistName: artistName)
            self?.playTask = nil
        }
    }

    /// Dismisses a surfaced error/no-device/rate-limit status back to
    /// idle, so the Play Album button can be retried. A no-op while a
    /// request is still in flight.
    func clearError() {
        guard !isStarting else { return }
        status = .idle
    }

    private func performPlayAlbum(uri: String, title: String, artistName: String) async {
        #if canImport(SpotifyiOS)
        await performPlayAlbumViaAppRemote(uri: uri, title: title, artistName: artistName)
        #else
        await performPlayAlbumViaWebAPI(uri: uri, title: title, artistName: artistName)
        #endif
    }

    #if canImport(SpotifyiOS)
    private func performPlayAlbumViaAppRemote(uri: String, title: String, artistName: String) async {
        trackingAlbumURI = uri
        let result = await appRemoteManager.playAlbum(uri: uri)
        switch result {
        case .confirmed:
            status = .confirmed(NowPlayingAlbumInfo(albumTitle: title, artistName: artistName))
        case .spotifyNotInstalled:
            status = .error(message: "Spotify isn't installed on this device. Install Spotify to play albums.")
        case .authorizationFailed(let message):
            status = .error(message: "Spotify authorization wasn't completed: \(message)")
        case .connectionFailed:
            status = .error(message: "Couldn't connect to Spotify. Please try again.")
        case .activationFailed:
            status = .error(message: "Couldn't start playback. Please try again.")
        case .confirmationTimedOut:
            status = .error(message: "Couldn't confirm playback started. Please try again.")
        case .alreadyInFlight:
            // PlaybackManager's own `playTask` guard already prevents this
            // from being reachable — nothing to surface.
            break
        }
    }

    /// Registers a one-shot observation of `appRemoteManager.playbackStatus`
    /// and re-registers itself after every change — the standard pattern
    /// for bridging one `@Observable` object's changes into another's state
    /// outside of a SwiftUI view body. Started once from `init` and runs
    /// for the lifetime of this manager, independent of any single
    /// `playAlbum` call, so a confirmation that arrives *after*
    /// `performPlayAlbumViaAppRemote`'s own await already returned (e.g.
    /// past the confirmation timeout) is still caught and propagated.
    private func observeAppRemoteManager() {
        withObservationTracking {
            _ = appRemoteManager.playbackStatus
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.reconcileWithAppRemoteState()
                self?.observeAppRemoteManager()
            }
        }
    }

    /// Keeps `status` in sync with `appRemoteManager.playbackStatus` even
    /// after this manager's own await has already returned — clears a
    /// stale `.error` and propagates success rather than leaving `status`
    /// stuck on a failure the user already saw while music kept playing
    /// anyway. Only reacts when the reported context matches what was
    /// actually requested (`trackingAlbumURI`) — ambient Spotify activity
    /// Vinyl never asked for is ignored, and this never starts a new
    /// activation itself.
    private func reconcileWithAppRemoteState() {
        guard let trackingAlbumURI else { return }
        guard case .confirmed(let snapshot) = appRemoteManager.playbackStatus, snapshot.contextURI == trackingAlbumURI else { return }
        #if DEBUG
        logger.debug("Reconciled App Remote confirmation into PlaybackManager status for album URI: \(trackingAlbumURI, privacy: .public)")
        #endif
        status = .confirmed(NowPlayingAlbumInfo(albumTitle: snapshot.contextTitle, artistName: snapshot.artistName))
    }
    #else
    private func performPlayAlbumViaWebAPI(uri: String, title: String, artistName: String) async {
        do {
            try await service.startAlbumPlayback(albumURI: uri)
            try await service.setShuffle(false)
            try await service.setRepeatMode(.off)

            // Spotify's reported player state can lag the command that
            // caused it by a beat — a short pause here avoids reading back
            // stale state and reporting a false failure.
            try? await Task.sleep(nanoseconds: 700_000_000)

            let state = try await service.fetchCurrentPlaybackState()
            if let state, state.isPlaying {
                status = .confirmed(NowPlayingAlbumInfo(albumTitle: title, artistName: artistName))
            } else {
                status = .error(message: "Couldn't confirm playback started. Please try again.")
            }
        } catch SpotifyAPIError.noActiveDevice {
            status = .noActiveDevice
        } catch SpotifyAPIError.rateLimitCooldown(let cooldownUntil) {
            status = .rateLimited(cooldownUntil: cooldownUntil)
        } catch {
            #if DEBUG
            logger.error("Album playback failed: \(error.localizedDescription, privacy: .public)")
            #endif
            status = .error(message: "Couldn't start playback. Please try again.")
        }
    }
    #endif
}
