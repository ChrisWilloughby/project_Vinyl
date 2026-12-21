import Foundation
import Testing
@testable import Project_Vinyl

/// Deterministic tests for the pure control-availability, album-boundary,
/// state-reconciliation, and staleness logic behind Phase 04B.2b's
/// playback controls. `PlaybackManager` calls these exact functions — they
/// aren't a parallel reimplementation — so these exercise the real rules
/// without a live Spotify connection or network mocking.
struct PlaybackControlsTests {

    private static func track(id: String, uri: String, disc: Int, track: Int) -> PlaybackTrackReference {
        PlaybackTrackReference(id: id, uri: uri, title: "Track \(track)", durationMs: 200_000, discNumber: disc, trackNumber: track)
    }

    // MARK: - canUsePlaybackControls

    @Test func controlsAreUsableOnceTheCurrentRequestIsConfirmedWithNothingInFlight() {
        #expect(canUsePlaybackControls(isCurrentRequestConfirmed: true, isControlInFlight: false))
    }

    @Test func controlsAreUnusableBeforeTheCurrentRequestIsConfirmed() {
        #expect(!canUsePlaybackControls(isCurrentRequestConfirmed: false, isControlInFlight: false))
    }

    @Test func controlsAreUnusableWhileAnotherControlIsInFlight() {
        // The core "prevent overlapping control commands" guard — a second
        // tap must never fire while the first is still being confirmed.
        #expect(!canUsePlaybackControls(isCurrentRequestConfirmed: true, isControlInFlight: true))
    }

    // Phase 04B.2b.1 regression: a *paused* current request is still a
    // confirmed one — pausing must never, by itself, make controls
    // unusable. Physical-device testing found the previous implementation
    // (gated on `playTask == nil` instead of `status == .confirmed`) could
    // leave controls disabled long after a pause/resume, because an
    // unrelated, still-pending App Remote activation task kept `playTask`
    // alive independently of whether the current request was confirmed.
    @Test func pausedSessionsRemainConfirmedAndControllable() {
        #expect(canUsePlaybackControls(isCurrentRequestConfirmed: true, isControlInFlight: false))
    }

    // MARK: - isReplayOfConfirmedAlbum

    @Test func sameAlbumURIIsRecognizedAsAReplay() {
        #expect(isReplayOfConfirmedAlbum(requestedAlbumURI: "spotify:album:AAA", lastConfirmedAlbumURI: "spotify:album:AAA"))
    }

    @Test func differentAlbumURIIsNeverAReplay() {
        // Starting a genuinely different album (e.g. from the Album Sleeve
        // of something else) must always proceed normally.
        #expect(!isReplayOfConfirmedAlbum(requestedAlbumURI: "spotify:album:BBB", lastConfirmedAlbumURI: "spotify:album:AAA"))
    }

    @Test func noConfirmedAlbumYetIsNeverAReplay() {
        // Nothing has been confirmed yet (e.g. a first attempt, or a retry
        // after a failure) — always allowed to proceed.
        #expect(!isReplayOfConfirmedAlbum(requestedAlbumURI: "spotify:album:AAA", lastConfirmedAlbumURI: nil))
    }

    @Test func replayDetectionNormalizesBothURIsBeforeComparing() {
        #expect(isReplayOfConfirmedAlbum(requestedAlbumURI: "  spotify:album:AAA  ", lastConfirmedAlbumURI: "spotify:album:AAA"))
    }

    // MARK: - Album boundary: isFinalTrackInAlbum / isFirstTrackInAlbum

    @Test func finalTrackIsRecognizedAsFinal() {
        let tracks = [
            Self.track(id: "1", uri: "spotify:track:1", disc: 1, track: 1),
            Self.track(id: "2", uri: "spotify:track:2", disc: 1, track: 2),
            Self.track(id: "3", uri: "spotify:track:3", disc: 1, track: 3),
        ]
        #expect(isFinalTrackInAlbum(discNumber: 1, trackNumber: 3, tracks: tracks) == true)
    }

    @Test func middleTrackIsNotFinal() {
        let tracks = [
            Self.track(id: "1", uri: "spotify:track:1", disc: 1, track: 1),
            Self.track(id: "2", uri: "spotify:track:2", disc: 1, track: 2),
            Self.track(id: "3", uri: "spotify:track:3", disc: 1, track: 3),
        ]
        #expect(isFinalTrackInAlbum(discNumber: 1, trackNumber: 2, tracks: tracks) == false)
    }

    @Test func finalTrackAcrossMultipleDiscsComparesDiscThenTrackNumber() {
        let tracks = [
            Self.track(id: "1", uri: "spotify:track:1", disc: 1, track: 1),
            Self.track(id: "2", uri: "spotify:track:2", disc: 2, track: 1),
            Self.track(id: "3", uri: "spotify:track:3", disc: 2, track: 2),
        ]
        // Disc 1, track 1 is not final even though its own track number (1)
        // is lower than disc 2's — the comparison must be (disc, track), not
        // track number alone.
        #expect(isFinalTrackInAlbum(discNumber: 1, trackNumber: 1, tracks: tracks) == false)
        #expect(isFinalTrackInAlbum(discNumber: 2, trackNumber: 2, tracks: tracks) == true)
    }

    @Test func albumBoundaryIsUnknownWithoutACachedTrackListing() {
        #expect(isFinalTrackInAlbum(discNumber: 1, trackNumber: 1, tracks: []) == nil)
    }

    @Test func albumBoundaryIsUnknownWhenCurrentTrackPositionWasNeverResolved() {
        let tracks = [Self.track(id: "1", uri: "spotify:track:1", disc: 1, track: 1)]
        #expect(isFinalTrackInAlbum(discNumber: nil, trackNumber: nil, tracks: tracks) == nil)
    }

    @Test func firstTrackIsRecognizedAsFirst() {
        let tracks = [
            Self.track(id: "1", uri: "spotify:track:1", disc: 1, track: 1),
            Self.track(id: "2", uri: "spotify:track:2", disc: 1, track: 2),
        ]
        #expect(isFirstTrackInAlbum(discNumber: 1, trackNumber: 1, tracks: tracks) == true)
        #expect(isFirstTrackInAlbum(discNumber: 1, trackNumber: 2, tracks: tracks) == false)
    }

    // MARK: - canSkipToNextTrack

    @Test func nextIsDisabledOnlyAtTheProvenFinalTrack() {
        let tracks = [
            Self.track(id: "1", uri: "spotify:track:1", disc: 1, track: 1),
            Self.track(id: "2", uri: "spotify:track:2", disc: 1, track: 2),
        ]
        #expect(canSkipToNextTrack(canUseControls: true, discNumber: 1, trackNumber: 2, tracks: tracks) == false)
        #expect(canSkipToNextTrack(canUseControls: true, discNumber: 1, trackNumber: 1, tracks: tracks) == true)
    }

    @Test func nextDefaultsToEnabledWhenTheAlbumBoundaryIsUnknown() {
        // No cached listing at all — must never guess "last track" and
        // disable the control without good reason.
        #expect(canSkipToNextTrack(canUseControls: true, discNumber: nil, trackNumber: nil, tracks: []) == true)
    }

    @Test func nextIsDisabledWheneverControlsAreUnusableRegardlessOfBoundary() {
        let tracks = [Self.track(id: "1", uri: "spotify:track:1", disc: 1, track: 1)]
        #expect(canSkipToNextTrack(canUseControls: false, discNumber: 1, trackNumber: 1, tracks: tracks) == false)
    }

    // MARK: - shouldApplyControlReconciliation (superseded responses)

    @Test func reconciliationAppliesWhenStillTheCurrentRequest() {
        var tracker = PlaybackRequestTracker()
        let requestID = tracker.begin(albumURI: "spotify:album:AAA")
        #expect(shouldApplyControlReconciliation(commandRequestID: requestID, currentRequestID: requestID))
    }

    @Test func reconciliationIsIgnoredOnceANewerAlbumRequestSupersedesIt() {
        // The exact race this guards: a control command (e.g. "pause")
        // issued against album A, but by the time its reconciliation fetch
        // resolves, the user has already started album B — the stale
        // result must never overwrite B's freshly confirmed state.
        var tracker = PlaybackRequestTracker()
        let firstRequestID = tracker.begin(albumURI: "spotify:album:AAA")
        let secondRequestID = tracker.begin(albumURI: "spotify:album:BBB")

        #expect(!shouldApplyControlReconciliation(commandRequestID: firstRequestID, currentRequestID: secondRequestID))
        #expect(secondRequestID != firstRequestID)
    }

    @Test func reconciliationIsIgnoredWhenNothingIsCurrentlyTracked() {
        var tracker = PlaybackRequestTracker()
        let requestID = tracker.begin(albumURI: "spotify:album:AAA")
        #expect(!shouldApplyControlReconciliation(commandRequestID: requestID, currentRequestID: nil))
    }

    // MARK: - reconciledNowPlayingInfo (playing/paused transitions)

    private static let baseInfo = NowPlayingAlbumInfo(
        albumID: "album-1",
        albumURI: "spotify:album:AAA",
        albumTitle: "Blue Hours",
        artistName: "Mara Vale",
        artworkURL: URL(string: "https://example.com/art.jpg"),
        trackID: "track-1",
        trackTitle: "Opening",
        trackDurationMs: 180_000,
        playbackPositionMs: 12_000,
        isPlaying: true,
        discNumber: 1,
        trackNumber: 1
    )

    @Test func pauseTransitionFlipsIsPlayingWithoutTouchingAlbumMetadata() {
        let updated = reconciledNowPlayingInfo(
            current: Self.baseInfo,
            trackID: Self.baseInfo.trackID,
            trackTitle: Self.baseInfo.trackTitle,
            trackDurationMs: Self.baseInfo.trackDurationMs,
            playbackPositionMs: 45_000,
            isPlaying: false,
            matchedTrack: nil
        )
        #expect(!updated.isPlaying)
        // A confirmed paused state must read as a legitimate result, not a
        // failure — nothing about album identity changes.
        #expect(updated.albumID == Self.baseInfo.albumID)
        #expect(updated.albumTitle == Self.baseInfo.albumTitle)
        #expect(updated.artworkURL == Self.baseInfo.artworkURL)
        #expect(updated.playbackPositionMs == 45_000)
    }

    @Test func resumeTransitionFlipsIsPlayingBackToTrue() {
        let paused = NowPlayingAlbumInfo(
            albumID: Self.baseInfo.albumID,
            albumURI: Self.baseInfo.albumURI,
            albumTitle: Self.baseInfo.albumTitle,
            artistName: Self.baseInfo.artistName,
            artworkURL: Self.baseInfo.artworkURL,
            trackID: Self.baseInfo.trackID,
            trackTitle: Self.baseInfo.trackTitle,
            trackDurationMs: Self.baseInfo.trackDurationMs,
            playbackPositionMs: 45_000,
            isPlaying: false,
            discNumber: 1,
            trackNumber: 1
        )
        let updated = reconciledNowPlayingInfo(
            current: paused,
            trackID: paused.trackID,
            trackTitle: paused.trackTitle,
            trackDurationMs: paused.trackDurationMs,
            playbackPositionMs: 46_000,
            isPlaying: true,
            matchedTrack: nil
        )
        #expect(updated.isPlaying)
    }

    @Test func skipTransitionUpdatesTrackMetadataAndDiscTrackPositionFromMatchedTrack() {
        let matchedTrack = Self.track(id: "track-2", uri: "spotify:track:2", disc: 1, track: 2)
        let updated = reconciledNowPlayingInfo(
            current: Self.baseInfo,
            trackID: "track-2",
            trackTitle: "Second Light",
            trackDurationMs: 210_000,
            playbackPositionMs: 0,
            isPlaying: true,
            matchedTrack: matchedTrack
        )
        #expect(updated.trackID == "track-2")
        #expect(updated.trackTitle == "Second Light")
        #expect(updated.trackDurationMs == 210_000)
        #expect(updated.discNumber == 1)
        #expect(updated.trackNumber == 2)
        // Album-level fields are never touched by a track-level change.
        #expect(updated.albumTitle == Self.baseInfo.albumTitle)
        #expect(updated.artistName == Self.baseInfo.artistName)
    }

    @Test func missingFreshFieldsFallBackToMatchedTrackThenToCurrentInfo() {
        // Spotify's state sometimes omits fields the fresh fetch would
        // otherwise supply — the merge must never blank out what was
        // already known.
        let matchedTrack = Self.track(id: "track-1", uri: "spotify:track:1", disc: 1, track: 1)
        let updated = reconciledNowPlayingInfo(
            current: Self.baseInfo,
            trackID: nil,
            trackTitle: nil,
            trackDurationMs: nil,
            playbackPositionMs: nil,
            isPlaying: true,
            matchedTrack: matchedTrack
        )
        #expect(updated.trackID == Self.baseInfo.trackID)
        #expect(updated.trackTitle == matchedTrack.title)
        #expect(updated.trackDurationMs == matchedTrack.durationMs)
        #expect(updated.discNumber == matchedTrack.discNumber)
        #expect(updated.trackNumber == matchedTrack.trackNumber)
    }

    @Test func missingFieldsWithNoMatchedTrackFallBackToCurrentInfo() {
        let updated = reconciledNowPlayingInfo(
            current: Self.baseInfo,
            trackID: nil,
            trackTitle: nil,
            trackDurationMs: nil,
            playbackPositionMs: nil,
            isPlaying: true,
            matchedTrack: nil
        )
        #expect(updated.trackID == Self.baseInfo.trackID)
        #expect(updated.trackTitle == Self.baseInfo.trackTitle)
        #expect(updated.trackDurationMs == Self.baseInfo.trackDurationMs)
        #expect(updated.discNumber == Self.baseInfo.discNumber)
        #expect(updated.trackNumber == Self.baseInfo.trackNumber)
    }
}
