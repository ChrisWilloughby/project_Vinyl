import Foundation
import Testing
@testable import Project_Vinyl

/// Deterministic tests for the pure transport-routing and confirmation-
/// matching logic behind Phase 04B.1h's hybrid playback architecture.
/// `PlaybackManager.performPlayAlbum` calls these exact functions — they
/// aren't a parallel reimplementation — so these tests exercise the real
/// routing rule without needing a live network call or Spotify connection.
struct WebAPIPlaybackRoutingTests {

    // MARK: - Transport routing

    @Test func noErrorProceedsToConfirmation() {
        #expect(webAPIPlaybackRoutingDecision(for: nil) == .proceedToConfirmation)
    }

    @Test func noActiveDeviceFallsBackToAppRemoteActivation() {
        #expect(webAPIPlaybackRoutingDecision(for: SpotifyAPIError.noActiveDevice) == .fallBackToAppRemoteActivation)
    }

    @Test func rateLimitCooldownIsRoutedAsRateLimitedNotActivation() {
        let cooldownUntil = Date().addingTimeInterval(30)
        #expect(webAPIPlaybackRoutingDecision(for: SpotifyAPIError.rateLimitCooldown(cooldownUntil: cooldownUntil)) == .rateLimited(cooldownUntil: cooldownUntil))
    }

    @Test func authenticationFailureIsRejectedNotActivation() {
        // An auth failure must never be treated as "no active device" —
        // only an explicit no-active-device report may trigger Spotify
        // activation.
        #expect(webAPIPlaybackRoutingDecision(for: SpotifyAPIError.notAuthorized) == .rejected)
    }

    @Test func networkFailureIsRejectedNotActivation() {
        let underlying = NSError(domain: "test", code: -1009)
        #expect(webAPIPlaybackRoutingDecision(for: SpotifyAPIError.transportError(underlying: underlying)) == .rejected)
    }

    @Test func genericHTTPErrorIsRejectedNotActivation() {
        #expect(webAPIPlaybackRoutingDecision(for: SpotifyAPIError.httpError(status: 500, url: "https://api.spotify.com/v1/me/player/play", message: nil)) == .rejected)
    }

    @Test func restrictedResponseIsRejectedNotActivation() {
        #expect(webAPIPlaybackRoutingDecision(for: SpotifyAPIError.restricted(status: 403, url: "https://api.spotify.com/v1/me/player/play", reason: "PREMIUM_REQUIRED", message: nil)) == .rejected)
    }

    // MARK: - Confirmation matching

    @Test func confirmsWhenPlayingTheRequestedAlbum() {
        #expect(webAPIConfirmsPlayback(isPlaying: true, contextURI: "spotify:album:AAA", requestedAlbumURI: "spotify:album:AAA"))
    }

    @Test func doesNotConfirmWhenNotPlaying() {
        // Guards "verify actual playback status", not just album identity —
        // a paused/stopped report for the right album is still not
        // confirmation.
        #expect(!webAPIConfirmsPlayback(isPlaying: false, contextURI: "spotify:album:AAA", requestedAlbumURI: "spotify:album:AAA"))
    }

    @Test func doesNotConfirmADifferentPlayingAlbum() {
        // A stale "something is playing" read for a *different* album must
        // never be mistaken for confirmation of this one.
        #expect(!webAPIConfirmsPlayback(isPlaying: true, contextURI: "spotify:album:BBB", requestedAlbumURI: "spotify:album:AAA"))
    }

    @Test func doesNotConfirmWhenContextIsMissing() {
        #expect(!webAPIConfirmsPlayback(isPlaying: true, contextURI: nil, requestedAlbumURI: "spotify:album:AAA"))
    }

    @Test func confirmationNormalizesBothURIsBeforeComparing() {
        #expect(webAPIConfirmsPlayback(isPlaying: true, contextURI: "  spotify:album:AAA  ", requestedAlbumURI: "spotify:album:AAA"))
    }
}
