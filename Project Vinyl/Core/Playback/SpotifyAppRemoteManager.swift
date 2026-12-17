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
    /// Activation was requested (either `authorizeAndPlayURI` or
    /// `playerAPI.play`) but no player-state update has arrived yet —
    /// deliberately distinct from `.confirmed` so a successful
    /// authorization/connection is never mistaken for confirmed playback.
    case awaitingConfirmation
    case confirmed(SpotifyAppRemotePlaybackSnapshot)
    case error(message: String)
}

/// The outcome of one `playAlbum(uri:)` activation request — distinguishes
/// every failure mode callers need to show distinct, recoverable feedback
/// for, rather than a single generic failure.
enum SpotifyAppRemoteActivationResult: Equatable {
    case confirmed(SpotifyAppRemotePlaybackSnapshot)
    case spotifyNotInstalled
    case authorizationFailed(message: String)
    case connectionFailed(message: String)
    case activationFailed(message: String)
    case confirmationTimedOut
    /// Returned immediately, without starting a new attempt, when one is
    /// already in flight.
    case alreadyInFlight
}

/// Production-capable wrapper around Spotify's App Remote SDK
/// (`SPTAppRemote`) — the primary iOS playback transport, promoted from its
/// original diagnostic-only proof of concept (Phase 04B.1b) after physical-
/// device validation. Kept entirely separate from the existing Web-API-based
/// `SpotifyAuthManager`/`SpotifyService` stack:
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
@MainActor
@Observable
final class SpotifyAppRemoteManager: NSObject {
    private(set) var connectionStatus: SpotifyAppRemoteConnectionStatus = .disconnected
    private(set) var playbackStatus: SpotifyAppRemotePlaybackStatus = .idle

    /// Guards against duplicate activation requests from repeated button
    /// presses while one is already in flight.
    private(set) var isActivating = false

    private static let redirectURL = URL(string: "com.projectvinyl.app://spotify-app-remote-callback")!
    /// How long to wait for a player-state update confirming the requested
    /// album before giving up and reporting `.confirmationTimedOut`.
    /// Deliberately generous: a cold Spotify launch (process start +
    /// authorization handshake + handoff back to this app) can legitimately
    /// take much longer than a simple network request.
    private static let confirmationTimeout: UInt64 = 20_000_000_000

    private let configuration: SPTConfiguration
    private let appRemote: SPTAppRemote
    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "SpotifyAppRemoteManager")

    /// The album URI the in-flight activation is waiting to see confirmed —
    /// `handlePlayerState` only resolves the pending continuation when its
    /// reported context matches this, so a stray/stale player-state update
    /// can never be mistaken for confirmation of *this* request.
    private var pendingActivationURI: String?
    private var activationContinuation: CheckedContinuation<SpotifyAppRemoteActivationResult, Never>?
    private var activationTimeoutTask: Task<Void, Never>?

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
    /// actually playing — mirrors the two documented App Remote paths: wake
    /// + authorize when not yet connected, or a direct player command when
    /// already connected. Never called automatically — only in response to
    /// explicit user interaction (the Play Album button, or the diagnostic
    /// screen's test button).
    @discardableResult
    func playAlbum(uri: String) async -> SpotifyAppRemoteActivationResult {
        guard !isActivating else {
            logger.debug("Ignored activation request — one is already in flight.")
            return .alreadyInFlight
        }
        guard !uri.isEmpty else { return .activationFailed(message: "No album URI provided.") }

        isActivating = true
        playbackStatus = .awaitingConfirmation
        pendingActivationURI = uri
        // Album URIs are public Spotify catalog identifiers, not
        // credentials — safe to log in full, unlike the access token below.
        logger.debug("Spotify activation requested for album URI: \(uri, privacy: .public)")

        return await withCheckedContinuation { continuation in
            self.activationContinuation = continuation
            self.startActivationTimeout()

            if self.appRemote.isConnected {
                self.logger.debug("Already connected — issuing direct player.play command.")
                self.appRemote.playerAPI?.play(uri) { [weak self] _, error in
                    Task { @MainActor in
                        guard let self else { return }
                        if let error {
                            self.logger.error("Play command failed: \(error.localizedDescription, privacy: .public)")
                            self.finishActivation(.activationFailed(message: "Couldn't start playback. Please try again."))
                        } else {
                            self.logger.debug("Play command acknowledged — awaiting player-state confirmation.")
                            self.applyPlaybackOptions()
                            // Resolved by `handlePlayerState` once the
                            // requested album is confirmed, or by the
                            // timeout above.
                        }
                    }
                }
            } else {
                self.logger.debug("Not connected — using authorizeAndPlayURI to activate Spotify.")
                self.connectionStatus = .connecting
                self.appRemote.authorizeAndPlayURI(uri) { [weak self] spotifyInstalled in
                    Task { @MainActor in
                        guard let self else { return }
                        self.logger.debug("authorizeAndPlayURI completion handler fired (spotifyInstalled: \(spotifyInstalled, privacy: .public)).")
                        // Per the SDK: this only confirms Spotify could be
                        // launched to attempt authorization — not that
                        // authorization or playback actually succeeded. Real
                        // confirmation comes from the delegate/player-state
                        // callbacks below.
                        if !spotifyInstalled {
                            self.logger.error("Spotify is not installed — cannot activate.")
                            self.connectionStatus = .failed(message: "Spotify isn't installed on this device.")
                            self.finishActivation(.spotifyNotInstalled)
                        }
                    }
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

    private func startActivationTimeout() {
        activationTimeoutTask?.cancel()
        activationTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.confirmationTimeout)
            guard let self, !Task.isCancelled else { return }
            self.logger.error("Playback confirmation timed out.")
            self.finishActivation(.confirmationTimedOut)
        }
    }

    /// Resolves the in-flight activation exactly once, however it ends —
    /// confirmed, a specific failure, or timeout — and clears all
    /// activation-local state so the next `playAlbum` call starts clean.
    /// Deliberately does *not* clear `pendingActivationURI` on failure/
    /// timeout paths that aren't a fresh request superseding it — a
    /// confirmation that arrives late (after the timeout already gave up)
    /// must still be recognized and propagated rather than discarded; see
    /// `handlePlayerState`.
    private func finishActivation(_ result: SpotifyAppRemoteActivationResult) {
        activationTimeoutTask?.cancel()
        activationTimeoutTask = nil
        isActivating = false
        if case .confirmed = result {
            pendingActivationURI = nil
        }
        guard let continuation = activationContinuation else { return }
        activationContinuation = nil
        logger.debug("Activation finished: \(String(describing: result), privacy: .public)")
        continuation.resume(returning: result)
    }

    // MARK: - Connection (shared by first-time authorization and reconnects)

    /// Centralizes every `appRemote.connect()` call site — `.onOpenURL` and
    /// the scene-phase handler can both race to reconnect during the exact
    /// same Spotify handoff window; without this guard, a second redundant
    /// connection attempt can fail (e.g. "already connecting") even while
    /// the first one is succeeding, and that spurious failure was being
    /// surfaced to the user as a playback error despite music playing fine.
    private func attemptConnect() {
        guard !appRemote.isConnected, connectionStatus != .connecting else {
            logger.debug("Skipped redundant connect() — already connected or connecting.")
            return
        }
        connectionStatus = .connecting
        appRemote.connect()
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
                playbackStatus = .error(message: message)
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
                playbackStatus = .error(message: errorDescription)
                finishActivation(.authorizationFailed(message: errorDescription))
            }
        }
        return true
    }

    // MARK: - Scene lifecycle

    /// Driven by the app's `scenePhase`, per the SDK's documented
    /// connection-handling guidance — reconnects an already-authorized
    /// session on foreground, disconnects on background. Never initiates
    /// authorization or playback by itself.
    func handleScenePhaseChange(_ phase: ScenePhase) {
        logger.debug("Scene phase changed: \(String(describing: phase), privacy: .public)")
        switch phase {
        case .active:
            guard appRemote.connectionParameters.accessToken != nil else { return }
            attemptConnect()
        case .background:
            guard appRemote.isConnected else { return }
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
        let snapshot = SpotifyAppRemotePlaybackSnapshot(
            contextTitle: playerState.contextTitle,
            contextURI: playerState.contextURI.absoluteString,
            trackName: playerState.track.name,
            trackURI: playerState.track.uri,
            artistName: playerState.track.artist.name,
            isPaused: playerState.isPaused
        )
        logger.debug("Player state — context: \(snapshot.contextURI, privacy: .public), track: \(snapshot.trackURI, privacy: .public), status: \(snapshot.isPaused ? "paused" : "playing", privacy: .public)")

        // Always reflects the latest known state for display purposes (the
        // diagnostic screen, and Now Playing) — independent of whether it
        // satisfies a pending activation below. This also clears any stale
        // `.error` left over from an earlier timeout/connection hiccup once
        // real playback is confirmed.
        playbackStatus = .confirmed(snapshot)

        // Only resolve a pending activation once the reported context
        // actually matches the album that was requested — a stray update
        // (e.g. ambient Spotify activity, or stale state right as the
        // connection was established) must never be mistaken for
        // confirmation of *this* request. A match here can legitimately
        // arrive after `finishActivation(.confirmationTimedOut)` already
        // resolved the awaited call — `pendingActivationURI` is
        // deliberately preserved through a timeout (see `finishActivation`)
        // so this late-but-correct confirmation is still recognized rather
        // than discarded, and no new activation is started to "retry" it.
        if let pendingActivationURI, snapshot.contextURI == pendingActivationURI {
            finishActivation(.confirmed(snapshot))
        }
    }
}

// MARK: - SPTAppRemoteDelegate

extension SpotifyAppRemoteManager: SPTAppRemoteDelegate {
    func appRemoteDidEstablishConnection(_ appRemote: SPTAppRemote) {
        logger.debug("Connection established.")
        connectionStatus = .connected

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
        connectionStatus = .failed(message: message)
        // A connection failure only matters to playback if something is
        // actually waiting on this connection — distinguishing connection
        // status from playback status so an unrelated/incidental failure
        // (e.g. a redundant attempt losing a race to one that's already
        // succeeding) never overwrites otherwise-fine playback state.
        if isActivating {
            playbackStatus = .error(message: message)
            finishActivation(.connectionFailed(message: message))
        }
    }

    func appRemote(_ appRemote: SPTAppRemote, didDisconnectWithError error: Error?) {
        if let error {
            let message = error.localizedDescription
            logger.debug("Disconnected with error: \(message, privacy: .public)")
            connectionStatus = .failed(message: message)
        } else {
            logger.debug("Disconnected.")
            connectionStatus = .disconnected
        }
        // Playback itself isn't necessarily affected by our control
        // connection dropping (e.g. the ordinary disconnect when this app
        // backgrounds) — only fail a pending activation, never ambient
        // playback state.
        if isActivating {
            playbackStatus = .error(message: "Spotify disconnected before playback could be confirmed.")
            finishActivation(.connectionFailed(message: "Spotify disconnected before playback could be confirmed."))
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
