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
