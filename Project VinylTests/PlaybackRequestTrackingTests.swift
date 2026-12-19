import Testing
@testable import Project_Vinyl

/// Deterministic tests for the pure request-tracking/normalization logic
/// behind Phase 04B.1f's playback-confirmation corrections — exercised
/// without any live Spotify connection, since `SpotifyAppRemoteManager`
/// itself wraps the closed-source `SPTAppRemote` SDK and can't be
/// meaningfully faked in a test target.
struct PlaybackRequestTrackingTests {

    // MARK: - normalizedSpotifyURI

    @Test func normalizationTrimsWhitespace() {
        #expect(normalizedSpotifyURI("  spotify:album:4aawyAB9vmqN3uQ7FjRGTy  ") == normalizedSpotifyURI("spotify:album:4aawyAB9vmqN3uQ7FjRGTy"))
    }

    @Test func normalizationIsCaseSensitiveForTheIdentifierItself() {
        // Spotify's base62 IDs are case-sensitive — normalization must
        // never fold case, which would let two different albums compare
        // as equal.
        #expect(normalizedSpotifyURI("spotify:album:AAAAAAAAAAAAAAAAAAAAAA") != normalizedSpotifyURI("spotify:album:aaaaaaaaaaaaaaaaaaaaaa"))
    }

    @Test func normalizationIsStableUnderRepeatedApplication() {
        let once = normalizedSpotifyURI("spotify:album:4aawyAB9vmqN3uQ7FjRGTy")
        let twice = normalizedSpotifyURI(once)
        #expect(once == twice)
    }

    @Test func normalizationFallsBackToTrimmedRawWhenURLParsingFails() {
        // `URL(string:)` is lenient on this platform (it percent-escapes
        // and accepts almost any non-empty string) — an empty string
        // (after trimming) is one of the few inputs it reliably rejects,
        // which is what exercises the fallback branch.
        #expect(normalizedSpotifyURI("   ") == "")
    }

    // MARK: - PlaybackRequestTracker: basic confirmation

    @Test func freshRequestIsConfirmedByItsOwnMatchingAlbumURI() {
        var tracker = PlaybackRequestTracker()
        let requestID = tracker.begin(albumURI: "spotify:album:AAA")
        #expect(tracker.confirms(requestID: requestID, reportedAlbumURI: "spotify:album:AAA"))
    }

    @Test func requestIsNotConfirmedByADifferentAlbum() {
        var tracker = PlaybackRequestTracker()
        let requestID = tracker.begin(albumURI: "spotify:album:AAA")
        // Guards "never confirm a different album merely because it
        // contains the same track" at the album-identity level: a
        // completely different album URI must never confirm this request.
        #expect(!tracker.confirms(requestID: requestID, reportedAlbumURI: "spotify:album:BBB"))
    }

    @Test func confirmationNormalizesBothSidesBeforeComparing() {
        var tracker = PlaybackRequestTracker()
        let requestID = tracker.begin(albumURI: "  spotify:album:AAA  ")
        #expect(tracker.confirms(requestID: requestID, reportedAlbumURI: "spotify:album:AAA"))
    }

    @Test func noTrackedRequestConfirmsNothing() {
        let tracker = PlaybackRequestTracker()
        var strayTracker = PlaybackRequestTracker()
        let strayID = strayTracker.begin(albumURI: "spotify:album:AAA")
        #expect(!tracker.confirms(requestID: strayID, reportedAlbumURI: "spotify:album:AAA"))
    }

    // MARK: - Delayed confirmation

    @Test func delayedConfirmationForTheSameRequestIsStillAccepted() {
        var tracker = PlaybackRequestTracker()
        let requestID = tracker.begin(albumURI: "spotify:album:AAA")
        // Simulates a confirmation timeout elapsing — the tracker itself
        // has no time dimension, so "later" is simply "the tracker hasn't
        // been given a new request in between".
        #expect(tracker.confirms(requestID: requestID, reportedAlbumURI: "spotify:album:AAA"))
    }

    // MARK: - Superseded requests

    @Test func supersededRequestCannotBeConfirmedByAStaleCallback() {
        var tracker = PlaybackRequestTracker()
        let firstRequestID = tracker.begin(albumURI: "spotify:album:AAA")
        let secondRequestID = tracker.begin(albumURI: "spotify:album:BBB")

        // A late callback carrying the *first* request's ID must never
        // confirm or overwrite the newer, second request — even though the
        // reported album happens to be the one the stale request itself
        // asked for.
        #expect(!tracker.confirms(requestID: firstRequestID, reportedAlbumURI: "spotify:album:AAA"))
        #expect(secondRequestID != firstRequestID)
    }

    @Test func newRequestForADifferentAlbumIsConfirmedIndependently() {
        var tracker = PlaybackRequestTracker()
        _ = tracker.begin(albumURI: "spotify:album:AAA")
        let secondRequestID = tracker.begin(albumURI: "spotify:album:BBB")

        #expect(tracker.confirms(requestID: secondRequestID, reportedAlbumURI: "spotify:album:BBB"))
        #expect(!tracker.confirms(requestID: secondRequestID, reportedAlbumURI: "spotify:album:AAA"))
    }

    @Test func eachBeginCallProducesADistinctRequestID() {
        var tracker = PlaybackRequestTracker()
        let first = tracker.begin(albumURI: "spotify:album:AAA")
        let second = tracker.begin(albumURI: "spotify:album:AAA")
        #expect(first != second)
    }
}
