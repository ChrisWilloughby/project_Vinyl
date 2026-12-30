import Foundation
import Observation
import SwiftUI
import os

/// Minimal, persistence-independent snapshot of one cached track — passed
/// into `playAlbum` so a confirmed Web API or App Remote result can be
/// enriched with disc/track position and duration without `PlaybackManager`
/// depending on SwiftData or `CollectionRepository` directly. Callers build
/// this from already-cached `CachedTrack` rows — never a dedicated fetch.
struct PlaybackTrackReference: Equatable {
    let id: String
    let uri: String
    let title: String
    let durationMs: Int
    let discNumber: Int
    let trackNumber: Int
}

/// Confirmed now-playing info surfaced once a "Play Album" request has
/// actually been verified as playing — not just requested. Album-level
/// fields are always known (supplied by the caller at request time); track-
/// level fields are filled in from whichever transport confirmed playback
/// and may be partial — e.g. `discNumber`/`trackNumber` are only available
/// when the playing track can be matched against the cached track listing
/// passed into `playAlbum`.
struct NowPlayingAlbumInfo: Equatable {
    let albumID: String
    let albumURI: String
    let albumTitle: String
    let artistName: String
    let artworkURL: URL?
    let trackID: String?
    let trackTitle: String?
    let trackDurationMs: Int?
    let playbackPositionMs: Int?
    let isPlaying: Bool
    let discNumber: Int?
    let trackNumber: Int?

    init(
        albumID: String = "",
        albumURI: String = "",
        albumTitle: String,
        artistName: String,
        artworkURL: URL? = nil,
        trackID: String? = nil,
        trackTitle: String? = nil,
        trackDurationMs: Int? = nil,
        playbackPositionMs: Int? = nil,
        isPlaying: Bool = true,
        discNumber: Int? = nil,
        trackNumber: Int? = nil
    ) {
        self.albumID = albumID
        self.albumURI = albumURI
        self.albumTitle = albumTitle
        self.artistName = artistName
        self.artworkURL = artworkURL
        self.trackID = trackID
        self.trackTitle = trackTitle
        self.trackDurationMs = trackDurationMs
        self.playbackPositionMs = playbackPositionMs
        self.isPlaying = isPlaying
        self.discNumber = discNumber
        self.trackNumber = trackNumber
    }
}

/// Everything one `playAlbum` call needs threaded through both the Web API
/// and App Remote confirmation paths so a confirmed `NowPlayingAlbumInfo`
/// can be built without re-fetching anything already known at request time.
private struct PlaybackRequestContext {
    let albumID: String
    let albumURI: String
    let albumTitle: String
    let artistName: String
    let artworkURL: URL?
    let expectedTracks: [PlaybackTrackReference]

    /// Resolves disc/track position (and, as a fallback, title/duration) for
    /// a playing track identified by its Spotify track ID — `nil` if it
    /// can't be matched against the cached listing passed in at request
    /// time (e.g. an album whose details were never fetched).
    func expectedTrack(forID trackID: String?) -> PlaybackTrackReference? {
        guard let trackID else { return nil }
        return expectedTracks.first { $0.id == trackID }
    }
}

/// One pause/resume/skip command `PlaybackManager` can issue once a session
/// is confirmed — distinct from `playAlbum`, which starts a whole new
/// album rather than controlling the one already playing.
private enum PlaybackControlAction: Equatable {
    case pause
    case resume
    case previousTrack
    case nextTrack
}

/// Short, diagnostics-only label for why a Web API control command failed —
/// factored out so pause/resume log lines read as "no active device" or
/// "rate limited" rather than a full `localizedDescription` sentence.
/// Logging only; never used to make a routing decision (see
/// `webAPIPlaybackRoutingDecision`, which already owns that for `playAlbum`).
private func spotifyAPIErrorReason(_ error: Error) -> String {
    switch error {
    case SpotifyAPIError.noActiveDevice:
        return "no active device"
    case SpotifyAPIError.rateLimitCooldown:
        return "rate limited"
    case SpotifyAPIError.notAuthorized:
        return "not authorized"
    case SpotifyAPIError.restricted(_, _, let reason, _):
        return "restricted\(reason.map { " (\($0))" } ?? "")"
    case SpotifyAPIError.httpError(let status, _, _):
        return "HTTP error \(status)"
    case SpotifyAPIError.transportError:
        return "transport error"
    case SpotifyAPIError.decodingFailed:
        return "decoding failed"
    case SpotifyAPIError.invalidResponse:
        return "invalid response"
    default:
        return "unknown"
    }
}

/// A neutral snapshot of playback Spotify reports happening outside the
/// album Vinyl most recently confirmed — surfaced by live synchronization
/// (Phase 04B.2c) so Now Playing never keeps displaying a stale album's
/// artwork/metadata as though it still matched once Spotify reports
/// playback elsewhere. Deliberately carries no album-level fields (artwork,
/// album title) since none can be trusted to belong to whatever this
/// context actually is.
struct ExternalPlaybackSnapshot: Equatable {
    let contextURI: String?
    let trackTitle: String?
    let isPlaying: Bool
}

/// What Now Playing should actually render — derived from `PlaybackManager`'s
/// own state rather than read off `status` directly, since the last
/// *confirmed* album must keep displaying while a newer request is still in
/// flight (see `PlaybackManager.lastConfirmedInfo`).
enum NowPlayingDisplayState: Equatable {
    case empty
    case awaitingConfirmation
    case confirmed(NowPlayingAlbumInfo)
    /// Spotify is confirmed (via live synchronization) to be playing
    /// outside the album Vinyl last confirmed — see `ExternalPlaybackSnapshot`.
    case external(ExternalPlaybackSnapshot)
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

#if DEBUG
/// One structured snapshot of a scheduled-synchronization response's
/// completion/reconciliation-relevant fields — Phase 04B.2e.1a/04B.2e.1b
/// diagnostic instrumentation only, investigating actual Spotify
/// end-of-album behavior ahead of implementing any completion heuristic.
/// Never read by any production decision, and compiles out entirely in
/// RELEASE.
///
/// `reportedAlbumID`/`reportedAlbumTitle`/`reportedArtist` come from the
/// *track's own* embedded album (`SpotifyPlaybackItem.album`) — distinct
/// from `contextURI` (the *playback* context, e.g. what the session was
/// started from). Production code (`playbackSyncOutcome`) still decides
/// album identity from `contextURI` alone; these extra fields exist only
/// so a human reading the log can see when the two disagree (Phase
/// 04B.2e.1b §2).
private struct AlbumCompletionDiagnosticSnapshot: CustomStringConvertible {
    /// The HTTP status of the request that produced this snapshot — `nil`
    /// only when no request was actually sent (an active rate-limit
    /// cooldown short-circuits before dispatch; see `requestFailed`'s own
    /// caller).
    let httpStatus: Int?
    let contextURI: String?
    let trackID: String?
    let trackTitle: String?
    /// e.g. `"7 of 12"` — `nil` whenever the reported track can't be
    /// resolved against the cached album listing at all.
    let trackPosition: String?
    /// `nil` means "unknown" (no cached listing, or the track's position
    /// couldn't be resolved) — never conflated with "not last", mirroring
    /// `isFinalTrackInAlbum`'s own meaning for `nil`.
    let isFinalTrack: Bool?
    let reportedAlbumID: String?
    let reportedAlbumTitle: String?
    let reportedArtist: String?
    /// Spotify's `currently_playing_type` (`"track"`, `"episode"`, `"ad"`,
    /// `"unknown"`) — surfaces playback items `playbackSyncOutcome` was
    /// never designed to classify.
    let currentlyPlayingType: String?
    let progressMs: Int?
    let trackDurationMs: Int?
    let isPlaying: Bool

    var description: String {
        "httpStatus=\(httpStatus.map(String.init) ?? "n/a") context=\(contextURI ?? "none") track=\(trackID ?? "none") trackTitle=\(trackTitle ?? "none") position=\(trackPosition ?? "unknown") isFinalTrack=\(isFinalTrack.map(String.init) ?? "unknown") reportedAlbum=\(reportedAlbumID ?? "none") (\(reportedAlbumTitle ?? "none")) reportedArtist=\(reportedArtist ?? "none") itemType=\(currentlyPlayingType ?? "unknown") progressMs=\(progressMs.map(String.init) ?? "none") durationMs=\(trackDurationMs.map(String.init) ?? "none") isPlaying=\(isPlaying)"
    }
}

/// One scheduled-synchronization event worth logging for the natural-
/// completion investigation — a successful sample, an empty response
/// (HTTP 204 — Spotify reported nothing currently playing at all), or a
/// failed fetch (auth, network, rate limit, or a 2xx body that failed to
/// decode).
private enum AlbumCompletionDiagnosticEvent {
    case sample(SpotifyPlaybackState)
    case emptyResponse
    case requestFailed(reason: String)
}
#endif

@MainActor
@Observable
final class PlaybackManager {
    private(set) var status: AlbumPlaybackStatus = .idle {
        didSet {
            // The single point where a new confirmation is captured — every
            // confirmation path (Web API, App Remote activation, App Remote
            // reconciliation, scheduled synchronization) sets `status`
            // rather than this directly, so Now Playing always has the
            // latest confirmed album/track even after `status` itself has
            // since moved on to a newer, not-yet-confirmed request.
            if case .confirmed(let info) = status {
                lastConfirmedInfo = info
                // Anchors `secondsUntilExpectedTrackEnd`'s elapsed-time
                // projection — recorded every time a fresh position is
                // confirmed, from whichever source (Web API, controls, or
                // periodic synchronization).
                lastKnownPlaybackTimestamp = Date()
                // Phase 04B.2e.2a.1: cleared here — once a request is
                // actually confirmed — rather than the instant `playAlbum`
                // is called, so Now Playing keeps showing "Playing
                // Elsewhere" for the whole in-flight window of reclaiming
                // playback, instead of falling through to a stale
                // `lastConfirmedInfo` that no longer describes anything
                // actually playing. See `resolvedNowPlayingDisplayState`.
                externalPlayback = nil
                ensureSyncLoopRunning()
            }
        }
    }
    /// Identifies the most recent `playAlbum` request — exposed so a
    /// consumer (e.g. `AlbumSleeveView`) can tell whether a given `status`
    /// change still belongs to the request *it* made, rather than to a
    /// newer one that has since superseded it.
    private(set) var currentRequestID: PlaybackRequestID?

    /// The most recently *confirmed* playback snapshot, independent of
    /// `status` — Now Playing reads this (via `nowPlayingDisplayState`)
    /// rather than `status` directly, so starting a new album never blanks
    /// or replaces what's displayed until the new request is itself
    /// confirmed.
    private(set) var lastConfirmedInfo: NowPlayingAlbumInfo?

    /// Set by live synchronization (Phase 04B.2c) whenever Spotify reports
    /// playback outside the album in `lastConfirmedInfo` — `nowPlayingDisplayState`
    /// prefers this over `lastConfirmedInfo` whenever it's non-nil, so Now
    /// Playing never keeps showing a stale album as though it still
    /// matched. Cleared the moment synchronization next observes playback
    /// back within the confirmed album, and whenever a brand-new
    /// `playAlbum` request begins.
    private(set) var externalPlayback: ExternalPlaybackSnapshot?

    /// The confirmed album's complete cached track listing, as supplied to
    /// the current (or most recently confirmed) `playAlbum` call — exposed
    /// so Now Playing can lay out the album-level progress timeline (Phase
    /// 04B.2d) without `PlaybackManager` taking on any SwiftUI/presentation
    /// responsibility of its own. Empty whenever no track listing was known
    /// at request time (e.g. an album whose details were never fetched) —
    /// callers must treat that as "unavailable", never fabricate a
    /// timeline from it.
    var currentAlbumTracks: [PlaybackTrackReference] {
        lastRequestContext?.expectedTracks ?? []
    }

    /// Anchor for Phase 04B.2d's local position projection — the playback
    /// position `lastConfirmedInfo` reported, paired with the wall-clock
    /// time it was confirmed at. `nil` whenever no position has ever been
    /// confirmed (e.g. nothing has played yet).
    var playbackPositionAnchor: PlaybackPositionAnchor? {
        guard let lastConfirmedInfo, let positionMs = lastConfirmedInfo.playbackPositionMs, let lastKnownPlaybackTimestamp else {
            return nil
        }
        return PlaybackPositionAnchor(
            positionMs: positionMs,
            timestamp: lastKnownPlaybackTimestamp,
            isPlaying: lastConfirmedInfo.isPlaying,
            trackDurationMs: lastConfirmedInfo.trackDurationMs
        )
    }

    private let service: SpotifyService
    /// The most recent `playAlbum` request's full context — lets a control
    /// command's reconciliation resolve disc/track position from the cached
    /// track listing (see `applyReconciledState`), and (on iOS) lets the App
    /// Remote reconciliation observer below recognize a player-state event
    /// (from a connection the user may separately have established) as
    /// corroborating evidence for *this* request (by comparing album URIs),
    /// ignoring ambient Spotify activity that doesn't match anything Vinyl
    /// itself asked to play.
    private var lastRequestContext: PlaybackRequestContext?
    #if canImport(SpotifyiOS)
    private let appRemoteManager: SpotifyAppRemoteManager
    #endif
    private var playTask: Task<Void, Never>?
    /// A pause/resume/skip command currently in flight (including its
    /// post-command reconciliation) — guards `canUseControls` so a second
    /// control tap can never overlap the first and produce inconsistent
    /// playback state.
    private var controlTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "PlaybackManager")

    private static let webAPIConfirmationAttempts = 3
    private static let webAPIConfirmationDelayNanoseconds: UInt64 = 700_000_000
    private static let controlReconciliationAttempts = 2
    private static let controlReconciliationDelayNanoseconds: UInt64 = 400_000_000
    private static let syncMinimumDelaySeconds: TimeInterval = 2
    private static let syncTrackEndBufferSeconds: TimeInterval = 1.5

    // MARK: - Live synchronization (Phase 04B.2c)

    /// The single recurring synchronization loop — started the first time a
    /// request is confirmed, suspended while backgrounded, cancelled when a
    /// new `playAlbum` request supersedes the session it was tracking.
    /// `ensureSyncLoopRunning`/`restartSyncLoop`/`stopSyncLoop` are the only
    /// places that touch this, so at most one loop is ever running.
    private var syncLoopTask: Task<Void, Never>?
    /// Incremented every time the loop is (re)started or stopped — lets a
    /// loop iteration that notices its own cancellation after the fact
    /// decide (via `shouldClearSyncLoopTask`) whether it's still the
    /// current loop before clearing `syncLoopTask`, so a stale loop can
    /// never nil out a newer one's task handle.
    private var syncGeneration = 0
    /// Re-anchored every time authoritative Web API state arrives
    /// (confirmation, control reconciliation, or scheduled synchronization —
    /// every path that sets `status = .confirmed` goes through the same
    /// `didSet`). `private(set)` so `playbackPositionAnchor` (Phase 04B.2d)
    /// can expose it for local position projection without any consumer
    /// mutating it directly.
    private(set) var lastKnownPlaybackTimestamp: Date?
    /// Which primary destination is currently visible — fed by
    /// `updateVisibleScreen`, called from `VinylAppShell` on tab-selection
    /// change (all three destinations stay mounted simultaneously, so this
    /// can't be derived from any view's own appear/disappear lifecycle).
    private var visibleScreen: PlaybackSyncVisibleScreen = .other

    #if DEBUG
    /// The last scheduled-synchronization sample observed with its track
    /// confirmed playing and provably the album's last — retained only to
    /// detect and label the transition *away* from that state on a later
    /// sync tick, however it resolves (a fresh sample, an empty response,
    /// or a failed fetch). Phase 04B.2e.1a diagnostic instrumentation only
    /// — read and written exclusively by `logAlbumCompletionDiagnostics`,
    /// never by any production decision, and compiles out entirely in
    /// RELEASE.
    private var lastFinalTrackPlayingDiagnosticSnapshot: AlbumCompletionDiagnosticSnapshot?
    private let completionDiagnosticsLogger = Logger(subsystem: "com.projectvinyl.app", category: "AlbumCompletionDiagnostics")
    #endif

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

    /// What the Now Playing screen should render right now: the last
    /// confirmed album/track if one exists (even while a newer, not-yet-
    /// confirmed request is in flight), otherwise whether a first-ever
    /// confirmation is still pending or nothing has been requested at all.
    var nowPlayingDisplayState: NowPlayingDisplayState {
        resolvedNowPlayingDisplayState(externalPlayback: externalPlayback, lastConfirmedInfo: lastConfirmedInfo, status: status)
    }

    /// Whether `status` is `.confirmed` for the current request right now —
    /// *not* whether `playTask` has physically finished running (see
    /// `canUseControls`'s Phase 04B.2b.1 fix for why those two can diverge).
    /// Every path that sets `status = .confirmed` already checks it's doing
    /// so for `currentRequestID`, so this is always accurate for whichever
    /// request is most recent — including a paused one.
    private var isCurrentRequestConfirmed: Bool {
        if case .confirmed = status { return true }
        return false
    }

    /// Whether a pause/resume/skip command can be issued right now —
    /// requires the *current* request to be confirmed (see
    /// `isCurrentRequestConfirmed`) and no other control command
    /// (`controlTask`) already in flight. The Now Playing controls are
    /// disabled whenever this is `false`.
    var canUseControls: Bool {
        // While Spotify is reporting playback outside the confirmed album,
        // there's no reliable album/track context left to act on — e.g.
        // `canSkipToNext`'s album-boundary check would still be evaluating
        // against the *previous* album's cached track listing. Controls
        // stay disabled until synchronization next reconciles within-album
        // playback (or a new `playAlbum` request starts a fresh session).
        // Folded into `canUsePlaybackControls` itself (Phase 04B.2e.2a.1)
        // so this external-playback guard is directly testable alongside
        // the rest of the control-availability rule.
        canUsePlaybackControls(isCurrentRequestConfirmed: isCurrentRequestConfirmed, isControlInFlight: controlTask != nil, isExternalPlaybackActive: externalPlayback != nil)
    }

    /// Whether the next-track control is safe to use — `false` only when
    /// the currently confirmed track is provably the cached album listing's
    /// last track, so the command can never advance Spotify past the album
    /// boundary into unrelated content. Unknown boundaries (no cached track
    /// listing, or the track's position wasn't resolved) default to
    /// enabled, consistent with `isFinalTrackInAlbum`'s `nil` meaning
    /// "unknown" rather than "not last".
    var canSkipToNext: Bool {
        canSkipToNextTrack(
            canUseControls: canUseControls,
            discNumber: lastConfirmedInfo?.discNumber,
            trackNumber: lastConfirmedInfo?.trackNumber,
            tracks: lastRequestContext?.expectedTracks ?? []
        )
    }

    /// Whether the previous-track control is safe to use. Unlike
    /// `canSkipToNext`, this is never disabled at the album's first track —
    /// Spotify's own previous-track command restarts the current track
    /// rather than leaving the album context, so there's no equivalent risk
    /// of advancing into unrelated content (see `isFirstTrackInAlbum`,
    /// tracked but not used to gate this).
    var canSkipToPrevious: Bool {
        canUseControls
    }

    /// Starts playback of an album's full tracklist from its first track,
    /// with shuffle and repeat off, then verifies it's actually playing
    /// before reporting success. Only ever called in response to explicit
    /// user interaction (the Play Album button) — a request already in
    /// flight absorbs any repeated button presses rather than firing a
    /// duplicate. Returns the new request's identifier so the caller can
    /// correlate later `status` changes with *this specific* request.
    ///
    /// - Parameters:
    ///   - albumID: the album's Spotify ID — carried through into a
    ///     confirmed `NowPlayingAlbumInfo`, never used to make another
    ///     request.
    ///   - artworkURL: the album's already-cached artwork URL, if any.
    ///   - expectedTracks: the album's cached track listing, if known —
    ///     passed through as supporting (non-decisive) evidence to the App
    ///     Remote fallback on iOS (see `SpotifyAppRemoteManager`), and used
    ///     to resolve a confirmed track's disc/track position and
    ///     duration without any extra request.
    @discardableResult
    func playAlbum(
        albumID: String,
        uri: String,
        title: String,
        artistName: String,
        artworkURL: URL?,
        expectedTracks: [PlaybackTrackReference] = []
    ) -> PlaybackRequestID {
        let requestID = PlaybackRequestID()
        guard playTask == nil else {
            // A request is already in flight — don't start a competing
            // one; report the ID of whatever is already running so the
            // caller can still correlate against it.
            logger.debug("playAlbum dispatch source: ignored — a playTask is already in flight for request \(self.currentRequestID?.description ?? "?", privacy: .public).")
            return currentRequestID ?? requestID
        }
        guard !isPlaybackRequestBlockedAsReplay(requestedAlbumURI: uri, lastConfirmedAlbumURI: lastConfirmedInfo?.albumURI, isExternalPlaybackActive: externalPlayback != nil) else {
            // Phase 04B.2b.1 fix: the Album Sleeve's "Play Album" button is
            // never disabled once a session is already confirmed (so the
            // user can still reach it by browsing back to it) — without
            // this guard, tapping it again replayed the already-playing
            // album from its first track, including a second, unnecessary
            // Spotify application handoff if the active device had since
            // gone idle. Pause/resume/skip belong to the dedicated
            // controls instead.
            //
            // Phase 04B.2c addition, now shared with the Album Sleeve's
            // button itself via `isPlaybackRequestBlockedAsReplay` (Phase
            // 04B.2e.2a.1 fix): this no-op guard is skipped entirely once
            // live synchronization has flagged playback as external
            // (`externalPlayback != nil`) — `lastConfirmedInfo.albumURI`
            // still names the album Vinyl last confirmed, but Spotify has
            // since drifted elsewhere, so treating a fresh tap as a replay
            // would leave the button permanently inert for that album.
            logger.debug("playAlbum dispatch source: ignored — requested album matches the already-confirmed current request \(self.currentRequestID?.description ?? "?", privacy: .public); use pause/resume/skip controls instead.")
            return currentRequestID ?? requestID
        }

        let context = PlaybackRequestContext(
            albumID: albumID,
            albumURI: uri,
            albumTitle: title,
            artistName: artistName,
            artworkURL: artworkURL,
            expectedTracks: expectedTracks
        )

        currentRequestID = requestID
        status = .starting
        lastRequestContext = context
        // `externalPlayback` is deliberately left untouched here (Phase
        // 04B.2e.2a.1 fix) — it's only cleared once *this* request is
        // itself confirmed (see `status`'s `didSet`), so Now Playing keeps
        // accurately showing "Playing Elsewhere" for the whole in-flight
        // window of reclaiming playback, and — if this request fails —
        // continues to afterward, rather than ever showing a stale,
        // no-longer-accurate `lastConfirmedInfo` in between.
        // A new request supersedes whatever the sync loop was tracking —
        // it will restart on its own once this request is confirmed (see
        // `status`'s `didSet`), against the new request's own context.
        stopSyncLoop()
        logger.debug("playTask created for request \(requestID.description, privacy: .public).")
        playTask = Task { [weak self] in
            await self?.performPlayAlbum(requestID: requestID, context: context)
            self?.logger.debug("playTask completed for request \(requestID.description, privacy: .public).")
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

    // MARK: - Playback controls (Phase 04B.2b)

    /// Pauses playback on whatever device is currently active. Needs no App
    /// Remote connection — goes through the Web API only, same as every
    /// other control here.
    func pause() {
        logger.debug("Button action received: pause — currentRequestID: \(self.currentRequestID?.description ?? "none", privacy: .public), canUseControls: \(self.canUseControls, privacy: .public), lastConfirmedInfo.isPlaying: \(self.lastConfirmedInfo?.isPlaying.description ?? "nil", privacy: .public), outstanding App Remote activation: \(self.outstandingAppRemoteActivationDescription, privacy: .public).")
        performControl(.pause)
    }

    /// Resumes playback of the current context/track — a bare `PUT
    /// /me/player/play` with no body, distinct from `playAlbum`'s version
    /// (which also supplies `context_uri`/`offset` to start a specific
    /// album from its first track).
    func resume() {
        logger.debug("Button action received: resume — currentRequestID: \(self.currentRequestID?.description ?? "none", privacy: .public), canUseControls: \(self.canUseControls, privacy: .public), lastConfirmedInfo.isPlaying: \(self.lastConfirmedInfo?.isPlaying.description ?? "nil", privacy: .public), outstanding App Remote activation: \(self.outstandingAppRemoteActivationDescription, privacy: .public).")
        performControl(.resume)
    }

    /// Skips to the previous track. Always available whenever controls are
    /// usable at all — see `canSkipToPrevious`.
    func skipToPrevious() {
        guard canSkipToPrevious else { return }
        performControl(.previousTrack)
    }

    /// Skips to the next track — a no-op (rather than issuing the command)
    /// when the currently confirmed track is provably the album's last, so
    /// this control can never intentionally advance Spotify past the album
    /// boundary into unrelated content. See `canSkipToNext`.
    func skipToNext() {
        guard canSkipToNext else { return }
        performControl(.nextTrack)
    }

    /// Dispatches one control command, guarded by `canUseControls` so a
    /// command can never fire while an album switch or another control
    /// command is already in flight. Captures `currentRequestID` at
    /// dispatch time (not whenever its reconciliation eventually resolves)
    /// so a late reconciliation can detect that a *different* album has
    /// since been requested and discard itself rather than overwriting that
    /// newer album's confirmed state — the same staleness pattern
    /// `confirmWebAPIPlayback` already uses.
    private func performControl(_ action: PlaybackControlAction) {
        guard let requestID = currentRequestID else {
            logger.debug("Playback command dispatch source: \(String(describing: action), privacy: .public) ignored — no current request to control.")
            return
        }
        guard canUseControls else {
            logger.debug("Playback command dispatch source: \(String(describing: action), privacy: .public) ignored for request \(requestID.description, privacy: .public) — disabled reason: \(self.controlUnavailableReason, privacy: .public).")
            return
        }

        logger.debug("controlTask created for \(String(describing: action), privacy: .public) (request \(requestID.description, privacy: .public)).")
        controlTask = Task { [weak self] in
            let commandSucceeded = await self?.executeControl(action, requestID: requestID) ?? false
            // Deliberately distinct from "command succeeded" above — this
            // marks only that the task itself finished running (success or
            // failure), so a diagnostics reader can never mistake "the
            // control task completed" for "the command actually worked".
            self?.logger.debug("controlTask completed for \(String(describing: action), privacy: .public) (request \(requestID.description, privacy: .public)) — command \(commandSucceeded ? "succeeded" : "failed", privacy: .public).")
            self?.controlTask = nil
        }
    }

    /// Whether an App Remote activation begun by a prior `playAlbum` call
    /// is still awaiting its outcome (see `performPlayAlbumViaAppRemote`/
    /// `handleScenePhaseChange`) — diagnostic logging visibility only,
    /// never read by any routing decision.
    private var outstandingAppRemoteActivationDescription: String {
        #if canImport(SpotifyiOS)
        return pendingActivation != nil ? "pending" : "none"
        #else
        return "n/a (no App Remote on this platform)"
        #endif
    }

    /// Human-readable reason `canUseControls` is currently `false` — DEBUG
    /// logging visibility only (see `performControl`), never shown in the
    /// production UI.
    private var controlUnavailableReason: String {
        if controlTask != nil { return "another control command is already in flight" }
        if !isCurrentRequestConfirmed { return "current request isn't confirmed yet" }
        return "unknown"
    }

    /// Issues the Web API command for one control action. Deliberately no
    /// App Remote fallback and no surfaced `status` change on failure — a
    /// control command failing (a transient network blip, a rate limit, or
    /// Spotify reporting no active device) must never trigger a visible
    /// Spotify handoff or a disruptive alert; the last confirmed state
    /// simply keeps displaying unchanged.
    @discardableResult
    private func executeControl(_ action: PlaybackControlAction, requestID: PlaybackRequestID) async -> Bool {
        logger.debug("Playback control requested: \(String(describing: action), privacy: .public) (request \(requestID.description, privacy: .public)).")
        do {
            switch action {
            case .pause:
                try await service.pausePlayback()
            case .resume:
                try await service.resumePlayback()
            case .previousTrack:
                try await service.skipToPrevious()
            case .nextTrack:
                try await service.skipToNext()
            }
        } catch {
            logger.error("Playback control (\(String(describing: action), privacy: .public)) failed — HTTP status: \(self.service.lastHTTPStatusCode.map(String.init) ?? "none", privacy: .public), API error reason: \(spotifyAPIErrorReason(error), privacy: .public), description: \(error.localizedDescription, privacy: .public)")
            return false
        }
        logger.debug("Playback control (\(String(describing: action), privacy: .public)) HTTP response status: \(self.service.lastHTTPStatusCode.map(String.init) ?? "unknown", privacy: .public) — command accepted, starting reconciliation.")
        await reconcileAfterControl(requestID: requestID)
        return true
    }

    /// Confirms the command's effect using the same Web API playback-state
    /// endpoint every other confirmation path uses — bounded (a couple of
    /// short, spaced attempts, not continuous polling) and inherently
    /// rate-limit-aware. Takes the first state successfully fetched rather
    /// than asserting a specific expected outcome: a confirmed *paused*
    /// result is exactly as valid as a confirmed *playing* one, never a
    /// failure. Abandons itself immediately if a newer `playAlbum` request
    /// has superseded this one, and leaves the last confirmed state as-is
    /// (rather than surfacing an error) if verification never resolves.
    private func reconcileAfterControl(requestID: PlaybackRequestID) async {
        logger.debug("Reconciliation attempt starting for request \(requestID.description, privacy: .public) — current request status: \(String(describing: self.status), privacy: .public).")
        for attempt in 1...Self.controlReconciliationAttempts {
            try? await Task.sleep(nanoseconds: Self.controlReconciliationDelayNanoseconds)
            guard shouldApplyControlReconciliation(commandRequestID: requestID, currentRequestID: currentRequestID) else {
                logger.debug("Abandoning control reconciliation — superseded by a newer playback request.")
                return
            }

            do {
                if let state = try await service.fetchCurrentPlaybackState() {
                    await logDeviceAvailabilityForDiagnostics()
                    applyReconciledState(state)
                    return
                }
                logger.debug("Control reconciliation attempt \(attempt, privacy: .public): no playback state reported — HTTP status: \(self.service.lastHTTPStatusCode.map(String.init) ?? "unknown", privacy: .public).")
            } catch SpotifyAPIError.rateLimitCooldown {
                logger.debug("Control reconciliation rate-limited — leaving last confirmed state as-is.")
                return
            } catch {
                logger.error("Control reconciliation attempt \(attempt, privacy: .public) failed — HTTP status: \(self.service.lastHTTPStatusCode.map(String.init) ?? "none", privacy: .public), API error reason: \(spotifyAPIErrorReason(error), privacy: .public).")
            }
        }
        logger.debug("Control reconciliation unresolved after \(Self.controlReconciliationAttempts, privacy: .public) attempts for request \(requestID.description, privacy: .public) — leaving last confirmed state as-is.")
    }

    /// Diagnostic-only: logs whether Spotify currently reports an active
    /// device, and which one — never read by any production decision (the
    /// routing rule that matters, `webAPIPlaybackRoutingDecision`, already
    /// acts on the typed `noActiveDevice` error directly). `#if DEBUG`-gated
    /// so this extra request is never issued in Release.
    private func logDeviceAvailabilityForDiagnostics() async {
        #if DEBUG
        do {
            let devices = try await service.fetchAvailableDevices()
            let activeDevice = devices.first(where: \.isActive)
            logger.debug("Diagnostics — available devices: \(devices.count, privacy: .public), active device present: \(activeDevice != nil, privacy: .public), active device name: \(activeDevice?.name ?? "none", privacy: .public).")
        } catch {
            logger.debug("Diagnostics — device availability check failed (non-fatal): \(spotifyAPIErrorReason(error), privacy: .public).")
        }
        #endif
    }

    /// Merges a freshly fetched playback state into the existing confirmed
    /// album info — album-level fields always come from `current` (a
    /// control command never changes the album), track-level fields from
    /// the fresh state, with disc/track position resolved from
    /// `lastRequestContext`'s cached listing exactly as the initial
    /// confirmation does.
    ///
    /// Identity-gated (Phase 04B.2e.2a): shared by both `performScheduledSync`
    /// (already additionally gated by `playbackSyncOutcome`) and
    /// `reconcileAfterControl` (which has no other gate at all) — a user
    /// switching to unrelated content in Spotify directly, between a
    /// control tap and its reconciliation fetch, is exactly as capable of
    /// producing contradictory evidence as scheduled sync is. Never merges
    /// a track whose identity contradicts the confirmed album, so the
    /// confirmed album's artwork/artist/timeline can never end up paired
    /// with an unrelated track's title.
    private func applyReconciledState(_ state: SpotifyPlaybackState) {
        guard let current = lastConfirmedInfo else { return }
        let matchedTrack = lastRequestContext?.expectedTrack(forID: state.item?.id)
        let identityEvidence = trackIdentityEvidence(
            requestedAlbumID: current.albumID,
            reportedTrackID: state.item?.id,
            reportedTrackAlbumID: state.item?.album?.id,
            reportedLinkedFromTrackID: state.item?.linkedFrom?.id,
            currentlyPlayingType: state.currentlyPlayingType,
            cachedTrackIDs: Set((lastRequestContext?.expectedTracks ?? []).map(\.id))
        )
        guard shouldApplyReconciledTrack(identityEvidence: identityEvidence) else {
            logger.debug("Reconciliation discarded — reported track identity contradicts the confirmed album \(current.albumTitle, privacy: .public) (reported album id: \(state.item?.album?.id ?? "none", privacy: .public), reported track id: \(state.item?.id ?? "none", privacy: .public), item type: \(state.currentlyPlayingType ?? "unknown", privacy: .public)) — leaving last confirmed state as-is.")
            return
        }
        logger.debug("Reconciliation outcome — status before: \(String(describing: self.status), privacy: .public), lastConfirmedInfo.isPlaying before: \(current.isPlaying, privacy: .public), observed isPlaying: \(state.isPlaying, privacy: .public), observed album/track: \(current.albumTitle, privacy: .public) / \(state.item?.name ?? "unknown", privacy: .public).")
        status = .confirmed(reconciledNowPlayingInfo(
            current: current,
            trackID: state.item?.id,
            trackTitle: state.item?.name,
            trackDurationMs: state.item?.durationMs,
            playbackPositionMs: state.progressMs,
            isPlaying: state.isPlaying,
            matchedTrack: matchedTrack
        ))
        logger.debug("Reconciliation outcome — status after: \(String(describing: self.status), privacy: .public), lastConfirmedInfo.isPlaying after: \(self.lastConfirmedInfo?.isPlaying.description ?? "nil", privacy: .public).")
    }

    // MARK: - Live synchronization (Phase 04B.2c)

    /// Called by `VinylAppShell` whenever the selected tab changes — all
    /// three primary destinations stay mounted simultaneously, so this is
    /// the only reliable signal for "Now Playing is actually visible right
    /// now" (see `PlaybackSyncVisibleScreen`). Reschedules the loop's
    /// current sleep (without forcing an extra network fetch) so a faster
    /// cadence takes effect promptly after switching to Now Playing, rather
    /// than waiting out whatever slower interval was already in progress.
    func updateVisibleScreen(_ screen: PlaybackSyncVisibleScreen) {
        guard screen != visibleScreen else { return }
        visibleScreen = screen
        guard syncLoopTask != nil else { return }
        restartSyncLoop(runImmediately: false)
    }

    /// Starts the synchronization loop the first time a session is
    /// confirmed — a no-op if one is already running, so this can be
    /// called unconditionally from `status`'s `didSet` without ever
    /// producing a duplicate loop.
    private func ensureSyncLoopRunning() {
        guard syncLoopTask == nil else { return }
        syncGeneration += 1
        let generation = syncGeneration
        logger.debug("Starting live playback synchronization loop (generation \(generation, privacy: .public)).")
        syncLoopTask = Task { [weak self] in
            await self?.runSyncLoop(generation: generation, runFirstImmediately: false)
        }
    }

    /// Cancels whatever loop is currently running (if any) and starts a
    /// fresh one — used both to coalesce a visibility-driven interval
    /// change and to force an immediate verification on foreground return.
    /// A no-op once nothing is confirmed yet, since there's nothing to
    /// synchronize.
    private func restartSyncLoop(runImmediately: Bool) {
        guard lastConfirmedInfo != nil else { return }
        syncLoopTask?.cancel()
        syncGeneration += 1
        let generation = syncGeneration
        syncLoopTask = Task { [weak self] in
            await self?.runSyncLoop(generation: generation, runFirstImmediately: runImmediately)
        }
    }

    /// Cancels the loop outright with nothing scheduled to replace it —
    /// used both when the app backgrounds (Phase 04B.2c §1) and when a new
    /// `playAlbum` request supersedes whatever session the loop was
    /// tracking. The loop restarts on its own (via `ensureSyncLoopRunning`)
    /// once a session is confirmed again.
    private func stopSyncLoop() {
        guard syncLoopTask != nil else { return }
        logger.debug("Stopping live playback synchronization loop.")
        syncLoopTask?.cancel()
        syncLoopTask = nil
        syncGeneration += 1
    }

    /// The loop itself: sleep for an adaptively computed interval, then run
    /// one synchronization fetch, repeating until cancelled. Never retries
    /// aggressively — every delay is computed fresh each iteration from the
    /// latest known state (visible screen, playing/paused, proximity to an
    /// expected track transition, and any active rate-limit cooldown), so a
    /// single long-running loop naturally adapts rather than needing to be
    /// torn down and rebuilt for every state change.
    private func runSyncLoop(generation: Int, runFirstImmediately: Bool) async {
        var skipSleep = runFirstImmediately
        while !Task.isCancelled {
            if !skipSleep {
                let delay = currentSyncDelaySeconds()
                try? await Task.sleep(nanoseconds: UInt64(max(delay, 0.1) * 1_000_000_000))
            }
            skipSleep = false
            guard !Task.isCancelled else { break }
            await performScheduledSync()
        }
        guard shouldClearSyncLoopTask(taskGeneration: generation, currentGeneration: syncGeneration) else { return }
        syncLoopTask = nil
    }

    /// Computes how long the loop should sleep before its next
    /// synchronization fetch — see `playbackSyncBaseInterval`,
    /// `nextPlaybackSyncDelaySeconds`, and `playbackSyncDelayRespectingCooldown`,
    /// the pure functions this combines.
    private func currentSyncDelaySeconds() -> TimeInterval {
        let isPlaying = externalPlayback?.isPlaying ?? lastConfirmedInfo?.isPlaying ?? false
        let baseInterval = playbackSyncBaseInterval(visibleScreen: visibleScreen, isPlaying: isPlaying)

        // The targeted track-transition check only makes sense while
        // displaying the confirmed album's own track metadata — not while
        // showing an external-playback snapshot, whose duration/position
        // (still `lastConfirmedInfo`'s, from before going external) no
        // longer describes whatever's actually playing.
        let transitionSeconds: TimeInterval? = externalPlayback == nil
            ? secondsUntilExpectedTrackEnd(
                isPlaying: lastConfirmedInfo?.isPlaying ?? false,
                playbackPositionMs: lastConfirmedInfo?.playbackPositionMs,
                trackDurationMs: lastConfirmedInfo?.trackDurationMs,
                elapsedSinceLastKnownPositionSeconds: lastKnownPlaybackTimestamp.map { Date().timeIntervalSince($0) } ?? 0
            )
            : nil

        let adaptiveDelay = nextPlaybackSyncDelaySeconds(
            baseIntervalSeconds: baseInterval,
            secondsUntilExpectedTrackEnd: transitionSeconds,
            minimumDelaySeconds: Self.syncMinimumDelaySeconds,
            trackEndBufferSeconds: Self.syncTrackEndBufferSeconds
        )
        return playbackSyncDelayRespectingCooldown(computedDelaySeconds: adaptiveDelay, cooldownUntil: SpotifyRateLimitCoordinator.cooldownUntil)
    }

    /// One synchronization fetch — reuses the same Web API playback-state
    /// endpoint and `applyReconciledState` merge every other confirmation/
    /// reconciliation path already uses, so this never duplicates that
    /// logic. Web API remains the sole authority for confirmed state; this
    /// never activates Spotify or issues any playback command — read-only,
    /// always.
    private func performScheduledSync() async {
        guard let requestID = currentRequestID, let lastRequestContext else { return }
        guard shouldPerformScheduledSync(isControlCommandInFlight: controlTask != nil, isPlaybackRequestInFlight: playTask != nil) else {
            logger.debug("Scheduled sync skipped for request \(requestID.description, privacy: .public) — a command is already in flight.")
            return
        }

        do {
            let state = try await service.fetchCurrentPlaybackState()
            guard requestID == currentRequestID else {
                logger.debug("Discarding scheduled sync result — superseded by a newer request.")
                return
            }
            guard let state else {
                // Verified (Phase 04B.2e.1b): `getOptional` — and therefore
                // this `nil` — is produced *exclusively* by HTTP 204 (see
                // `SpotifyAPIClient.send`'s `200..<300` branch). Every other
                // failure mode (auth, network, rate limit, or a 2xx body
                // that failed to decode) throws instead and is handled by
                // the `catch` clauses below — never reaches here. A 204
                // does not, by itself, prove playback has stopped: it only
                // means Spotify currently reports no active player session
                // at all for this account (see the Phase 04B.2e.1b
                // investigation report for what was and wasn't confirmed
                // about why that can happen).
                logger.debug("Scheduled sync: no playback state reported (HTTP \(self.service.lastHTTPStatusCode.map(String.init) ?? "unknown", privacy: .public)) — leaving last confirmed state as-is.")
                #if DEBUG
                logAlbumCompletionDiagnostics(.emptyResponse, tracks: lastRequestContext.expectedTracks, httpStatus: service.lastHTTPStatusCode)
                #endif
                return
            }

            #if DEBUG
            logAlbumCompletionDiagnostics(.sample(state), tracks: lastRequestContext.expectedTracks, httpStatus: service.lastHTTPStatusCode)
            #endif

            let identityEvidence = trackIdentityEvidence(
                requestedAlbumID: lastRequestContext.albumID,
                reportedTrackID: state.item?.id,
                reportedTrackAlbumID: state.item?.album?.id,
                reportedLinkedFromTrackID: state.item?.linkedFrom?.id,
                currentlyPlayingType: state.currentlyPlayingType,
                cachedTrackIDs: Set(lastRequestContext.expectedTracks.map(\.id))
            )
            let outcome = playbackSyncOutcome(
                currentAlbumURI: lastRequestContext.albumURI,
                reportedContextURI: state.context?.uri,
                reportedTrackTitle: state.item?.name,
                isPlaying: state.isPlaying,
                identityEvidence: identityEvidence
            )
            #if DEBUG
            let previousPositionMs = lastConfirmedInfo?.playbackPositionMs
            #endif
            switch outcome {
            case .reconcileWithinAlbum:
                externalPlayback = nil
                applyReconciledState(state)
            case .markExternal(let contextURI, let trackTitle, let isPlaying):
                logger.debug("Scheduled sync detected external playback context: \(contextURI ?? "unknown", privacy: .public), track: \(trackTitle ?? "unknown", privacy: .public).")
                externalPlayback = ExternalPlaybackSnapshot(contextURI: contextURI, trackTitle: trackTitle, isPlaying: isPlaying)
            case .ignore:
                break
            }
            #if DEBUG
            logAlbumReconciliationDecision(outcome, previousPositionMs: previousPositionMs, resultingPositionMs: lastConfirmedInfo?.playbackPositionMs)
            #endif
        } catch SpotifyAPIError.rateLimitCooldown {
            logger.debug("Scheduled sync skipped — rate-limit cooldown active.")
            #if DEBUG
            // No request was actually sent this tick (the client's
            // centralized cooldown gate short-circuits before dispatch —
            // see `SpotifyAPIClient.send`), so `lastHTTPStatusCode` here
            // would only reflect whichever earlier request last set it,
            // not this event; omitted rather than logged misleadingly.
            logAlbumCompletionDiagnostics(.requestFailed(reason: "rate limit cooldown (no request sent)"), tracks: lastRequestContext.expectedTracks, httpStatus: nil)
            #endif
        } catch {
            logger.error("Scheduled sync fetch failed (non-fatal, last confirmed state preserved): \(spotifyAPIErrorReason(error), privacy: .public)")
            #if DEBUG
            logAlbumCompletionDiagnostics(.requestFailed(reason: spotifyAPIErrorReason(error)), tracks: lastRequestContext.expectedTracks, httpStatus: service.lastHTTPStatusCode)
            #endif
        }
    }

    // MARK: - Album completion diagnostics (Phase 04B.2e.1a / 04B.2e.1b)

    #if DEBUG
    /// Logs one scheduled-synchronization event's completion/reconciliation
    /// -relevant fields, and separately flags the moment playback stops
    /// being reported as "final track, playing" — whatever it's replaced
    /// by (a new sample, an empty response, or a failure) — so a
    /// physical-device test session can be read back afterward to
    /// establish Spotify's actual end-of-album behavior. Diagnostic
    /// instrumentation only: never sets `status`, never issues a command,
    /// never changes synchronization timing or cadence. Compiles out
    /// entirely in RELEASE. Logs no access/refresh token or other account
    /// credential — only playback-state fields already public to this
    /// account's own Spotify session.
    private func logAlbumCompletionDiagnostics(_ event: AlbumCompletionDiagnosticEvent, tracks: [PlaybackTrackReference], httpStatus: Int?) {
        let timestamp = Date.now.ISO8601Format()
        let sampleSnapshot: AlbumCompletionDiagnosticSnapshot?
        let eventDescription: String
        switch event {
        case .sample(let state):
            let snapshot = albumCompletionDiagnosticSnapshot(for: state, tracks: tracks, httpStatus: httpStatus)
            sampleSnapshot = snapshot
            eventDescription = snapshot.description
        case .emptyResponse:
            sampleSnapshot = nil
            eventDescription = "httpStatus=\(httpStatus.map(String.init) ?? "n/a") empty playback response (Spotify reported nothing currently playing)"
        case .requestFailed(let reason):
            sampleSnapshot = nil
            eventDescription = "httpStatus=\(httpStatus.map(String.init) ?? "n/a") request failed (\(reason))"
        }

        completionDiagnosticsLogger.debug("[\(timestamp, privacy: .public)] ALBUM-COMPLETION-SYNC — \(eventDescription, privacy: .public)")

        // Still "final track, playing" on this tick (position merely
        // advanced) is never itself a transition — only log and clear the
        // watched snapshot once something *other* than that is observed.
        let isStillFinalTrackPlaying = sampleSnapshot?.isFinalTrack == true && sampleSnapshot?.isPlaying == true
        if let previous = lastFinalTrackPlayingDiagnosticSnapshot, !isStillFinalTrackPlaying {
            completionDiagnosticsLogger.debug("[\(timestamp, privacy: .public)] ALBUM-COMPLETION-TRANSITION — final track was last observed playing (\(previous.description, privacy: .public)) — now observed: \(eventDescription, privacy: .public)")
            lastFinalTrackPlayingDiagnosticSnapshot = nil
        }

        if let sampleSnapshot, sampleSnapshot.isFinalTrack == true, sampleSnapshot.isPlaying {
            lastFinalTrackPlayingDiagnosticSnapshot = sampleSnapshot
        }
    }

    /// Logs which `PlaybackSyncOutcome` a sample resolved to and why,
    /// alongside the confirmed playback position immediately before and
    /// after applying it — Phase 04B.2e.1b §3's instrumentation for
    /// tracing whether a reconciled position ever regresses (e.g.
    /// appearing to "restart" a track) for a context that still matches
    /// the confirmed album. Diagnostic only; the decision itself was
    /// already made by `playbackSyncOutcome` before this logs it.
    private func logAlbumReconciliationDecision(_ outcome: PlaybackSyncOutcome, previousPositionMs: Int?, resultingPositionMs: Int?) {
        let timestamp = Date.now.ISO8601Format()
        let decision: String
        let reason: String
        switch outcome {
        case .reconcileWithinAlbum:
            decision = "reconcileWithinAlbum"
            reason = "reported context matches the confirmed album"
        case .markExternal:
            decision = "markExternal"
            reason = "reported context differs from (or is absent while playing) the confirmed album"
        case .ignore:
            decision = "ignore"
            reason = "ambiguous — not playing, with no/mismatched context; previous state left untouched"
        }
        completionDiagnosticsLogger.debug("[\(timestamp, privacy: .public)] ALBUM-RECONCILIATION — decision=\(decision, privacy: .public) reason=\(reason, privacy: .public) previousPositionMs=\(previousPositionMs.map(String.init) ?? "none", privacy: .public) resultingPositionMs=\(resultingPositionMs.map(String.init) ?? "none", privacy: .public)")
    }

    private func albumCompletionDiagnosticSnapshot(for state: SpotifyPlaybackState, tracks: [PlaybackTrackReference], httpStatus: Int?) -> AlbumCompletionDiagnosticSnapshot {
        let matchedTrack = tracks.first { $0.id == state.item?.id }
        return AlbumCompletionDiagnosticSnapshot(
            httpStatus: httpStatus,
            contextURI: state.context?.uri,
            trackID: state.item?.id,
            trackTitle: state.item?.name,
            trackPosition: albumCompletionTrackPositionDescription(trackID: state.item?.id, tracks: tracks),
            isFinalTrack: isFinalTrackInAlbum(discNumber: matchedTrack?.discNumber, trackNumber: matchedTrack?.trackNumber, tracks: tracks),
            reportedAlbumID: state.item?.album?.id,
            reportedAlbumTitle: state.item?.album?.name,
            reportedArtist: state.item?.artists?.first?.name,
            currentlyPlayingType: state.currentlyPlayingType,
            progressMs: state.progressMs,
            trackDurationMs: state.item?.durationMs,
            isPlaying: state.isPlaying
        )
    }

    /// e.g. `"7 of 12"` — derived from the same `buildAlbumTimeline`
    /// ordering (Spotify's own disc/track order) the production album
    /// timeline already uses, so this always agrees with what Now Playing
    /// displays. `nil` whenever the track can't be resolved against the
    /// cached listing at all.
    private func albumCompletionTrackPositionDescription(trackID: String?, tracks: [PlaybackTrackReference]) -> String? {
        guard let trackID, let timeline = buildAlbumTimeline(tracks: tracks),
              let index = timeline.tracks.firstIndex(where: { $0.reference.id == trackID }) else {
            return nil
        }
        return "\(index + 1) of \(timeline.tracks.count)"
    }
    #endif

    /// Web API first, always — it needs no App Remote connection and
    /// already handles the common case (an active device) reliably. App
    /// Remote activation is invoked only when Spotify explicitly reports
    /// no active device; rate limits, auth/network failures, and
    /// confirmation timeouts never trigger it.
    private func performPlayAlbum(requestID: PlaybackRequestID, context: PlaybackRequestContext) async {
        logger.debug("Selected playback transport: Web API (primary) for request \(requestID.description, privacy: .public).")
        do {
            try await service.startAlbumPlayback(albumURI: context.albumURI)
            logger.debug("Web API playback response: play command accepted for request \(requestID.description, privacy: .public).")
            await applyWebAPIPlaybackOptions()
            await confirmWebAPIPlayback(requestID: requestID, context: context)
        } catch {
            await handleWebAPIPlaybackFailure(error, requestID: requestID, context: context)
        }
    }

    /// Routes a Web API playback failure using `webAPIPlaybackRoutingDecision`
    /// (pure, unit-tested) — only a no-active-device report falls back to
    /// App Remote activation; rate limits, auth/network failures, and
    /// confirmation timeouts never trigger it.
    private func handleWebAPIPlaybackFailure(_ error: Error, requestID: PlaybackRequestID, context: PlaybackRequestContext) async {
        switch webAPIPlaybackRoutingDecision(for: error) {
        case .proceedToConfirmation:
            // Unreachable from this call site — only returned for a `nil`
            // error, and this function is only called with one.
            break
        case .fallBackToAppRemoteActivation:
            logger.debug("Spotify activation dispatch source: performPlayAlbumViaAppRemote (Web API reported no active device) for request \(requestID.description, privacy: .public).")
            #if canImport(SpotifyiOS)
            await performPlayAlbumViaAppRemote(requestID: requestID, context: context)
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
    /// *and* that it's the requested album (`context.uri`) *and* (Phase
    /// 04B.2e.2a) that the reported track's own identity doesn't
    /// contradict that album, so a context that merely *reports* the
    /// right album while Spotify actually resumed unrelated content can
    /// never be mistaken for confirmation. Abandons itself immediately if
    /// a newer request has superseded this one.
    ///
    /// - Parameter allowsCorrectiveReissue: `true` only for the App Remote
    ///   cold-start recovery path (Phase 04B.2e.2a §2) — physical-device
    ///   testing verified that activation can wake Spotify successfully
    ///   (an active device appears) while it actually resumes unrelated,
    ///   previously-queued content rather than the requested album. The
    ///   direct Web API path already issued the correct
    ///   `context_uri`+`offset` command up front and never needs this.
    ///   When `true` and contradictory identity evidence is observed
    ///   alongside an active device, issues exactly one corrective
    ///   `startAlbumPlayback` retry for the lifetime of this call — never
    ///   repeated, and never issued at all once confirmation already
    ///   succeeds.
    private func confirmWebAPIPlayback(requestID: PlaybackRequestID, context: PlaybackRequestContext, allowsCorrectiveReissue: Bool = false) async {
        let normalizedRequestedURI = normalizedSpotifyURI(context.albumURI)
        let cachedTrackIDs = Set(context.expectedTracks.map(\.id))
        var correctiveCommandIssued = false

        for attempt in 1...Self.webAPIConfirmationAttempts {
            try? await Task.sleep(nanoseconds: Self.webAPIConfirmationDelayNanoseconds)
            guard requestID == currentRequestID else {
                logger.debug("Abandoning Web API confirmation for superseded request \(requestID.description, privacy: .public).")
                return
            }

            do {
                let state = try await service.fetchCurrentPlaybackState()
                let identityEvidence = trackIdentityEvidence(
                    requestedAlbumID: context.albumID,
                    reportedTrackID: state?.item?.id,
                    reportedTrackAlbumID: state?.item?.album?.id,
                    reportedLinkedFromTrackID: state?.item?.linkedFrom?.id,
                    currentlyPlayingType: state?.currentlyPlayingType,
                    cachedTrackIDs: cachedTrackIDs
                )
                logger.debug("Playback confirmation source: Web API, attempt \(attempt, privacy: .public)/\(Self.webAPIConfirmationAttempts, privacy: .public) — requested album: \(normalizedRequestedURI, privacy: .public), confirmed context: \(state?.context?.uri ?? "none", privacy: .public), isPlaying: \(state?.isPlaying ?? false, privacy: .public), identity evidence: \(String(describing: identityEvidence), privacy: .public)")

                if webAPIConfirmsPlayback(isPlaying: state?.isPlaying ?? false, contextURI: state?.context?.uri, requestedAlbumURI: context.albumURI, identityEvidence: identityEvidence) {
                    let matchedTrack = context.expectedTrack(forID: state?.item?.id)
                    status = .confirmed(NowPlayingAlbumInfo(
                        albumID: context.albumID,
                        albumURI: context.albumURI,
                        albumTitle: context.albumTitle,
                        artistName: context.artistName,
                        artworkURL: context.artworkURL,
                        trackID: state?.item?.id,
                        trackTitle: state?.item?.name ?? matchedTrack?.title,
                        trackDurationMs: state?.item?.durationMs ?? matchedTrack?.durationMs,
                        playbackPositionMs: state?.progressMs,
                        isPlaying: true,
                        discNumber: matchedTrack?.discNumber,
                        trackNumber: matchedTrack?.trackNumber
                    ))
                    return
                }

                if allowsCorrectiveReissue,
                   coldStartCorrectiveAction(
                       identityEvidence: identityEvidence,
                       hasActiveDevice: state?.device != nil,
                       correctiveCommandAlreadyIssued: correctiveCommandIssued
                   ) == .issueCorrectiveStartAlbumPlayback {
                    logger.debug("Cold-start activation produced an active device with contradicting track identity for request \(requestID.description, privacy: .public) — issuing one bounded corrective startAlbumPlayback.")
                    correctiveCommandIssued = true
                    do {
                        try await service.startAlbumPlayback(albumURI: context.albumURI)
                        await applyWebAPIPlaybackOptions()
                    } catch {
                        logger.error("Corrective startAlbumPlayback failed for request \(requestID.description, privacy: .public): \(spotifyAPIErrorReason(error), privacy: .public).")
                    }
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
        let context: PlaybackRequestContext
    }
    private var pendingActivation: PendingActivation?

    /// Fallback path, used only when the Web API explicitly reports no
    /// active device — delegates to the proven App Remote activation
    /// mechanism (wake Spotify, start the album, automatic return). Does
    /// *not* block `status` on App Remote's own confirmation: that's
    /// deferred to an independent, bounded Web API check, started by
    /// whichever of `handleScenePhaseChange`, this function's own
    /// activation-result completion, or `reconcileWithAppRemoteState`'s
    /// ambient corroboration fires first (see `applyPendingActivationSignal`).
    private func performPlayAlbumViaAppRemote(requestID: PlaybackRequestID, context: PlaybackRequestContext) async {
        logger.debug("Spotify activation dispatch source: performPlayAlbumViaAppRemote — no active device for request \(requestID.description, privacy: .public), activation initiated. Note: this await can remain pending independently of Web API confirmation already having set `status` — see `canUseControls`.")
        pendingActivation = PendingActivation(requestID: requestID, context: context)

        let result = await appRemoteManager.playAlbum(uri: context.albumURI, expectedTrackURIs: context.expectedTracks.map(\.uri))
        guard requestID == currentRequestID else {
            logger.debug("Discarding App Remote activation result for superseded request \(requestID.description, privacy: .public).")
            return
        }
        logger.debug("Activation completion: App Remote result for request \(requestID.description, privacy: .public) — \(String(describing: result), privacy: .public).")

        switch appRemoteActivationHandling(for: result) {
        case .confirmedImmediately, .deferToWebAPIConfirmation:
            // Neither outcome sets `status` directly any more (Phase
            // 04B.2b.3): Web API is the sole authority for a confirmed
            // playback state, and App Remote's own result here — whether
            // an immediate player-state match or an inconclusive
            // connection/confirmation hiccup — only ever earns this
            // request a bounded, independent Web API verification
            // opportunity. `applyPendingActivationSignal` is a no-op if
            // `handleScenePhaseChange` or an ambient App Remote
            // corroboration already consumed `pendingActivation` first.
            logger.debug("App Remote activation result for request \(requestID.description, privacy: .public): \(String(describing: result), privacy: .public) — requesting independent Web API verification.")
            applyPendingActivationSignal(.activationResultCompletion)
        case .rejected(let message):
            applyAppRemoteRejection(message, requestID: requestID)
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
    /// establishes. One of three redundant triggers for the same
    /// confirmation opportunity (see `applyPendingActivationSignal`);
    /// physical-device testing (Phase 04B.2b.3) found a cold-start
    /// `authorizeAndPlayURI` handoff doesn't always produce an observable
    /// foreground-return transition at all (e.g. when Spotify was already
    /// authorized and no visible app switch occurred), which is why this
    /// can no longer be the *only* path that starts confirmation.
    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            applyPendingActivationSignal(.foregroundReturn)
            // Phase 04B.2c §1/§2: immediate verification on foreground
            // return — a no-op if nothing's confirmed yet (nothing to
            // verify), and otherwise coalesces with/replaces whatever
            // sleep the loop (if still running) was already in.
            guard lastConfirmedInfo != nil else { return }
            logger.debug("Foreground return — triggering immediate live synchronization verification.")
            restartSyncLoop(runImmediately: true)
        case .background:
            // Phase 04B.2c §1: no background polling or keepalive — the
            // loop restarts on its own via `ensureSyncLoopRunning` the next
            // time `status` is confirmed after returning to the
            // foreground, or immediately above if a session was already
            // confirmed.
            stopSyncLoop()
        default:
            break
        }
    }

    /// Applies one `PendingActivationSignal` to `pendingActivation` using
    /// the pure, tested decision in `pendingActivationOutcome` — the
    /// single place that consumes the slot, so whichever of the three
    /// signals (foreground return, the App Remote activation call
    /// returning, or an ambient corroborating player-state event) is
    /// actually delivered first is the only one that starts confirmation;
    /// the other two see an already-`nil` slot and no-op.
    private func applyPendingActivationSignal(_ signal: PendingActivationSignal) {
        let slot = pendingActivation.map { PendingActivationSlot(requestID: $0.requestID, albumURI: $0.context.albumURI) }
        switch pendingActivationOutcome(for: signal, pending: slot, currentRequestID: currentRequestID) {
        case .startConfirmation(let requestID):
            guard let activation = pendingActivation else { return }
            pendingActivation = nil
            logger.debug("Pending activation resolved by signal \(String(describing: signal), privacy: .public) — starting independent Web API confirmation for request \(requestID.description, privacy: .public).")
            Task { [weak self] in
                // Cold-start recovery path (Phase 04B.2e.2a §2) — only
                // this origin may issue the bounded corrective
                // `startAlbumPlayback` retry; the direct Web API path
                // already sent the correct command up front.
                await self?.confirmWebAPIPlayback(requestID: activation.requestID, context: activation.context, allowsCorrectiveReissue: true)
            }
        case .discardSuperseded:
            logger.debug("Discarding pending activation for superseded request on signal \(String(describing: signal), privacy: .public).")
            pendingActivation = nil
        case .ignore:
            break
        }
    }

    /// Registers a one-shot observation of `appRemoteManager.playbackStatus`
    /// and re-registers itself after every change — the standard pattern
    /// for bridging one `@Observable` object's changes into another's state
    /// outside of a SwiftUI view body. Started once from `init` and runs
    /// for the lifetime of this manager, so an App Remote player-state
    /// event (from a connection the user may separately have, e.g. because
    /// the no-device fallback above established one) can still corroborate
    /// an outstanding activation (see `reconcileWithAppRemoteState`) even
    /// though Web API remains the sole authority for `status`.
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

    /// Reacts to an App Remote player-state event as, at most, a trigger
    /// for independent Web API verification of an outstanding activation
    /// — never as a direct source of truth for `status` (Phase 04B.2b.3).
    /// Web API-confirmed playback state is the sole authority for
    /// `PlaybackManager`; this bridge used to overwrite `status`
    /// unconditionally for *any* player-state event matching the current
    /// request's album, including late/ambient ones that arrived long
    /// after a subsequent Web-API-confirmed pause/resume — which could
    /// silently flip a correctly reconciled pause back to playing (the
    /// verified root cause of the Phase 04B.2b.2 pause/resume
    /// investigation). Now it only ever calls `applyPendingActivationSignal`,
    /// which is a no-op whenever nothing is outstanding (including once a
    /// request is already confirmed) or the event belongs to a different
    /// album/request — so a late result can never downgrade or overwrite
    /// newer confirmed playback or control state.
    private func reconcileWithAppRemoteState() {
        guard case .confirmed(let snapshot) = appRemoteManager.playbackStatus else { return }
        logger.debug("App Remote player-state event observed — album: \(snapshot.albumURI, privacy: .public), track: \(snapshot.trackName, privacy: .public), isPaused: \(snapshot.isPaused, privacy: .public). Diagnostic only unless it corroborates an outstanding activation.")
        applyPendingActivationSignal(.appRemoteCorroboration(reportedAlbumURI: snapshot.albumURI))
    }
    #endif
}
