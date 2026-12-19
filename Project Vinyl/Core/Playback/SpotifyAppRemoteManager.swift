import Foundation
import Observation
import SwiftUI
import os

// The Spotify App Remote SDK is an iOS-only package (see its `Package.swift`)
// — this manager, and everything that depends on it, is compiled out
// entirely on other platforms this app target also runs on (e.g. native Mac).
#if canImport(SpotifyiOS)
import SpotifyiOS
import UIKit

/// A point-in-time snapshot of what the Spotify app actually reported
/// playing, via a subscribed `SPTAppRemotePlayerState` update — the only
/// thing this manager treats as confirmation that playback really started.
struct SpotifyAppRemotePlaybackSnapshot: Equatable {
    let contextTitle: String
    let contextURI: String
    let trackName: String
    let trackURI: String
    /// The album the currently playing *track* belongs to
    /// (`track.album.URI`) — the primary signal this manager verifies
    /// requested-vs-received album context against (see `handlePlayerState`).
    /// Exposed here (Phase 04B.1g) purely for diagnostic visibility,
    /// alongside `contextURI`, so a device tester can see directly whether
    /// the two agree — `PlaybackManager`'s own late-confirmation bridge
    /// still compares against `contextURI` only; reconciling that is a
    /// follow-up, not a change made here.
    let albumURI: String
    let artistName: String
    let isPaused: Bool
}

/// Connection to the Spotify app itself — deliberately tracked separately
/// from `SpotifyAppRemotePlaybackStatus`. A connection hiccup (e.g. the
/// ordinary disconnect when this app backgrounds) is not, on its own,
/// evidence that playback failed or stopped.
enum SpotifyAppRemoteConnectionStatus: Equatable {
    case disconnected
    case connecting
    case connected
    case failed(message: String)
}

enum SpotifyAppRemotePlaybackStatus: Equatable {
    case idle
    /// Activation was requested but no player-state update has arrived yet
    /// — deliberately distinct from `.confirmed` so a successful
    /// authorization/connection is never mistaken for confirmed playback.
    case awaitingConfirmation
    case confirmed(SpotifyAppRemotePlaybackSnapshot)
    case error(message: String)
}

/// The outcome of one `playAlbum(uri:)` activation request — distinguishes
/// every failure mode callers need to show distinct, recoverable feedback
/// for, rather than a single generic failure. In particular,
/// `.confirmationPending` is deliberately *not* a failure case: it means
/// the request is still being tracked and a late player-state update can
/// still confirm it (see `PlaybackRequestTracker`).
enum SpotifyAppRemoteActivationResult: Equatable {
    case confirmed(SpotifyAppRemotePlaybackSnapshot)
    case spotifyNotInstalled
    case authorizationFailed(message: String)
    case connectionUnavailable(message: String)
    case activationFailed(message: String)
    case confirmationPending(requestID: PlaybackRequestID)
    /// Returned immediately, without starting a new attempt, when one is
    /// already in flight.
    case alreadyInFlight
}

/// Production-capable wrapper around Spotify's App Remote SDK
/// (`SPTAppRemote`) — the primary iOS playback transport. Kept entirely
/// separate from the existing Web-API-based `SpotifyAuthManager`/
/// `SpotifyService` stack:
///
/// - Its own credential (an App Remote access token obtained via
///   `authorizeAndPlayURI`/the SDK's own authorization callback) — never the
///   Web API's PKCE access/refresh token, and never logged.
/// - Its own redirect URI (`com.projectvinyl.app://spotify-app-remote-callback`),
///   distinct from the existing PKCE login's `.../callback`.
/// - Its own connection lifecycle, driven by the app's scene phase rather
///   than by `SpotifyAuthManager`'s session state.
///
/// A single shared instance is created once in `MyApp` and used by both
/// `PlaybackManager` (production playback) and the DEBUG-only
/// `SpotifyAppRemoteDiagnosticsView` — one connection, one source of truth.
///
/// Connection reuse (Phase 04B.1f): `playAlbum` always prefers an existing
/// or silently-reconnectable connection over a visible Spotify handoff —
/// `authorizeAndPlayURI` is a last resort, used only when direct connection
/// is genuinely unavailable. The app's background/foreground disconnect
/// behavior itself is unchanged (preserving the SDK's documented lifecycle
/// guidance) — what changed is that a subsequent playback request no
/// longer races a silent reconnection attempt, it waits for it.
@MainActor
@Observable
final class SpotifyAppRemoteManager: NSObject {
    private(set) var connectionStatus: SpotifyAppRemoteConnectionStatus = .disconnected
    private(set) var playbackStatus: SpotifyAppRemotePlaybackStatus = .idle

    /// Guards against duplicate activation requests from repeated button
    /// presses while one is already in flight.
    private(set) var isActivating = false

    /// Human-readable record of the most recent connection-lifecycle event
    /// (established / failed / disconnected, and why) — DEBUG diagnostic
    /// visibility only, so physical-device testing doesn't require
    /// inspecting the Xcode console.
    private(set) var lastConnectionEvent: String?

    /// Whether an App Remote access token is currently held — never the
    /// token's value itself, only its presence. DEBUG diagnostic
    /// visibility only.
    var hasAccessToken: Bool {
        appRemote.connectionParameters.accessToken != nil
    }

    private static let redirectURL = URL(string: "com.projectvinyl.app://spotify-app-remote-callback")!
    /// How long to wait for a player-state update confirming the requested
    /// album before reporting `.confirmationPending` — unchanged from
    /// Phase 04B.1d; the request remains trackable afterward (see
    /// `PlaybackRequestTracker`), so this is not a hard failure deadline.
    private static let confirmationTimeout: UInt64 = 20_000_000_000
    /// How long to wait for a *silent* reconnection (reusing a stored
    /// access token, no Spotify handoff) before falling back to
    /// `authorizeAndPlayURI`. Deliberately short — reconnecting to an
    /// already-authorized, already-running Spotify app over the existing
    /// IPC channel should be fast; this is not the playback confirmation
    /// deadline above.
    private static let silentReconnectTimeout: UInt64 = 5_000_000_000
    /// How long a connection attempt may sit in `.connecting` before this
    /// manager gives up waiting for `SPTAppRemoteDelegate` to resolve it
    /// one way or the other (Phase 04B.1h). Physical-device testing showed
    /// `authorizeAndPlayURI` can successfully start playback and return to
    /// Vinyl while the *separate* `connect()` handshake it triggers never
    /// calls back at all — without this, `connectionStatus` stays
    /// `.connecting` forever, which would also permanently block
    /// `attemptConnect()`'s own re-entrancy guard from ever trying again.
    /// This is state cleanup only — it does not retry the connection.
    private static let connectionEstablishmentTimeout: UInt64 = 10_000_000_000

    private let configuration: SPTConfiguration
    private let appRemote: SPTAppRemote
    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "SpotifyAppRemoteManager")

    private var requestTracker = PlaybackRequestTracker()
    /// Cached track URIs for the album being requested, normalized —
    /// supporting evidence only (logged for corroboration), never used to
    /// confirm or reject album context on its own: a track that also
    /// appears on a different album/compilation must never be mistaken for
    /// confirmation of this one.
    private var expectedTrackURIs: Set<String> = []
    private var activationContinuation: CheckedContinuation<SpotifyAppRemoteActivationResult, Never>?
    private var activationTimeoutTask: Task<Void, Never>?
    private var connectionWaiters: [CheckedContinuation<Bool, Never>] = []
    private var connectionTimeoutTask: Task<Void, Never>?

    override init() {
        // Same Client ID as the existing Web API registration — it's the
        // same Spotify app registration either way, just a different
        // redirect URI and a separately obtained, separately scoped
        // (`app-remote-control`) access token.
        configuration = SPTConfiguration(clientID: SpotifyConfiguration.clientID, redirectURL: Self.redirectURL)
        appRemote = SPTAppRemote(configuration: configuration, logLevel: .debug)
        super.init()
        appRemote.delegate = self
    }

    var isSpotifyInstalled: Bool {
        guard let spotifyURL = URL(string: "spotify:") else { return false }
        return UIApplication.shared.canOpenURL(spotifyURL)
    }

    // MARK: - Activation (production Play Album + diagnostic test button)

    /// Starts (or resumes control of) playback for the given album URI from
    /// its first track, and awaits player-state confirmation that it's
    /// actually playing. Always prefers reusing an existing connection, or
    /// silently reconnecting one, over a visible Spotify handoff —
    /// `authorizeAndPlayURI` is used only when that isn't possible. Never
    /// called automatically — only in response to explicit user
    /// interaction (the Play Album button, or the diagnostic screen's test
    /// button).
    ///
    /// - Parameter expectedTrackURIs: the requested album's cached track
    ///   URIs, if known — supporting evidence only, logged for
    ///   corroboration but never decisive (see `PlaybackRequestTracker`).
    @discardableResult
    func playAlbum(uri: String, expectedTrackURIs: [String] = []) async -> SpotifyAppRemoteActivationResult {
        guard !isActivating else {
            logger.debug("Ignored activation request — one is already in flight.")
            return .alreadyInFlight
        }
        guard !uri.isEmpty else { return .activationFailed(message: "No album URI provided.") }

        isActivating = true
        playbackStatus = .awaitingConfirmation
        let requestID = requestTracker.begin(albumURI: uri)
        self.expectedTrackURIs = Set(expectedTrackURIs.map(normalizedSpotifyURI))
        // Album URIs are public Spotify catalog identifiers, not
        // credentials — safe to log in full, unlike the access token below.
        logger.debug("Playback requested — request: \(requestID.description, privacy: .public), album URI: \(uri, privacy: .public)")

        let canUseDirectConnection: Bool
        if appRemote.isConnected {
            logger.debug("Connection reuse: already connected — request \(requestID.description, privacy: .public) needs no Spotify handoff.")
            canUseDirectConnection = true
        } else {
            logger.debug("Not connected for request \(requestID.description, privacy: .public) — attempting silent reconnection before considering Spotify activation.")
            canUseDirectConnection = await ensureConnected()
        }

        return await withCheckedContinuation { continuation in
            self.activationContinuation = continuation
            self.startActivationTimeout(requestID: requestID)

            if canUseDirectConnection {
                self.logger.debug("Activation path for request \(requestID.description, privacy: .public): direct player.play command (no Spotify handoff).")
                self.issueDirectPlay(uri: uri)
            } else {
                self.logger.debug("Activation reason for request \(requestID.description, privacy: .public): direct connection unavailable after silent-reconnect attempt — using authorizeAndPlayURI.")
                self.issueAuthorizeAndPlay(uri: uri)
            }
        }
    }

    // MARK: - Isolated transport diagnostics (Phase 04B.1g, DEBUG screen only)

    /// Plays `uri` using the *existing* connection only — never attempts a
    /// silent reconnect or `authorizeAndPlayURI`, so this can never itself
    /// open Spotify. Returns `.connectionUnavailable` immediately if not
    /// already connected, with no fallback of any kind.
    @discardableResult
    func diagnosticDirectPlay(uri: String) async -> SpotifyAppRemoteActivationResult {
        guard !isActivating else {
            logger.debug("Diagnostic direct play ignored — an activation is already in flight.")
            return .alreadyInFlight
        }
        guard !uri.isEmpty else { return .activationFailed(message: "No album URI provided.") }
        guard appRemote.isConnected else {
            logger.debug("Diagnostic direct play: no established connection — reporting unavailable rather than falling back.")
            return .connectionUnavailable(message: "Not connected — no established App Remote connection to reuse.")
        }

        isActivating = true
        playbackStatus = .awaitingConfirmation
        let requestID = requestTracker.begin(albumURI: uri)
        logger.debug("Diagnostic direct play requested — request: \(requestID.description, privacy: .public), album URI: \(uri, privacy: .public)")

        return await withCheckedContinuation { continuation in
            self.activationContinuation = continuation
            self.startActivationTimeout(requestID: requestID)
            self.issueDirectPlay(uri: uri)
        }
    }

    /// Attempts a silent reconnection only (reusing a stored access token)
    /// and reports whether it succeeded and how long it took — never falls
    /// back to `authorizeAndPlayURI`, so this can never itself open
    /// Spotify. Shares `ensureConnected()` with the production path, so
    /// this measures exactly what a real `playAlbum` call would wait on.
    func diagnosticSilentReconnect() async -> (connected: Bool, elapsedMilliseconds: Double) {
        let start = DispatchTime.now()
        let connected = await ensureConnected()
        let elapsedMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        logger.debug("Diagnostic silent reconnect: connected = \(connected, privacy: .public), elapsed = \(elapsedMilliseconds, format: .fixed(precision: 1), privacy: .public)ms")
        return (connected, elapsedMilliseconds)
    }

    private func issueDirectPlay(uri: String) {
        appRemote.playerAPI?.play(uri) { [weak self] _, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.logger.error("Play command failed: \(error.localizedDescription, privacy: .public)")
                    self.finishActivation(.activationFailed(message: "Couldn't start playback. Please try again."))
                } else {
                    self.logger.debug("Play command acknowledged — awaiting player-state confirmation.")
                    self.applyPlaybackOptions()
                    // Resolved by `handlePlayerState` once the requested
                    // album is confirmed, or by the timeout above.
                }
            }
        }
    }

    private func issueAuthorizeAndPlay(uri: String) {
        connectionStatus = .connecting
        appRemote.authorizeAndPlayURI(uri) { [weak self] spotifyInstalled in
            Task { @MainActor in
                guard let self else { return }
                self.logger.debug("authorizeAndPlayURI completion handler fired (spotifyInstalled: \(spotifyInstalled, privacy: .public)).")
                // Per the SDK: this only confirms Spotify could be launched
                // to attempt authorization — not that authorization or
                // playback actually succeeded. Real confirmation comes
                // from the delegate/player-state callbacks below.
                if !spotifyInstalled {
                    self.logger.error("Spotify is not installed — cannot activate.")
                    self.connectionStatus = .failed(message: "Spotify isn't installed on this device.")
                    self.finishActivation(.spotifyNotInstalled)
                }
            }
        }
    }

    private func applyPlaybackOptions() {
        appRemote.playerAPI?.setShuffle(false) { [weak self] _, error in
            if let error {
                self?.logger.error("setShuffle failed (not treated as a playback failure): \(error.localizedDescription, privacy: .public)")
            }
        }
        appRemote.playerAPI?.setRepeatMode(.off) { [weak self] _, error in
            if let error {
                self?.logger.error("setRepeatMode failed (not treated as a playback failure): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func startActivationTimeout(requestID: PlaybackRequestID) {
        activationTimeoutTask?.cancel()
        activationTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.confirmationTimeout)
            guard let self, !Task.isCancelled else { return }
            self.logger.error("Playback confirmation pending (timeout reached) for request \(requestID.description, privacy: .public) — still trackable for a late confirmation.")
            self.finishActivation(.confirmationPending(requestID: requestID))
        }
    }

    /// Resolves the in-flight activation exactly once, however it ends —
    /// confirmed, a specific failure, or a pending timeout — and updates
    /// `playbackStatus` accordingly. Deliberately never touches
    /// `requestTracker`: the tracked request is only ever replaced by a
    /// *new* call to `playAlbum` (via `requestTracker.begin`), so a
    /// confirmation that arrives late (after this already resolved the
    /// awaited call) is still recognized and propagated — see
    /// `handlePlayerState`.
    private func finishActivation(_ result: SpotifyAppRemoteActivationResult) {
        activationTimeoutTask?.cancel()
        activationTimeoutTask = nil
        isActivating = false

        switch result {
        case .confirmed, .alreadyInFlight, .confirmationPending:
            break
        case .spotifyNotInstalled:
            playbackStatus = .error(message: "Spotify isn't installed on this device.")
        case .authorizationFailed(let message), .connectionUnavailable(let message), .activationFailed(let message):
            playbackStatus = .error(message: message)
        }

        guard let continuation = activationContinuation else {
            logger.debug("Confirmation result (late arrival, no awaiting caller): \(String(describing: result), privacy: .public)")
            return
        }
        activationContinuation = nil
        logger.debug("Confirmation result: \(String(describing: result), privacy: .public)")
        continuation.resume(returning: result)
    }

    // MARK: - Connection (shared by first-time authorization and reconnects)

    /// Centralizes every `appRemote.connect()` call site — serializes
    /// connection attempts so overlapping callers (a scene-phase-triggered
    /// reconnect and a user-initiated play request) never issue two
    /// concurrent `connect()` calls.
    private func attemptConnect() {
        guard !appRemote.isConnected, connectionStatus != .connecting else {
            logger.debug("Skipped redundant connect() — already connected or connecting.")
            return
        }
        connectionStatus = .connecting
        appRemote.connect()
        startConnectionTimeout()
    }

    /// Resets `connectionStatus` back to `.disconnected` if a connection
    /// attempt never resolves — see `connectionEstablishmentTimeout`.
    /// Cleanup only: this never retries `connect()` itself, it just stops
    /// `connectionStatus` from lying about being `.connecting` forever
    /// (which would otherwise also permanently block `attemptConnect()`'s
    /// own guard from ever trying again).
    private func startConnectionTimeout() {
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.connectionEstablishmentTimeout)
            guard let self, !Task.isCancelled, self.connectionStatus == .connecting else { return }
            self.logger.error("Connection attempt did not resolve within the timeout — resetting to disconnected so a future attempt isn't permanently blocked.")
            self.connectionStatus = .disconnected
            self.lastConnectionEvent = "Connection attempt timed out — audio playback may still be working via another transport."
            self.resolveConnectionWaiters()
        }
    }

    /// Reuses an established connection, or waits for one already in
    /// progress, or — if disconnected but still authorized (a stored
    /// access token exists) — attempts a silent reconnection and waits
    /// (briefly) for its outcome. Returns whether a usable connection
    /// resulted. This is what lets `playAlbum` prefer a direct connection
    /// over `authorizeAndPlayURI` even right after this app's own
    /// background/foreground disconnect-and-reconnect cycle.
    private func ensureConnected() async -> Bool {
        if appRemote.isConnected {
            logger.debug("Connection reuse: already connected.")
            return true
        }
        guard appRemote.connectionParameters.accessToken != nil else {
            logger.debug("No stored access token — silent reconnection isn't possible; Spotify activation is necessary.")
            return false
        }

        if connectionStatus == .connecting {
            logger.debug("Silent reconnection: a connection attempt is already in progress — awaiting its outcome instead of starting another.")
        } else {
            logger.debug("Silent reconnection: attempting connect() before considering Spotify activation.")
            attemptConnect()
        }

        return await withCheckedContinuation { continuation in
            connectionWaiters.append(continuation)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.silentReconnectTimeout)
                self?.resolveConnectionWaiters()
            }
        }
    }

    /// Resolves every caller currently waiting on `ensureConnected()` —
    /// called both by the connection delegate callbacks (as soon as the
    /// real outcome is known) and, as a backstop, after
    /// `silentReconnectTimeout` in case neither callback fires.
    private func resolveConnectionWaiters() {
        guard !connectionWaiters.isEmpty else { return }
        let waiters = connectionWaiters
        connectionWaiters.removeAll()
        let connected = appRemote.isConnected
        logger.debug("Resolving \(waiters.count, privacy: .public) connection waiter(s): connected = \(connected, privacy: .public)")
        for waiter in waiters {
            waiter.resume(returning: connected)
        }
    }

    // MARK: - Authorization callback (routed from `.onOpenURL`)

    /// Returns `true` if `url` was this manager's own App Remote redirect
    /// (and was therefore handled), `false` otherwise — callers should
    /// route only matching URLs here and leave everything else alone. The
    /// existing PKCE login flow never reaches this: `ASWebAuthenticationSession`
    /// intercepts its own callback directly, without going through
    /// `.onOpenURL`.
    @discardableResult
    func handleOpenURL(_ url: URL) -> Bool {
        guard url.scheme == Self.redirectURL.scheme, url.host == Self.redirectURL.host else {
            return false
        }

        logger.debug("App Remote authorization callback received.")

        guard let parameters = appRemote.authorizationParameters(from: url) else {
            let message = "Received an unrecognized response from Spotify."
            connectionStatus = .failed(message: message)
            if isActivating {
                finishActivation(.authorizationFailed(message: message))
            }
            return true
        }

        if let accessToken = parameters[SPTAppRemoteAccessTokenKey] {
            // Never logged — only its presence is logged, never the value.
            logger.debug("Authorization callback included an access token — connecting.")
            appRemote.connectionParameters.accessToken = accessToken
            attemptConnect()
        } else {
            // The user declining the consent screen inside Spotify surfaces
            // here, rather than as a connection delegate callback.
            let errorDescription = parameters[SPTAppRemoteErrorDescriptionKey] ?? "Authorization failed."
            logger.error("App Remote authorization failed: \(errorDescription, privacy: .public)")
            connectionStatus = .failed(message: errorDescription)
            if isActivating {
                finishActivation(.authorizationFailed(message: errorDescription))
            }
        }
        return true
    }

    // MARK: - Scene lifecycle

    /// Driven by the app's `scenePhase`, per the SDK's documented
    /// connection-handling guidance — reconnects an already-authorized
    /// session on foreground, disconnects on background. Never initiates
    /// authorization or playback by itself, and deliberately unchanged from
    /// Phase 04B.1d: this is the SDK's documented lifecycle pattern, not a
    /// background keep-alive mechanism. `ensureConnected()` above is what
    /// makes the *reconnect* side of this reliable enough that the
    /// disconnect side no longer forces a visible Spotify handoff on the
    /// next playback request.
    func handleScenePhaseChange(_ phase: ScenePhase) {
        logger.debug("Scene phase changed: \(String(describing: phase), privacy: .public)")
        switch phase {
        case .active:
            guard appRemote.connectionParameters.accessToken != nil else { return }
            attemptConnect()
        case .background:
            guard appRemote.isConnected else { return }
            lastConnectionEvent = "Disconnecting — app backgrounded."
            appRemote.disconnect()
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    // MARK: - Player state (shared by the initial post-connect fetch and the ongoing subscription)

    /// Common handling for a player state obtained either from the
    /// subscription (`playerStateDidChange`) or from the one-shot fetch
    /// issued right after connecting (`getPlayerState`) — the subscription
    /// alone only pushes *future* changes, and `authorizeAndPlayURI` starts
    /// playback as part of the same handshake that establishes the
    /// connection, so without this explicit fetch, playback that began
    /// before the subscription took effect would never be seen and
    /// confirmation would hang until timeout despite music already playing.
    private func handlePlayerState(_ playerState: SPTAppRemotePlayerState) {
        // The *album* the currently playing track belongs to — preferred
        // over `contextURI` (the playback context) as the primary
        // verification signal, since it directly answers "what album is
        // playing right now" rather than "what context was this session
        // started from", which can plausibly lag during the authorization
        // handshake.
        let reportedAlbumURI = playerState.track.album.uri

        let snapshot = SpotifyAppRemotePlaybackSnapshot(
            contextTitle: playerState.contextTitle,
            contextURI: playerState.contextURI.absoluteString,
            trackName: playerState.track.name,
            trackURI: playerState.track.uri,
            albumURI: reportedAlbumURI,
            artistName: playerState.track.artist.name,
            isPaused: playerState.isPaused
        )
        let normalizedTrackURI = normalizedSpotifyURI(snapshot.trackURI)
        // Supporting evidence only — logged for corroboration, never used
        // to confirm or reject the match below.
        let corroboratedByCachedTrack = expectedTrackURIs.contains(normalizedTrackURI)

        logger.debug("Player state — album: \(reportedAlbumURI, privacy: .public), context: \(snapshot.contextURI, privacy: .public), track: \(snapshot.trackURI, privacy: .public), status: \(snapshot.isPaused ? "paused" : "playing", privacy: .public), cached-track corroboration: \(corroboratedByCachedTrack, privacy: .public)")

        // Always reflects the latest known state for display purposes (the
        // diagnostic screen, and Now Playing) — independent of whether it
        // satisfies a pending activation below. This also clears any stale
        // `.error` left over from an earlier timeout/connection hiccup once
        // real playback is confirmed.
        playbackStatus = .confirmed(snapshot)

        // Only resolve a pending activation once the reported album
        // actually matches the request it's being checked against —
        // `PlaybackRequestTracker` guarantees a stale/superseded request
        // can never be confirmed by this, and that a late-arriving but
        // genuinely matching update still is.
        if let requestID = requestTracker.currentRequestID,
           requestTracker.confirms(requestID: requestID, reportedAlbumURI: reportedAlbumURI) {
            logger.debug("Requested vs received album context matched for request \(requestID.description, privacy: .public) — confirming.")
            finishActivation(.confirmed(snapshot))
        }
    }
}

// MARK: - SPTAppRemoteDelegate

extension SpotifyAppRemoteManager: SPTAppRemoteDelegate {
    func appRemoteDidEstablishConnection(_ appRemote: SPTAppRemote) {
        logger.debug("Connection established.")
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        connectionStatus = .connected
        lastConnectionEvent = "Connected."
        resolveConnectionWaiters()

        appRemote.playerAPI?.delegate = self
        appRemote.playerAPI?.subscribe(toPlayerState: { [weak self] _, error in
            if let error {
                self?.logger.error("Player state subscription failed: \(error.localizedDescription, privacy: .public)")
            } else {
                self?.logger.debug("Player state subscription active.")
            }
        })
        applyPlaybackOptions()

        // Subscribing only pushes *future* state changes — fetch the
        // current state immediately too (also re-run on every reconnect,
        // not just the first connection, so state is reconciled after any
        // disconnect/reconnect cycle).
        appRemote.playerAPI?.getPlayerState { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.logger.error("Initial player state fetch failed: \(error.localizedDescription, privacy: .public)")
                    return
                }
                guard let playerState = result as? SPTAppRemotePlayerState else { return }
                self.logger.debug("Initial player state fetched after connecting.")
                self.handlePlayerState(playerState)
            }
        }
    }

    func appRemote(_ appRemote: SPTAppRemote, didFailConnectionAttemptWithError error: Error?) {
        let message = error?.localizedDescription ?? "Connection attempt failed."
        logger.error("Connection failed: \(message, privacy: .public)")
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        connectionStatus = .failed(message: message)
        lastConnectionEvent = "Connection attempt failed: \(message)"
        resolveConnectionWaiters()
        // A connection failure only matters to playback if something is
        // actually waiting on this connection — distinguishing connection
        // status from playback status so an unrelated/incidental failure
        // never overwrites otherwise-fine playback state.
        if isActivating {
            finishActivation(.connectionUnavailable(message: message))
        }
    }

    func appRemote(_ appRemote: SPTAppRemote, didDisconnectWithError error: Error?) {
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        if let error {
            let message = error.localizedDescription
            logger.debug("Disconnected with error: \(message, privacy: .public)")
            connectionStatus = .failed(message: message)
            lastConnectionEvent = "Disconnected with error: \(message)"
        } else {
            logger.debug("Disconnected.")
            connectionStatus = .disconnected
            // Preserves the more specific reason already recorded at the
            // `.background` call site (above) if that's what caused this —
            // only overwrite with a generic reason if none was recorded.
            if lastConnectionEvent != "Disconnecting — app backgrounded." {
                lastConnectionEvent = "Disconnected."
            }
        }
        resolveConnectionWaiters()
        // Playback itself isn't necessarily affected by our control
        // connection dropping (e.g. the ordinary disconnect when this app
        // backgrounds) — only fail a pending activation, never ambient
        // playback state.
        if isActivating {
            finishActivation(.connectionUnavailable(message: "Spotify disconnected before playback could be confirmed."))
        }
    }
}

// MARK: - SPTAppRemotePlayerStateDelegate

extension SpotifyAppRemoteManager: SPTAppRemotePlayerStateDelegate {
    func playerStateDidChange(_ playerState: SPTAppRemotePlayerState) {
        handlePlayerState(playerState)
    }
}
#endif
