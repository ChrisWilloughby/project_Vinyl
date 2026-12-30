import Foundation
import Testing
@testable import Project_Vinyl

/// Deterministic tests for Phase 04B.2e.2a.1 — the "Playing Elsewhere"
/// playback-reclamation fix. Root cause: `AlbumSleeveView`'s "Play Album"
/// button computed its own disabled state from a bare `isReplayOfConfirmedAlbum`
/// check with no external-playback bypass of its own, while
/// `PlaybackManager.playAlbum`'s internal guard already had one (added in
/// Phase 04B.2c) — the two were only coincidentally in sync. Once live
/// synchronization confirmed playback drifted outside the last confirmed
/// album, that left "Play Album" permanently disabled for exactly the
/// album the user was most likely trying to reclaim, even though
/// `playAlbum` itself would have happily started it.
///
/// These exercise the exact functions both call now
/// (`isPlaybackRequestBlockedAsReplay`, `canUsePlaybackControls`,
/// `resolvedNowPlayingDisplayState`) — not a parallel reimplementation.
struct PlaybackReclamationTests {

    // MARK: - isPlaybackRequestBlockedAsReplay (Play Album button / playAlbum's own guard)

    @Test func playingElsewherePermitsRequestingADifferentAlbum() {
        #expect(!isPlaybackRequestBlockedAsReplay(
            requestedAlbumURI: "spotify:album:BBB",
            lastConfirmedAlbumURI: "spotify:album:AAA",
            isExternalPlaybackActive: true
        ))
    }

    @Test func playingElsewherePermitsReplayingThePreviouslyConfirmedAlbum() {
        // The exact regression: without the external bypass, this reads as
        // a no-op replay and leaves "Play Album" disabled for exactly the
        // album the user is most likely trying to reclaim.
        #expect(!isPlaybackRequestBlockedAsReplay(
            requestedAlbumURI: "spotify:album:AAA",
            lastConfirmedAlbumURI: "spotify:album:AAA",
            isExternalPlaybackActive: true
        ))
    }

    @Test func withoutExternalPlaybackReplayingTheConfirmedAlbumIsStillBlocked() {
        // Normal (non-external) album-switching/replay behavior is
        // completely unchanged by this fix.
        #expect(isPlaybackRequestBlockedAsReplay(
            requestedAlbumURI: "spotify:album:AAA",
            lastConfirmedAlbumURI: "spotify:album:AAA",
            isExternalPlaybackActive: false
        ))
    }

    @Test func withoutExternalPlaybackADifferentAlbumIsNeverBlocked() {
        #expect(!isPlaybackRequestBlockedAsReplay(
            requestedAlbumURI: "spotify:album:BBB",
            lastConfirmedAlbumURI: "spotify:album:AAA",
            isExternalPlaybackActive: false
        ))
    }

    @Test func noConfirmedAlbumYetIsNeverBlockedRegardlessOfExternalState() {
        #expect(!isPlaybackRequestBlockedAsReplay(requestedAlbumURI: "spotify:album:AAA", lastConfirmedAlbumURI: nil, isExternalPlaybackActive: false))
        #expect(!isPlaybackRequestBlockedAsReplay(requestedAlbumURI: "spotify:album:AAA", lastConfirmedAlbumURI: nil, isExternalPlaybackActive: true))
    }

    // MARK: - canUsePlaybackControls (external playback controls stay disabled)

    @Test func controlsRemainDisabledWhilePlayingElsewhereEvenWithAConfirmedSession() {
        // Playback initiation and control eligibility are independent —
        // confirmed-and-idle would normally enable controls, but external
        // playback must still veto them (no reliable album/track context
        // to act on).
        #expect(!canUsePlaybackControls(isCurrentRequestConfirmed: true, isControlInFlight: false, isExternalPlaybackActive: true))
    }

    @Test func controlsBehaveExactlyAsBeforeWhenNotExternal() {
        // Every pre-existing two-argument call site (and all of their
        // tests) must see identical behavior — `isExternalPlaybackActive`
        // defaults to `false`.
        #expect(canUsePlaybackControls(isCurrentRequestConfirmed: true, isControlInFlight: false))
        #expect(!canUsePlaybackControls(isCurrentRequestConfirmed: false, isControlInFlight: false))
    }

    // MARK: - resolvedNowPlayingDisplayState (external display persists through reclamation)

    private static let confirmedAlbum = NowPlayingAlbumInfo(
        albumID: "album-1",
        albumURI: "spotify:album:AAA",
        albumTitle: "Blue Hours",
        artistName: "Mara Vale",
        isPlaying: true
    )

    private static let externalSnapshot = ExternalPlaybackSnapshot(
        contextURI: "spotify:album:ZZZ",
        trackTitle: "Someone Else's Track",
        isPlaying: true
    )

    @Test func externalSnapshotTakesPriorityOverAStaleConfirmedAlbum() {
        #expect(resolvedNowPlayingDisplayState(externalPlayback: Self.externalSnapshot, lastConfirmedInfo: Self.confirmedAlbum, status: .confirmed(Self.confirmedAlbum)) == .external(Self.externalSnapshot))
    }

    @Test func externalDisplayPersistsWhileAReclaimRequestIsStillInFlight() {
        // The fix itself: `PlaybackManager.playAlbum` no longer clears
        // `externalPlayback` the instant a new request begins — it's only
        // cleared once that request is itself confirmed (see `status`'s
        // `didSet`) — so the in-flight `.starting` status must still
        // resolve to `.external` rather than falling through to the
        // stale, no-longer-accurate `lastConfirmedInfo`.
        #expect(resolvedNowPlayingDisplayState(externalPlayback: Self.externalSnapshot, lastConfirmedInfo: Self.confirmedAlbum, status: .starting) == .external(Self.externalSnapshot))
    }

    @Test func externalDisplayPersistsAfterAFailedReclaimAttempt() {
        // Failed reclamation must never falsely confirm playback, and
        // must preserve an accurate representation of the last known
        // state — here, that's still "Playing Elsewhere", not the stale
        // previously confirmed album.
        #expect(resolvedNowPlayingDisplayState(externalPlayback: Self.externalSnapshot, lastConfirmedInfo: Self.confirmedAlbum, status: .rejected(message: "Couldn't start playback. Please try again.")) == .external(Self.externalSnapshot))
    }

    @Test func successfulReclamationShowsTheNewlyConfirmedAlbumOnceExternalIsCleared() {
        // Once the new request is actually confirmed, `PlaybackManager`
        // clears `externalPlayback` as part of the same `status` `didSet`
        // that records the new `lastConfirmedInfo` — this models the
        // state immediately after that clears.
        let reclaimed = NowPlayingAlbumInfo(albumID: "album-2", albumURI: "spotify:album:BBB", albumTitle: "Night Drive", artistName: "Mara Vale", isPlaying: true)
        #expect(resolvedNowPlayingDisplayState(externalPlayback: nil, lastConfirmedInfo: reclaimed, status: .confirmed(reclaimed)) == .confirmed(reclaimed))
    }

    @Test func noExternalPlaybackAndNothingConfirmedFallsBackToStatus() {
        // Baseline (pre-existing) behavior, unaffected by this fix.
        #expect(resolvedNowPlayingDisplayState(externalPlayback: nil, lastConfirmedInfo: nil, status: .starting) == .awaitingConfirmation)
        #expect(resolvedNowPlayingDisplayState(externalPlayback: nil, lastConfirmedInfo: nil, status: .idle) == .empty)
    }

    // MARK: - Overlapping/superseded requests remain protected

    @Test func requestSupersessionProtectionIsUnaffectedByPlayingElsewhere() {
        // The pre-existing "a newer request always wins" protection is
        // orthogonal to the external-playback bypass — reclaiming from
        // "Playing Elsewhere" must never weaken it.
        var tracker = PlaybackRequestTracker()
        let reclaimRequestID = tracker.begin(albumURI: "spotify:album:AAA")
        let supersedingRequestID = tracker.begin(albumURI: "spotify:album:BBB")
        #expect(!shouldApplyControlReconciliation(commandRequestID: reclaimRequestID, currentRequestID: supersedingRequestID))
        #expect(shouldApplyControlReconciliation(commandRequestID: supersedingRequestID, currentRequestID: supersedingRequestID))
    }
}
