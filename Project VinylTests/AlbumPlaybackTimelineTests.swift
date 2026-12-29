import Foundation
import Testing
@testable import Project_Vinyl

/// Deterministic tests for the pure album-level timeline, local position
/// projection, and display-fallback decisions behind Phase 04B.2d's album
/// progress component. `VinylAlbumProgressView` calls these exact
/// functions — these exercise the real rules without any SwiftUI rendering
/// or live Spotify connection.
struct AlbumPlaybackTimelineTests {

    private func track(_ id: String, disc: Int = 1, track: Int, durationMs: Int) -> PlaybackTrackReference {
        PlaybackTrackReference(id: id, uri: "spotify:track:\(id)", title: "Track \(id)", durationMs: durationMs, discNumber: disc, trackNumber: track)
    }

    // MARK: - buildAlbumTimeline

    @Test func emptyTrackListProducesNoTimeline() {
        #expect(buildAlbumTimeline(tracks: []) == nil)
    }

    @Test func allZeroDurationTracksProduceNoTimeline() {
        let tracks = [track("a", track: 1, durationMs: 0), track("b", track: 2, durationMs: 0)]
        #expect(buildAlbumTimeline(tracks: tracks) == nil)
    }

    @Test func unequalTrackDurationsAccumulateCumulativeStarts() {
        let tracks = [
            track("a", track: 1, durationMs: 100_000),
            track("b", track: 2, durationMs: 250_000),
            track("c", track: 3, durationMs: 50_000)
        ]
        let timeline = buildAlbumTimeline(tracks: tracks)
        #expect(timeline?.totalDurationMs == 400_000)
        #expect(timeline?.tracks.map(\.cumulativeStartMs) == [0, 100_000, 350_000])
    }

    @Test func multiDiscAlbumsOrderDiscsBeforeTrackNumberWithinEachDisc() {
        let tracks = [
            track("d2t1", disc: 2, track: 1, durationMs: 100_000),
            track("d1t2", disc: 1, track: 2, durationMs: 100_000),
            track("d1t1", disc: 1, track: 1, durationMs: 100_000),
            track("d2t2", disc: 2, track: 2, durationMs: 100_000)
        ]
        let timeline = buildAlbumTimeline(tracks: tracks)
        #expect(timeline?.tracks.map(\.reference.id) == ["d1t1", "d1t2", "d2t1", "d2t2"])
        #expect(timeline?.tracks.map(\.cumulativeStartMs) == [0, 100_000, 200_000, 300_000])
    }

    @Test func negativeOrInvalidDurationsAreTreatedAsZeroRatherThanShiftingTimelineBackward() {
        let tracks = [
            track("a", track: 1, durationMs: -5_000),
            track("b", track: 2, durationMs: 100_000)
        ]
        let timeline = buildAlbumTimeline(tracks: tracks)
        #expect(timeline?.tracks.first?.cumulativeStartMs == 0)
        #expect(timeline?.tracks.last?.cumulativeStartMs == 0)
        #expect(timeline?.totalDurationMs == 100_000)
    }

    @Test func normalizedTrackStartsAreProportionalToCumulativeDuration() {
        let tracks = [
            track("a", track: 1, durationMs: 100_000),
            track("b", track: 2, durationMs: 300_000)
        ]
        let timeline = buildAlbumTimeline(tracks: tracks)
        #expect(timeline?.normalizedTrackStarts == [0, 0.25])
    }

    @Test func aSingleZeroDurationTrackAmongValidOnesDoesNotShiftLaterBoundaries() {
        // One malformed (zero-duration) track shouldn't corrupt the
        // cumulative starts of the tracks around it — it simply occupies
        // no span of its own, rather than fabricating a duration or
        // discarding the whole timeline (only an *all*-zero listing does
        // that, per `allZeroDurationTracksProduceNoTimeline`).
        let tracks = [
            track("a", track: 1, durationMs: 100_000),
            track("b", track: 2, durationMs: 0),
            track("c", track: 3, durationMs: 100_000)
        ]
        let timeline = buildAlbumTimeline(tracks: tracks)
        #expect(timeline?.tracks.map(\.cumulativeStartMs) == [0, 100_000, 100_000])
        #expect(timeline?.totalDurationMs == 200_000)
    }

    // MARK: - resolveCurrentTrackIndex

    @Test func resolvesByConfirmedTrackIDFirst() {
        let tracks = [track("a", track: 1, durationMs: 100_000), track("b", track: 2, durationMs: 100_000)]
        let timeline = buildAlbumTimeline(tracks: tracks)!
        #expect(resolveCurrentTrackIndex(in: timeline, confirmedTrackID: "b", discNumber: nil, trackNumber: nil) == 1)
    }

    @Test func fallsBackToDiscAndTrackNumberWhenIDDoesNotMatch() {
        let tracks = [track("a", track: 1, durationMs: 100_000), track("b", track: 2, durationMs: 100_000)]
        let timeline = buildAlbumTimeline(tracks: tracks)!
        #expect(resolveCurrentTrackIndex(in: timeline, confirmedTrackID: "unknown-id", discNumber: 1, trackNumber: 2) == 1)
    }

    @Test func unknownTrackIdentityResolvesToNil() {
        let tracks = [track("a", track: 1, durationMs: 100_000)]
        let timeline = buildAlbumTimeline(tracks: tracks)!
        #expect(resolveCurrentTrackIndex(in: timeline, confirmedTrackID: nil, discNumber: nil, trackNumber: nil) == nil)
        #expect(resolveCurrentTrackIndex(in: timeline, confirmedTrackID: "nonexistent", discNumber: 9, trackNumber: 9) == nil)
    }

    // MARK: - albumPlaybackProgress (first / middle / final tracks)

    private func threeTrackTimeline() -> AlbumTimeline {
        buildAlbumTimeline(tracks: [
            track("a", track: 1, durationMs: 100_000),
            track("b", track: 2, durationMs: 200_000),
            track("c", track: 3, durationMs: 100_000)
        ])!
    }

    @Test func firstTrackElapsedIsJustItsOwnPosition() {
        let timeline = threeTrackTimeline()
        let progress = albumPlaybackProgress(timeline: timeline, currentTrackIndex: 0, projectedTrackPositionMs: 30_000)
        #expect(progress?.elapsedMs == 30_000)
        #expect(progress?.remainingMs == 370_000)
        #expect(progress?.currentTrackIndex == 0)
        #expect(progress?.totalTracks == 3)
    }

    @Test func middleTrackElapsedIncludesPrecedingTracksDuration() {
        let timeline = threeTrackTimeline()
        let progress = albumPlaybackProgress(timeline: timeline, currentTrackIndex: 1, projectedTrackPositionMs: 50_000)
        #expect(progress?.elapsedMs == 150_000) // 100_000 (track 1) + 50_000
        #expect(progress?.remainingMs == 250_000)
    }

    @Test func finalTrackElapsedCanReachFullAlbumDuration() {
        let timeline = threeTrackTimeline()
        let progress = albumPlaybackProgress(timeline: timeline, currentTrackIndex: 2, projectedTrackPositionMs: 100_000)
        #expect(progress?.elapsedMs == 400_000)
        #expect(progress?.remainingMs == 0)
        #expect(progress?.normalizedProgress == 1.0)
    }

    @Test func progressClampsPositionBeyondCurrentTracksKnownDuration() {
        // A projection that overshoots (e.g. elapsed wall-clock ran ahead
        // of the last confirmed position) must never push elapsed time
        // into the next track's span before Spotify confirms it.
        let timeline = threeTrackTimeline()
        let progress = albumPlaybackProgress(timeline: timeline, currentTrackIndex: 0, projectedTrackPositionMs: 999_999)
        #expect(progress?.elapsedMs == 100_000) // clamped to track 1's own 100_000ms duration
        #expect(progress?.normalizedProgress == 0.25)
    }

    @Test func outOfRangeTrackIndexResolvesToNil() {
        let timeline = threeTrackTimeline()
        #expect(albumPlaybackProgress(timeline: timeline, currentTrackIndex: 5, projectedTrackPositionMs: 0) == nil)
    }

    // MARK: - resolveAlbumPlaybackProgress (end-to-end convenience)

    @Test func endToEndResolutionSucceedsWithCompleteMetadata() {
        let tracks = [track("a", track: 1, durationMs: 100_000), track("b", track: 2, durationMs: 100_000)]
        let progress = resolveAlbumPlaybackProgress(tracks: tracks, confirmedTrackID: "b", discNumber: nil, trackNumber: nil, projectedTrackPositionMs: 10_000)
        #expect(progress?.elapsedMs == 110_000)
    }

    @Test func endToEndResolutionFailsWithMissingTrackListing() {
        #expect(resolveAlbumPlaybackProgress(tracks: [], confirmedTrackID: "b", discNumber: nil, trackNumber: nil, projectedTrackPositionMs: 0) == nil)
    }

    @Test func endToEndResolutionFailsWithUnresolvableCurrentTrack() {
        let tracks = [track("a", track: 1, durationMs: 100_000)]
        #expect(resolveAlbumPlaybackProgress(tracks: tracks, confirmedTrackID: "unknown", discNumber: nil, trackNumber: nil, projectedTrackPositionMs: 0) == nil)
    }

    // MARK: - projectedPlaybackPositionMs

    @Test func playingProjectionAdvancesByElapsedWallClockTime() {
        let anchor = Date()
        let projected = projectedPlaybackPositionMs(basePositionMs: 10_000, anchorTimestamp: anchor, isPlaying: true, trackDurationMs: 180_000, now: anchor.addingTimeInterval(5))
        #expect(projected == 15_000)
    }

    @Test func pausedProjectionFreezesAtTheBasePosition() {
        let anchor = Date()
        let projected = projectedPlaybackPositionMs(basePositionMs: 42_000, anchorTimestamp: anchor, isPlaying: false, trackDurationMs: 180_000, now: anchor.addingTimeInterval(30))
        #expect(projected == 42_000)
    }

    @Test func playingProjectionClampsToKnownTrackDuration() {
        let anchor = Date()
        let projected = projectedPlaybackPositionMs(basePositionMs: 170_000, anchorTimestamp: anchor, isPlaying: true, trackDurationMs: 180_000, now: anchor.addingTimeInterval(30))
        #expect(projected == 180_000) // never advances past the known duration
    }

    @Test func projectionWithoutAKnownDurationGrowsUnclamped() {
        let anchor = Date()
        let projected = projectedPlaybackPositionMs(basePositionMs: 0, anchorTimestamp: anchor, isPlaying: true, trackDurationMs: nil, now: anchor.addingTimeInterval(10))
        #expect(projected == 10_000)
    }

    @Test func zeroDurationTrackClampsProjectionToZero() {
        let anchor = Date()
        let projected = projectedPlaybackPositionMs(basePositionMs: 0, anchorTimestamp: anchor, isPlaying: true, trackDurationMs: 0, now: anchor.addingTimeInterval(5))
        #expect(projected == 0)
    }

    @Test func negativeBasePositionIsClampedToZero() {
        let anchor = Date()
        let projected = projectedPlaybackPositionMs(basePositionMs: -500, anchorTimestamp: anchor, isPlaying: false, trackDurationMs: 180_000, now: anchor)
        #expect(projected == 0)
    }

    @Test func positionCorrectsWhenAFreshAnchorArrivesFromSynchronization() {
        // Simulates re-anchoring: an initial anchor projects forward, then
        // a later authoritative Web API read supplies a brand-new anchor
        // (different position *and* timestamp) — the projection must use
        // only the fresh anchor, never blend with the stale one.
        let firstAnchor = Date()
        let staleProjection = projectedPlaybackPositionMs(basePositionMs: 10_000, anchorTimestamp: firstAnchor, isPlaying: true, trackDurationMs: 180_000, now: firstAnchor.addingTimeInterval(20))
        #expect(staleProjection == 30_000)

        // Synchronization reports a corrected position (e.g. Spotify was
        // actually further along than the local projection assumed).
        let correctedAnchor = firstAnchor.addingTimeInterval(20)
        let correctedProjection = projectedPlaybackPositionMs(basePositionMs: 45_000, anchorTimestamp: correctedAnchor, isPlaying: true, trackDurationMs: 180_000, now: correctedAnchor.addingTimeInterval(2))
        #expect(correctedProjection == 47_000)
    }

    // MARK: - albumProgressDisplay (album-level vs. track-level fallback)

    @Test func albumLevelDisplayIsUsedWhenCompleteMetadataResolves() {
        let tracks = [track("a", track: 1, durationMs: 100_000), track("b", track: 2, durationMs: 100_000)]
        let display = albumProgressDisplay(
            tracks: tracks,
            confirmedTrackID: "b",
            discNumber: nil,
            trackNumber: nil,
            projectedTrackPositionMs: 20_000,
            fallbackTrackDurationMs: 100_000
        )
        #expect(display?.isAlbumLevel == true)
        #expect(display?.elapsedMs == 120_000)
        #expect(display?.totalTracks == 2)
        #expect(display?.trackNumber == 2)
    }

    @Test func fallsBackToTrackLevelProgressWhenAlbumMetadataIsIncomplete() {
        // No track listing at all (e.g. album details never fetched) —
        // only the confirmed track's own duration is known.
        let display = albumProgressDisplay(
            tracks: [],
            confirmedTrackID: "x",
            discNumber: nil,
            trackNumber: 4,
            projectedTrackPositionMs: 15_000,
            fallbackTrackDurationMs: 60_000
        )
        #expect(display?.isAlbumLevel == false)
        #expect(display?.elapsedMs == 15_000)
        #expect(display?.totalMs == 60_000)
        #expect(display?.totalTracks == nil)
        #expect(display?.trackNumber == 4)
    }

    @Test func fallsBackToTrackLevelProgressWhenCurrentTrackIdentityIsUnknown() {
        // A track listing exists, but the confirmed track can't be matched
        // against it (e.g. stale/mismatched metadata) — still falls back
        // to track-level progress using the confirmed track's own duration
        // rather than showing nothing.
        let tracks = [track("a", track: 1, durationMs: 100_000)]
        let display = albumProgressDisplay(
            tracks: tracks,
            confirmedTrackID: "unresolvable",
            discNumber: nil,
            trackNumber: nil,
            projectedTrackPositionMs: 5_000,
            fallbackTrackDurationMs: 50_000
        )
        #expect(display?.isAlbumLevel == false)
        #expect(display?.elapsedMs == 5_000)
        #expect(display?.totalMs == 50_000)
    }

    @Test func producesNoDisplayWhenNoMetadataIsAvailableAtAll() {
        let display = albumProgressDisplay(
            tracks: [],
            confirmedTrackID: nil,
            discNumber: nil,
            trackNumber: nil,
            projectedTrackPositionMs: 0,
            fallbackTrackDurationMs: nil
        )
        #expect(display == nil)
    }

    @Test func producesNoDisplayWhenFallbackTrackDurationIsZeroOrInvalid() {
        #expect(albumProgressDisplay(tracks: [], confirmedTrackID: nil, discNumber: nil, trackNumber: nil, projectedTrackPositionMs: 0, fallbackTrackDurationMs: 0) == nil)
        #expect(albumProgressDisplay(tracks: [], confirmedTrackID: nil, discNumber: nil, trackNumber: nil, projectedTrackPositionMs: 0, fallbackTrackDurationMs: -10) == nil)
    }

    @Test func fallbackProgressClampsElapsedToTheTracksOwnDuration() {
        let display = albumProgressDisplay(
            tracks: [],
            confirmedTrackID: nil,
            discNumber: nil,
            trackNumber: 1,
            projectedTrackPositionMs: 999_999,
            fallbackTrackDurationMs: 60_000
        )
        #expect(display?.elapsedMs == 60_000)
        #expect(display?.remainingMs == 0)
        #expect(display?.normalizedProgress == 1.0)
    }

    @Test func trackAndAlbumChangeProduceIndependentTimelines() {
        // Switching to a different confirmed track (within the same
        // album) moves the resolved index; switching to an entirely
        // different album's track listing produces a wholly independent
        // timeline rather than any leftover state from the previous one.
        let albumOneTracks = [track("a1", track: 1, durationMs: 100_000), track("a2", track: 2, durationMs: 100_000)]
        let firstTrackProgress = resolveAlbumPlaybackProgress(tracks: albumOneTracks, confirmedTrackID: "a1", discNumber: nil, trackNumber: nil, projectedTrackPositionMs: 0)
        let secondTrackProgress = resolveAlbumPlaybackProgress(tracks: albumOneTracks, confirmedTrackID: "a2", discNumber: nil, trackNumber: nil, projectedTrackPositionMs: 0)
        #expect(firstTrackProgress?.currentTrackIndex == 0)
        #expect(secondTrackProgress?.currentTrackIndex == 1)

        let albumTwoTracks = [track("b1", track: 1, durationMs: 300_000)]
        let newAlbumProgress = resolveAlbumPlaybackProgress(tracks: albumTwoTracks, confirmedTrackID: "b1", discNumber: nil, trackNumber: nil, projectedTrackPositionMs: 0)
        #expect(newAlbumProgress?.totalDurationMs == 300_000)
        #expect(newAlbumProgress?.totalTracks == 1)
    }

    // MARK: - albumProgressMarkerZone (track boundary marker presentation)

    @Test func boundaryBeforeCurrentProgressIsInTheFilledZone() {
        #expect(albumProgressMarkerZone(forBoundaryAt: 0.25, normalizedProgress: 0.5) == .filled)
    }

    @Test func boundaryAfterCurrentProgressIsInTheUnfilledZone() {
        #expect(albumProgressMarkerZone(forBoundaryAt: 0.75, normalizedProgress: 0.5) == .unfilled)
    }

    @Test func boundaryExactlyAtTheFillEdgeIsTreatedAsUnfilled() {
        // Not yet reached — the fill hasn't passed this boundary, it has
        // just arrived at it.
        #expect(albumProgressMarkerZone(forBoundaryAt: 0.5, normalizedProgress: 0.5) == .unfilled)
    }

    @Test func everyInternalBoundaryOfAMultiTrackAlbumResolvesToACorrectZone() {
        // End-to-end: a four-track album, midway through track 2, should
        // report track 1's boundary as filled and tracks 3 and 4's
        // boundaries as unfilled — exactly what a renderer needs to color
        // each marker so it stays visible against its own background.
        let tracks = [
            track("a", track: 1, durationMs: 100_000),
            track("b", track: 2, durationMs: 100_000),
            track("c", track: 3, durationMs: 100_000),
            track("d", track: 4, durationMs: 100_000)
        ]
        let progress = resolveAlbumPlaybackProgress(tracks: tracks, confirmedTrackID: "b", discNumber: nil, trackNumber: nil, projectedTrackPositionMs: 50_000)!
        let zones = progress.normalizedTrackBoundaries
            .filter { $0 > 0 && $0 < 1 }
            .map { albumProgressMarkerZone(forBoundaryAt: $0, normalizedProgress: progress.normalizedProgress) }
        #expect(zones == [.filled, .unfilled, .unfilled])
    }
}
