import Foundation
import Observation
import SwiftUI
import os

/// Confirmed now-playing info surfaced once a "Play Album" request has
/// actually been verified as playing — not just requested.
struct NowPlayingAlbumInfo: Equatable {
    let albumTitle: String
    let artistName: String
}

/// Everything the UI needs to know about an in-flight or completed "Play
/// Album" request, independent of whichever screen triggered it.
///
/// `.rejected`, `.connectionUnavailable`, and `.unconfirmed` are
/// deliberately distinct (Phase 04B.1f): a rejection means Spotify itself
/// responded negatively (declined authorization, not installed, an
/// explicit SDK error); connection-unavailable means a direct connection
/// to Spotify couldn't be reached or was lost before anything could be
/// confirmed either way; unconfirmed means the request is still being
/// tracked and a later valid confirmation is still accepted — none of
/// these three should read to the user as the same kind of failure, and
/// only the first two are definitive.
enum AlbumPlaybackStatus: Equatable {
    case idle
    case starting
    case confirmed(NowPlayingAlbumInfo)
    /// Web API reported no active Spotify Connect device *and* (on iOS)
    /// the App Remote activation fallback also couldn't recover — on
    /// non-iOS platforms (no App Remote available at all) this is the
    /// terminal outcome for that case.
    case noActiveDevice
    case rateLimited(cooldownUntil: Date)
    case rejected(message: String)
    case connectionUnavailable(message: String)
    case unconfirmed(message: String)
}

/// Application-level, observable playback state — a single shared instance
/// (injected via `.environment()` from `MyApp`) rather than something owned
/// by any one screen, so starting playback from the Album Sleeve and
/// reading it back from the Now Playing tab both talk to the same state.
///
/// Phase 04B.1h routing: the Web API (`SpotifyService`) is always tried
/// first — it already works reliably for switching albums whenever Spotify
/// reports an active device, needs no App Remote connection at all, and is
/// already protected by the existing `SpotifyRateLimitCoordinator`. App
/// Remote's `authorizeAndPlayURI` activation is used only as a fallback,
/// and only for the one failure mode it actually solves: Spotify reporting
/// *no active device* at all (a cold start). App Remote's own connection
/// status is otherwise irrelevant to this routing decision — being
/// disconnected or still connecting is never, by itself, a reason to
/// activate Spotify.
@MainActor
@Observable
final class PlaybackManager {
    private(set) var status: AlbumPlaybackStatus = .idle
    /// Identifies the most recent `playAlbum` request — exposed so a
    /// consumer (e.g. `AlbumSleeveView`) can tell whether a given `status`
    /// change still belongs to the request *it* made, rather than to a
    /// newer one that has since superseded it.
    private(set) var currentRequestID: PlaybackRequestID?

    private let service: SpotifyService
    #if canImport(SpotifyiOS)
    private let appRemoteManager: SpotifyAppRemoteManager
    /// The normalized album URI the most recent `playAlbum` call is
    /// tracking — lets the App Remote reconciliation observer below
    /// recognize a player-state event (from a connection the user may
    /// separately have established) as corroborating evidence for
    /// *this* request, and ignore ambient Spotify activity that doesn't
    /// match anything Vinyl itself asked to play.
    private var trackingAlbumURI: String?
    #endif
    private var playTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "PlaybackManager")

    private static let webAPIConfirmationAttempts = 3
    private static let webAPIConfirmationDelayNanoseconds: UInt64 = 700_000_000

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
    /// duplicate. Returns the new request's identifier so the caller can
    /// correlate later `status` changes with *this specific* request.
    ///
    /// - Parameter expectedTrackURIs: the album's cached track URIs, if
    ///   known — passed through as supporting (non-decisive) evidence to
    ///   the App Remote fallback on iOS; see `SpotifyAppRemoteManager`.
    @discardableResult
    func playAlbum(uri: String, title: String, artistName: String, expectedTrackURIs: [String] = []) -> PlaybackRequestID {
        let requestID = PlaybackRequestID()
        guard playTask == nil else {
            // A request is already in flight — don't start a competing
            // one; report the ID of whatever is already running so the
            // caller can still correlate against it.
            return currentRequestID ?? requestID
        }

        currentRequestID = requestID
        status = .starting
        #if canImport(SpotifyiOS)
        trackingAlbumURI = normalizedSpotifyURI(uri)
        #endif
        playTask = Task { [weak self] in
            await self?.performPlayAlbum(requestID: requestID, uri: uri, title: title, artistName: artistName, expectedTrackURIs: expectedTrackURIs)
            self?.playTask = nil
        }
        return requestID
    }

    /// Dismisses a surfaced error/no-device/rate-limit status back to
    /// idle, so the Play Album button can be retried. A no-op while a
    /// request is still in flight. Deliberately leaves `currentRequestID`
    /// untouched — dismissing the visible error doesn't mean Vinyl should
    /// stop recognizing a later valid confirmation for the same request.
    func clearError() {
        guard !isStarting else { return }
        status = .idle
    }

    /// Web API first, always — it needs no App Remote connection and
    /// already handles the common case (an active device) reliably. App
    /// Remote activation is invoked only when Spotify explicitly reports
    /// no active device; rate limits, auth/network failures, and
    /// confirmation timeouts never trigger it.
    private func performPlayAlbum(requestID: PlaybackRequestID, uri: String, title: String, artistName: String, expectedTrackURIs: [String]) async {
        logger.debug("Selected playback transport: Web API (primary) for request \(requestID.description, privacy: .public).")
        do {
            try await service.startAlbumPlayback(albumURI: uri)
            logger.debug("Web API playback response: play command accepted for request \(requestID.description, privacy: .public).")
            await applyWebAPIPlaybackOptions()
            await confirmWebAPIPlayback(requestID: requestID, uri: uri, title: title, artistName: artistName)
        } catch {
            await handleWebAPIPlaybackFailure(error, requestID: requestID, uri: uri, title: title, artistName: artistName, expectedTrackURIs: expectedTrackURIs)
        }
    }

    /// Routes a Web API playback failure using `webAPIPlaybackRoutingDecision`
    /// (pure, unit-tested) — only a no-active-device report falls back to
    /// App Remote activation; rate limits, auth/network failures, and
    /// confirmation timeouts never trigger it.
    private func handleWebAPIPlaybackFailure(_ error: Error, requestID: PlaybackRequestID, uri: String, title: String, artistName: String, expectedTrackURIs: [String]) async {
        switch webAPIPlaybackRoutingDecision(for: error) {
        case .proceedToConfirmation:
            // Unreachable from this call site — only returned for a `nil`
            // error, and this function is only called with one.
            break
        case .fallBackToAppRemoteActivation:
            logger.debug("Reason for App Remote activation: Web API reported no active device (request \(requestID.description, privacy: .public)).")
            #if canImport(SpotifyiOS)
            await performPlayAlbumViaAppRemote(requestID: requestID, uri: uri, title: title, artistName: artistName, expectedTrackURIs: expectedTrackURIs)
            #else
            guard requestID == currentRequestID else { return }
            status = .noActiveDevice
            #endif
        case .rateLimited(let cooldownUntil):
            logger.debug("Web API playback response: rate-limited for request \(requestID.description, privacy: .public).")
            guard requestID == currentRequestID else { return }
            status = .rateLimited(cooldownUntil: cooldownUntil)
        case .rejected:
            logger.error("Web API playback response: failed for request \(requestID.description, privacy: .public) — \(error.localizedDescription, privacy: .public)")
            guard requestID == currentRequestID else { return }
            status = .rejected(message: "Couldn't start playback. Please try again.")
        }
    }

    /// Shuffle/repeat failures are logged only — never treated as a
    /// playback-initiation failure, matching the tolerance already applied
    /// on the App Remote transport (`SpotifyAppRemoteManager.applyPlaybackOptions`).
    private func applyWebAPIPlaybackOptions() async {
        do {
            try await service.setShuffle(false)
        } catch {
            logger.error("Web API setShuffle failed (not treated as a playback failure): \(error.localizedDescription, privacy: .public)")
        }
        do {
            try await service.setRepeatMode(.off)
        } catch {
            logger.error("Web API setRepeatMode failed (not treated as a playback failure): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Confirms playback using the existing Web API playback-state
    /// endpoint — the single confirmation path reused after *both* direct
    /// Web API playback and an App Remote activation handoff (Phase
    /// 04B.1i). Bounded (a handful of short, spaced attempts, not
    /// continuous polling) and inherently rate-limit-aware since it goes
    /// through the same `SpotifyAPIClient`/`SpotifyRateLimitCoordinator` as
    /// every other Web API call. Verifies both that something is playing
    /// *and* that it's the requested album (`context.uri`), so a stale
    /// "something is playing" read can never be mistaken for confirmation
    /// of a different album. Abandons itself immediately if a newer
    /// request has superseded this one, and never resends the play command
    /// — an unresolved result after the bounded attempts is reported as
    /// `.unconfirmed`, not retried.
    private func confirmWebAPIPlayback(requestID: PlaybackRequestID, uri: String, title: String, artistName: String) async {
        let normalizedRequestedURI = normalizedSpotifyURI(uri)

        for attempt in 1...Self.webAPIConfirmationAttempts {
            try? await Task.sleep(nanoseconds: Self.webAPIConfirmationDelayNanoseconds)
            guard requestID == currentRequestID else {
                logger.debug("Abandoning Web API confirmation for superseded request \(requestID.description, privacy: .public).")
                return
            }

            do {
                let state = try await service.fetchCurrentPlaybackState()
                logger.debug("Playback confirmation source: Web API, attempt \(attempt, privacy: .public)/\(Self.webAPIConfirmationAttempts, privacy: .public) — requested album: \(normalizedRequestedURI, privacy: .public), confirmed context: \(state?.context?.uri ?? "none", privacy: .public), isPlaying: \(state?.isPlaying ?? false, privacy: .public)")

                if webAPIConfirmsPlayback(isPlaying: state?.isPlaying ?? false, contextURI: state?.context?.uri, requestedAlbumURI: uri) {
                    status = .confirmed(NowPlayingAlbumInfo(albumTitle: title, artistName: artistName))
                    return
                }
            } catch SpotifyAPIError.rateLimitCooldown(let cooldownUntil) {
                guard requestID == currentRequestID else { return }
                status = .rateLimited(cooldownUntil: cooldownUntil)
                return
            } catch {
                logger.error("Web API confirmation check failed (attempt \(attempt, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                // Keep retrying within the bounded attempts — a transient
                // read failure shouldn't abandon confirmation early.
            }
        }

        guard requestID == currentRequestID else { return }
        logger.debug("Web API confirmation unresolved after \(Self.webAPIConfirmationAttempts, privacy: .public) attempts for request \(requestID.description, privacy: .public) — leaving trackable for a later signal (e.g. App Remote).")
        status = .unconfirmed(message: "Couldn't confirm playback started. Please try again.")
    }

    #if canImport(SpotifyiOS)
    /// One pending App Remote activation awaiting independent Web API
    /// confirmation once Vinyl returns to the foreground — see
    /// `handleScenePhaseChange`. Holding this (rather than confirming
    /// immediately) is the Phase 04B.1i fix: physical-device testing
    /// verified that App Remote's *own* player-state confirmation can
    /// simply never resolve even though Spotify already started playing,
    /// so `performPlayAlbumViaAppRemote` no longer blocks the visible
    /// `status` on it.
    private struct PendingActivation {
        let requestID: PlaybackRequestID
        let albumURI: String
        let title: String
        let artistName: String
    }
    private var pendingActivation: PendingActivation?

    /// Fallback path, used only when the Web API explicitly reports no
    /// active device — delegates to the proven App Remote activation
    /// mechanism (wake Spotify, start the album, automatic return). Does
    /// *not* block `status` on App Remote's own confirmation: that's
    /// deferred to an independent Web API check, started once Vinyl
    /// returns to the foreground (`handleScenePhaseChange`). App Remote's
    /// own confirmation (if it resolves at all) still arrives as
    /// supplementary evidence via `reconcileWithAppRemoteState`.
    private func performPlayAlbumViaAppRemote(requestID: PlaybackRequestID, uri: String, title: String, artistName: String, expectedTrackURIs: [String]) async {
        logger.debug("Reason for App Remote activation: no active device for request \(requestID.description, privacy: .public) — activation initiated.")
        pendingActivation = PendingActivation(requestID: requestID, albumURI: uri, title: title, artistName: artistName)

        let result = await appRemoteManager.playAlbum(uri: uri, expectedTrackURIs: expectedTrackURIs)
        guard requestID == currentRequestID else {
            logger.debug("Discarding App Remote activation result for superseded request \(requestID.description, privacy: .public).")
            return
        }
        logger.debug("Activation completion: App Remote result for request \(requestID.description, privacy: .public) — \(String(describing: result), privacy: .public).")

        switch appRemoteActivationHandling(for: result) {
        case .confirmedImmediately:
            logger.debug("Confirmation transport: App Remote (immediate) for request \(requestID.description, privacy: .public).")
            pendingActivation = nil
            status = .confirmed(NowPlayingAlbumInfo(albumTitle: title, artistName: artistName))
        case .rejected(let message):
            applyAppRemoteRejection(message, requestID: requestID)
        case .deferToWebAPIConfirmation:
            // Not a definitive failure — App Remote's own connection/
            // confirmation didn't resolve one way or the other, but the
            // activation request itself may well have succeeded anyway
            // (this is exactly what physical-device testing showed).
            // `pendingActivation` stays set so `handleScenePhaseChange`
            // starts the decisive, independent Web API confirmation;
            // `status` is left untouched here so no premature warning is
            // shown.
            logger.debug("App Remote activation result for request \(requestID.description, privacy: .public) was inconclusive — deferring to independent Web API confirmation.")
        case .ignorable:
            // PlaybackManager's own `playTask` guard already prevents this
            // from being reachable — nothing to surface.
            break
        }
    }

    /// Applies a definitive App Remote rejection, unless a *different*
    /// confirmation source has already confirmed this same request in the
    /// meantime (the App Remote result and the independent Web API
    /// confirmation race once `pendingActivation` is consumed; a late
    /// rejection must never downgrade an already-confirmed status — see
    /// `shouldApplyLateResult`).
    private func applyAppRemoteRejection(_ message: String, requestID: PlaybackRequestID) {
        pendingActivation = nil
        guard requestID == currentRequestID else { return }
        guard shouldApplyLateResult(currentStatus: status) else {
            logger.debug("Ignoring late App Remote rejection for request \(requestID.description, privacy: .public) — already confirmed via another transport.")
            return
        }
        status = .rejected(message: message)
    }

    /// Starts the bounded, rate-limit-aware Web API confirmation once
    /// Vinyl returns to the foreground after an App Remote activation
    /// handoff — independent of whether App Remote's own connection ever
    /// establishes. Consumes `pendingActivation` immediately so a second
    /// `.active` transition (e.g. `.active → .inactive → .active` churn)
    /// can never start a duplicate confirmation task, and discards it
    /// silently if a newer request has since superseded it.
    func handleScenePhaseChange(_ phase: ScenePhase) {
        guard phase == .active, let activation = pendingActivation else { return }
        pendingActivation = nil
        guard activation.requestID == currentRequestID else {
            logger.debug("Discarding pending activation for superseded request \(activation.requestID.description, privacy: .public) on foreground return.")
            return
        }
        logger.debug("Returned to foreground — starting independent Web API confirmation for request \(activation.requestID.description, privacy: .public).")
        Task { [weak self] in
            await self?.confirmWebAPIPlayback(requestID: activation.requestID, uri: activation.albumURI, title: activation.title, artistName: activation.artistName)
        }
    }

    /// Registers a one-shot observation of `appRemoteManager.playbackStatus`
    /// and re-registers itself after every change — the standard pattern
    /// for bridging one `@Observable` object's changes into another's state
    /// outside of a SwiftUI view body. Started once from `init` and runs
    /// for the lifetime of this manager, so an App Remote player-state
    /// event (from a connection the user may separately have, e.g. because
    /// the no-device fallback above established one) still corroborates or
    /// corrects `status` even though Web API is the primary transport.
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

    /// Keeps `status` in sync with `appRemoteManager.playbackStatus` when
    /// available — clears a stale `.rejected`/`.connectionUnavailable`/
    /// `.unconfirmed` and propagates success rather than leaving `status`
    /// stuck on a failure the user already saw while music kept playing
    /// anyway. Only reacts when the reported *album* matches what was
    /// actually requested (`trackingAlbumURI`, compared against
    /// `snapshot.albumURI` — Phase 04B.1h corrects this to compare against
    /// the track's own album URI rather than the weaker playback context
    /// URI, matching the stronger signal `SpotifyAppRemoteManager` itself
    /// already verifies against internally). Ambient Spotify activity
    /// Vinyl never asked for is ignored, and this never starts a new
    /// activation itself.
    private func reconcileWithAppRemoteState() {
        guard let trackingAlbumURI else { return }
        guard case .confirmed(let snapshot) = appRemoteManager.playbackStatus,
              normalizedSpotifyURI(snapshot.albumURI) == trackingAlbumURI else { return }
        logger.debug("Reconciled App Remote confirmation into PlaybackManager status for album URI: \(trackingAlbumURI, privacy: .public)")
        status = .confirmed(NowPlayingAlbumInfo(albumTitle: snapshot.contextTitle, artistName: snapshot.artistName))
    }
    #endif
}
