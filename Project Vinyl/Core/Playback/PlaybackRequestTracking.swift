import Foundation

/// Identifies one specific playback request end-to-end — `PlaybackManager`,
/// `SpotifyAppRemoteManager`, and the UI that triggered it each track their
/// own notion of "the current request" using this type — so a stale/late
/// callback belonging to a superseded request can never be mistaken for
/// confirmation of the current one. Deliberately a plain value type with no
/// dependency on the Spotify SDK, so the logic around it can be unit tested
/// without any live Spotify connection.
struct PlaybackRequestID: Equatable, Hashable, CustomStringConvertible {
    private let rawValue = UUID()

    var description: String { String(rawValue.uuidString.prefix(8)) }
}

/// Normalizes a Spotify URI string for robust comparison. Both sides of a
/// comparison — what was requested, and what the SDK reports back — are
/// passed through this before being compared, so a difference introduced
/// purely by one side having been round-tripped through `NSURL` (as
/// `SPTAppRemotePlayerState`'s URI-typed fields are) and the other not can
/// never cause a false mismatch. Only whitespace/representation is
/// normalized — the identifier's own characters (case-sensitive Spotify
/// base62 IDs) are never altered, so this can't widen a match to a
/// different album.
func normalizedSpotifyURI(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed) else { return trimmed }
    return url.absoluteString
}

/// Tracks which playback request is currently "live" and decides whether an
/// incoming album-context report confirms it — the single piece of
/// decision logic behind "stale callbacks cannot confirm or overwrite a
/// newer playback request" and "preserve valid late-arriving player-state
/// updates". Factored out from `SpotifyAppRemoteManager` so it can be
/// exercised directly in tests without any Spotify SDK involvement.
struct PlaybackRequestTracker: Equatable {
    private(set) var currentRequestID: PlaybackRequestID?
    private(set) var currentAlbumURI: String?

    /// Starts tracking a new request, generating and returning its ID.
    /// Unconditionally supersedes whatever was previously tracked — this is
    /// the only way the tracked request changes; a timeout or failure for
    /// the current request does *not* clear it (see `PlaybackManager`/
    /// `SpotifyAppRemoteManager`, which call this only when a *new* request
    /// actually begins).
    mutating func begin(albumURI: String) -> PlaybackRequestID {
        let id = PlaybackRequestID()
        currentRequestID = id
        currentAlbumURI = normalizedSpotifyURI(albumURI)
        return id
    }

    /// Whether a reported album URI confirms the given request — `false` if
    /// nothing is tracked, if `requestID` has since been superseded by a
    /// newer request (so a stale callback from an old request can never
    /// confirm or overwrite it), or if the reported album simply doesn't
    /// match what that request asked for. Never considers a track URI
    /// alone sufficient — only an album-level identifier confirms album
    /// context, so a track that merely happens to also appear on a
    /// different album/compilation can never be mistaken for confirmation.
    func confirms(requestID: PlaybackRequestID, reportedAlbumURI: String) -> Bool {
        guard requestID == currentRequestID else { return false }
        guard let currentAlbumURI else { return false }
        return normalizedSpotifyURI(reportedAlbumURI) == currentAlbumURI
    }
}

// MARK: - Web API playback routing (Phase 04B.1h)

/// What `PlaybackManager.performPlayAlbum` does next after attempting
/// playback via the Web API — a pure mapping from the error (if any) that
/// `SpotifyService.startAlbumPlayback` threw, factored out so the routing
/// rule itself ("only a no-active-device report falls back to App Remote;
/// rate limits, auth/network failures, and timeouts never do") can be
/// tested without a live network call.
enum WebAPIPlaybackRoutingDecision: Equatable {
    case proceedToConfirmation
    case fallBackToAppRemoteActivation
    case rateLimited(cooldownUntil: Date)
    case rejected
}

/// - Parameter error: the error thrown by the Web API play attempt, or
///   `nil` if it succeeded.
func webAPIPlaybackRoutingDecision(for error: Error?) -> WebAPIPlaybackRoutingDecision {
    guard let error else { return .proceedToConfirmation }
    if case SpotifyAPIError.noActiveDevice = error {
        return .fallBackToAppRemoteActivation
    }
    if case SpotifyAPIError.rateLimitCooldown(let cooldownUntil) = error {
        return .rateLimited(cooldownUntil: cooldownUntil)
    }
    return .rejected
}

/// Whether a Web API playback-state read confirms the requested album is
/// actually playing — both that something is playing *and* that its
/// context is the requested album, so a stale "something is playing" read
/// left over from a previous album can never be mistaken for confirmation
/// of a different one. Normalizes both sides before comparing.
func webAPIConfirmsPlayback(isPlaying: Bool, contextURI: String?, requestedAlbumURI: String) -> Bool {
    guard isPlaying, let contextURI else { return false }
    return normalizedSpotifyURI(contextURI) == normalizedSpotifyURI(requestedAlbumURI)
}

// MARK: - Album boundary (Phase 04B.2b)

/// Whether the track identified by `discNumber`/`trackNumber` is the last
/// one in `tracks` (Spotify's own original album ordering) — used only to
/// decide whether the next-track control is safe to use without risking
/// Spotify advancing past the album into unrelated content (a different
/// album, radio, or recommendations). Returns `nil` — "unknown", never
/// "not last" — whenever the boundary can't be determined at all (no
/// cached track listing, or the current track's position wasn't resolved),
/// so a caller can choose to leave the control enabled rather than disable
/// it on a guess.
func isFinalTrackInAlbum(discNumber: Int?, trackNumber: Int?, tracks: [PlaybackTrackReference]) -> Bool? {
    guard let discNumber, let trackNumber,
          let last = tracks.max(by: { ($0.discNumber, $0.trackNumber) < ($1.discNumber, $1.trackNumber) }) else {
        return nil
    }
    return (discNumber, trackNumber) == (last.discNumber, last.trackNumber)
}

/// Same determination as `isFinalTrackInAlbum`, for the album's first
/// track. Not currently used to disable the previous-track control (see
/// `PlaybackManager.canSkipToPrevious`) — Spotify's own previous-track
/// command restarts the current track rather than leaving the album
/// context, so there's no equivalent risk of advancing into unrelated
/// content — but exposed and tested independently since that live-API
/// behavior at the start of an album hasn't itself been device-verified.
func isFirstTrackInAlbum(discNumber: Int?, trackNumber: Int?, tracks: [PlaybackTrackReference]) -> Bool? {
    guard let discNumber, let trackNumber,
          let first = tracks.min(by: { ($0.discNumber, $0.trackNumber) < ($1.discNumber, $1.trackNumber) }) else {
        return nil
    }
    return (discNumber, trackNumber) == (first.discNumber, first.trackNumber)
}

// MARK: - Playback controls (Phase 04B.2b)

/// Whether a pause/resume/skip command can be issued — pure form of
/// `PlaybackManager.canUseControls`, extracted so it's directly testable
/// without a live `PlaybackManager`/network connection.
///
/// Phase 04B.2b.1 fix: gates on whether the *current* request is itself
/// confirmed (`status` is `.confirmed` for `currentRequestID`), not on
/// whether some unrelated background task (e.g. a slow/unreliable App
/// Remote activation continuation) has physically finished running.
/// Physical-device testing showed the two can diverge by many seconds —
/// Web API confirmation can (and regularly does) land first, while the
/// App Remote fallback's own continuation is still pending — which left
/// controls disabled long after Now Playing had already shown a
/// confirmed, controllable session. A *paused* current request is exactly
/// as confirmed as a playing one, so pausing can never make this `false`
/// by itself — only starting a genuinely new, not-yet-confirmed request
/// (or another control command already in flight) does.
func canUsePlaybackControls(isCurrentRequestConfirmed: Bool, isControlInFlight: Bool) -> Bool {
    isCurrentRequestConfirmed && !isControlInFlight
}

/// Whether a `playAlbum` call should be treated as a no-op replay of the
/// album that's already the current confirmed session, rather than
/// starting a genuinely new request. Guards against the Album Sleeve's
/// "Play Album" button — never disabled once a session is already
/// confirmed and controllable — re-triggering a full album (re)start,
/// including a second, unnecessary Spotify application handoff if the
/// device has since gone idle. `nil`, or any album URI other than the one
/// currently confirmed, is never treated as a replay, so retrying a
/// failed attempt or starting a genuinely different album always proceeds
/// normally.
func isReplayOfConfirmedAlbum(requestedAlbumURI: String, lastConfirmedAlbumURI: String?) -> Bool {
    guard let lastConfirmedAlbumURI else { return false }
    return normalizedSpotifyURI(requestedAlbumURI) == normalizedSpotifyURI(lastConfirmedAlbumURI)
}

/// Whether the next-track control is safe to use — pure form of
/// `PlaybackManager.canSkipToNext`. `false` only when controls are
/// otherwise usable *and* the currently confirmed track is provably the
/// album's last (per `isFinalTrackInAlbum`), so this control can never
/// intentionally advance Spotify past the album boundary into unrelated
/// content. An unknown boundary defaults to enabled.
func canSkipToNextTrack(canUseControls: Bool, discNumber: Int?, trackNumber: Int?, tracks: [PlaybackTrackReference]) -> Bool {
    guard canUseControls else { return false }
    return isFinalTrackInAlbum(discNumber: discNumber, trackNumber: trackNumber, tracks: tracks) != true
}

/// Whether a control command's post-command reconciliation result should
/// still be applied — `false` once a *different* `playAlbum` request has
/// superseded the one the command was issued against, mirroring the same
/// staleness check `confirmWebAPIPlayback` uses so a reconciliation for an
/// album the user has since switched away from can never overwrite that
/// newer album's confirmed state.
func shouldApplyControlReconciliation(commandRequestID: PlaybackRequestID, currentRequestID: PlaybackRequestID?) -> Bool {
    commandRequestID == currentRequestID
}

/// Merges a freshly fetched playback state into the existing confirmed
/// album info — pure form of `PlaybackManager.applyReconciledState`.
/// Album-level fields always come from `current` (a control command never
/// changes the album); each track-level field falls back, in order, to
/// `matchedTrack` (resolved from the cached listing by track ID) and then
/// to whatever `current` already had, so a field the fresh state doesn't
/// supply is never blanked out. `isPlaying` is taken as-is — a confirmed
/// paused result is exactly as valid as a confirmed playing one.
func reconciledNowPlayingInfo(
    current: NowPlayingAlbumInfo,
    trackID: String?,
    trackTitle: String?,
    trackDurationMs: Int?,
    playbackPositionMs: Int?,
    isPlaying: Bool,
    matchedTrack: PlaybackTrackReference?
) -> NowPlayingAlbumInfo {
    NowPlayingAlbumInfo(
        albumID: current.albumID,
        albumURI: current.albumURI,
        albumTitle: current.albumTitle,
        artistName: current.artistName,
        artworkURL: current.artworkURL,
        trackID: trackID ?? current.trackID,
        trackTitle: trackTitle ?? matchedTrack?.title ?? current.trackTitle,
        trackDurationMs: trackDurationMs ?? matchedTrack?.durationMs ?? current.trackDurationMs,
        playbackPositionMs: playbackPositionMs,
        isPlaying: isPlaying,
        discNumber: matchedTrack?.discNumber ?? current.discNumber,
        trackNumber: matchedTrack?.trackNumber ?? current.trackNumber
    )
}

// MARK: - Playback confirmation unification (Phase 04B.1i)

/// Whether a late-arriving result should still be applied to `status`, or
/// ignored because a *different* confirmation source already confirmed the
/// same request first — e.g. independent Web API confirmation succeeding
/// before App Remote's own (slower, less reliable) activation result comes
/// back. A confirmed status is never downgraded by a later, less-certain
/// result for the same request.
func shouldApplyLateResult(currentStatus: AlbumPlaybackStatus) -> Bool {
    if case .confirmed = currentStatus { return false }
    return true
}

#if canImport(SpotifyiOS)
/// What `PlaybackManager` does with one `SpotifyAppRemoteActivationResult`
/// — a pure mapping, factored out so the rule itself (only these three
/// outcomes are definitive rejections; a connection hiccup or an
/// unresolved confirmation defers to independent Web API confirmation
/// rather than failing outright) can be tested without a live App Remote
/// connection.
enum AppRemoteActivationHandling: Equatable {
    case confirmedImmediately
    case rejected(message: String)
    case deferToWebAPIConfirmation
    case ignorable
}

func appRemoteActivationHandling(for result: SpotifyAppRemoteActivationResult) -> AppRemoteActivationHandling {
    switch result {
    case .confirmed:
        return .confirmedImmediately
    case .spotifyNotInstalled:
        return .rejected(message: "Spotify isn't installed on this device. Install Spotify to play albums.")
    case .authorizationFailed(let message):
        return .rejected(message: "Spotify authorization wasn't completed: \(message)")
    case .activationFailed:
        return .rejected(message: "Couldn't start playback. Please try again.")
    case .connectionUnavailable, .confirmationPending:
        // Neither is a definitive failure — the activation request may
        // well have succeeded despite App Remote's own connection/
        // confirmation not resolving (verified via physical-device
        // testing in Phase 04B.1i). Independent Web API confirmation is
        // the decisive signal for these two outcomes.
        return .deferToWebAPIConfirmation
    case .alreadyInFlight:
        return .ignorable
    }
}
#endif

// MARK: - Pending App Remote activation confirmation (Phase 04B.2b.3)

/// One outstanding App Remote cold-start activation awaiting independent
/// Web API confirmation — a pure mirror of `PlaybackManager`'s private
/// `PendingActivation`, carrying only what the consumption decision below
/// needs, so that decision is testable without constructing a full
/// `PlaybackRequestContext` or importing the (iOS-only) App Remote SDK.
struct PendingActivationSlot: Equatable {
    let requestID: PlaybackRequestID
    let albumURI: String
}

/// The three independent events that can resolve one outstanding pending
/// activation. Physical-device testing of cold-start activation
/// (Phase 04B.2b.3) found no single one of them reliable on its own: a
/// backgrounding `authorizeAndPlayURI` handoff doesn't always produce an
/// observable foreground-return scene-phase transition (e.g. when
/// Spotify was already authorized and no visible app switch occurs at
/// all), App Remote's own activation continuation can resolve as merely
/// `.deferToWebAPIConfirmation` rather than a definitive result, and a
/// late player-state event can still arrive afterward. Whichever fires
/// first must win, and the other two must become no-ops.
enum PendingActivationSignal: Equatable {
    case foregroundReturn
    case activationResultCompletion
    case appRemoteCorroboration(reportedAlbumURI: String)
}

/// What `PlaybackManager` should do about one pending activation slot in
/// response to one signal.
enum PendingActivationOutcome: Equatable {
    /// Consume the slot and start bounded Web API confirmation for this
    /// request.
    case startConfirmation(requestID: PlaybackRequestID)
    /// A pending activation existed but belongs to a request a newer
    /// `playAlbum` call has since superseded — consume (discard) it
    /// without starting confirmation.
    case discardSuperseded
    /// Nothing pending, or (for `.appRemoteCorroboration` only) the
    /// reported album doesn't match what's pending — leave it untouched;
    /// an unrelated ambient event must never consume a still-outstanding
    /// activation meant for something else.
    case ignore
}

/// Decides the outcome of one signal against one possibly-`nil` pending
/// activation slot — the single piece of logic shared by
/// `PlaybackManager.handleScenePhaseChange`, the post-activation-result
/// completion path in `performPlayAlbumViaAppRemote`, and the ambient App
/// Remote reconciliation observer. Each caller consumes the slot (sets its
/// own `pendingActivation` to `nil`) whenever this returns anything other
/// than `.ignore` — since all three read the same single slot before
/// deciding, whichever signal is actually delivered first is the only one
/// that can ever start confirmation for a given activation, regardless of
/// arrival order.
func pendingActivationOutcome(
    for signal: PendingActivationSignal,
    pending: PendingActivationSlot?,
    currentRequestID: PlaybackRequestID?
) -> PendingActivationOutcome {
    guard let pending else { return .ignore }
    switch signal {
    case .foregroundReturn, .activationResultCompletion:
        return pending.requestID == currentRequestID
            ? .startConfirmation(requestID: pending.requestID)
            : .discardSuperseded
    case .appRemoteCorroboration(let reportedAlbumURI):
        guard pending.requestID == currentRequestID,
              normalizedSpotifyURI(reportedAlbumURI) == normalizedSpotifyURI(pending.albumURI) else {
            return .ignore
        }
        return .startConfirmation(requestID: pending.requestID)
    }
}

// MARK: - Live playback synchronization (Phase 04B.2c)

/// Which of the app's three primary destinations is currently on screen —
/// all three stay mounted simultaneously (`VinylAppShell` only toggles
/// opacity/hit-testing), so this is driven by `VinylTabSelection.selection`
/// rather than any view's appear/disappear lifecycle. `PlaybackManager`
/// never imports SwiftUI's tab-selection type directly; `VinylAppShell`
/// translates the raw selection into this instead.
enum PlaybackSyncVisibleScreen: Equatable {
    case nowPlaying
    case other
}

/// The adaptive base synchronization interval (Phase 04B.2c §2) — 10s only
/// while Now Playing is both visible and actually playing; every other
/// combination (Collection/Discover visible, or Now Playing visible but
/// paused) uses the slower 30s cadence. Does not yet account for an
/// upcoming track transition — see `nextPlaybackSyncDelaySeconds`, which
/// combines this with that.
func playbackSyncBaseInterval(visibleScreen: PlaybackSyncVisibleScreen, isPlaying: Bool) -> TimeInterval {
    (visibleScreen == .nowPlaying && isPlaying) ? 10 : 30
}

/// Estimated seconds remaining in the current track, projected forward from
/// the last *known* position fetch using elapsed wall-clock time — `nil`
/// whenever that projection isn't meaningful (not playing, or duration/
/// position were never resolved), so a caller can treat `nil` as "no
/// targeted transition check available" rather than "track is ending now".
func secondsUntilExpectedTrackEnd(
    isPlaying: Bool,
    playbackPositionMs: Int?,
    trackDurationMs: Int?,
    elapsedSinceLastKnownPositionSeconds: TimeInterval
) -> TimeInterval? {
    guard isPlaying, let playbackPositionMs, let trackDurationMs, trackDurationMs > 0 else { return nil }
    let estimatedPositionMs = Double(playbackPositionMs) + elapsedSinceLastKnownPositionSeconds * 1000
    return (Double(trackDurationMs) - estimatedPositionMs) / 1000
}

/// Combines the adaptive base interval with a targeted one-shot check timed
/// to land just after the current track is expected to end (Phase 04B.2c
/// §2's "near an expected track transition" requirement) — whichever is
/// *sooner* wins, so an upcoming transition is never missed for up to the
/// full base interval, but an unknown/implausible transition never produces
/// a shorter-than-base delay either. `minimumDelaySeconds` is a floor
/// applied only to the targeted check, so a track reported as already at
/// (or past) its end can't drive this into a tight busy-loop.
func nextPlaybackSyncDelaySeconds(
    baseIntervalSeconds: TimeInterval,
    secondsUntilExpectedTrackEnd: TimeInterval?,
    minimumDelaySeconds: TimeInterval = 2,
    trackEndBufferSeconds: TimeInterval = 1.5
) -> TimeInterval {
    guard let secondsUntilExpectedTrackEnd else { return baseIntervalSeconds }
    let targeted = max(secondsUntilExpectedTrackEnd + trackEndBufferSeconds, minimumDelaySeconds)
    return min(baseIntervalSeconds, targeted)
}

/// Extends a computed delay to respect an active rate-limit cooldown —
/// reusing the same centralized `SpotifyRateLimitCoordinator` deadline every
/// other Web API caller already honors, so scheduled synchronization can
/// never itself retry into (or through) an active cooldown. Never
/// *shortens* the computed delay — a cooldown that has already passed (or
/// doesn't exist) leaves the normal adaptive delay untouched.
func playbackSyncDelayRespectingCooldown(
    computedDelaySeconds: TimeInterval,
    cooldownUntil: Date?,
    now: Date = .now
) -> TimeInterval {
    guard let cooldownUntil else { return computedDelaySeconds }
    return max(computedDelaySeconds, cooldownUntil.timeIntervalSince(now))
}

/// What one scheduled synchronization fetch should do with the freshly
/// reported Web API playback state — pure decision factored out of
/// `PlaybackManager.performScheduledSync` so the album-context rule (Phase
/// 04B.2c §3: never display a previous album's metadata as though it still
/// matches once Spotify reports playback elsewhere) is directly testable.
enum PlaybackSyncOutcome: Equatable {
    /// The reported context still matches the confirmed album — merge the
    /// fresh track/position/playing state via the existing reconciliation
    /// path, exactly as a control command's own reconciliation does.
    case reconcileWithinAlbum
    /// Spotify is actively playing something outside the confirmed album
    /// (or reported no context at all for actively-playing audio) — Now
    /// Playing should show a neutral external-playback state rather than
    /// the previous album's now-stale artwork/metadata.
    case markExternal(contextURI: String?, trackTitle: String?, isPlaying: Bool)
    /// Ambiguous (e.g. paused with no/mismatched context) — never
    /// confident enough to either reconcile or declare external; leave
    /// whatever's currently displayed untouched.
    case ignore
}

func playbackSyncOutcome(
    currentAlbumURI: String,
    reportedContextURI: String?,
    reportedTrackTitle: String?,
    isPlaying: Bool
) -> PlaybackSyncOutcome {
    if let reportedContextURI, normalizedSpotifyURI(reportedContextURI) == normalizedSpotifyURI(currentAlbumURI) {
        return .reconcileWithinAlbum
    }
    guard isPlaying else { return .ignore }
    return .markExternal(contextURI: reportedContextURI, trackTitle: reportedTrackTitle, isPlaying: true)
}

/// Whether a scheduled synchronization fetch should even be attempted right
/// now — `false` whenever a control command or a brand-new `playAlbum`
/// request is already in flight, so periodic synchronization can never race
/// a command's own reconciliation (Phase 04B.2c §2/§4: "do not allow
/// periodic synchronization to interfere with playback command execution
/// or existing command reconciliation").
func shouldPerformScheduledSync(isControlCommandInFlight: Bool, isPlaybackRequestInFlight: Bool) -> Bool {
    !isControlCommandInFlight && !isPlaybackRequestInFlight
}

/// Whether a just-finished synchronization loop iteration may clear
/// `PlaybackManager`'s own task handle — `false` whenever a newer loop
/// (identified by a higher generation token) has since been started,
/// mirroring the same stale-callback-can't-clear-newer-state pattern
/// `shouldApplyControlReconciliation` already uses for control commands.
/// Without this, a cancelled loop noticing its own cancellation
/// asynchronously could nil out a *different*, newly-started loop's task
/// reference.
func shouldClearSyncLoopTask(taskGeneration: Int, currentGeneration: Int) -> Bool {
    taskGeneration == currentGeneration
}
