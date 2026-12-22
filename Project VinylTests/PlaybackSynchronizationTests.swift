import Foundation
import Testing
@testable import Project_Vinyl

/// Deterministic tests for the pure adaptive-timing, external-context, and
/// staleness decisions behind Phase 04B.2c's live playback synchronization.
/// `PlaybackManager`'s synchronization loop calls these exact functions —
/// they aren't a parallel reimplementation — so these exercise the real
/// rules without a live Spotify connection, network mocking, or a running
/// `Task` loop.
struct PlaybackSynchronizationTests {

    // MARK: - playbackSyncBaseInterval (adaptive interval selection)

    @Test func nowPlayingVisibleAndPlayingUsesTheFastTenSecondInterval() {
        #expect(playbackSyncBaseInterval(visibleScreen: .nowPlaying, isPlaying: true) == 10)
    }

    @Test func nowPlayingVisibleButPausedFallsBackToTheSlowInterval() {
        #expect(playbackSyncBaseInterval(visibleScreen: .nowPlaying, isPlaying: false) == 30)
    }

    @Test func collectionOrDiscoverVisibleUsesTheSlowIntervalRegardlessOfPlayingState() {
        #expect(playbackSyncBaseInterval(visibleScreen: .other, isPlaying: true) == 30)
        #expect(playbackSyncBaseInterval(visibleScreen: .other, isPlaying: false) == 30)
    }

    // MARK: - secondsUntilExpectedTrackEnd (track-transition projection)

    @Test func projectsRemainingTimeFromPositionAndElapsedWallClock() {
        // 180s track, known position 170s in, 3 more real seconds have
        // elapsed since that position was captured — 7s should remain.
        let remaining = secondsUntilExpectedTrackEnd(
            isPlaying: true,
            playbackPositionMs: 170_000,
            trackDurationMs: 180_000,
            elapsedSinceLastKnownPositionSeconds: 3
        )
        #expect(remaining == 7)
    }

    @Test func returnsNilWhenNotPlaying() {
        // Paused playback never naturally advances toward a transition.
        #expect(secondsUntilExpectedTrackEnd(isPlaying: false, playbackPositionMs: 0, trackDurationMs: 180_000, elapsedSinceLastKnownPositionSeconds: 0) == nil)
    }

    @Test func returnsNilWithoutAKnownPosition() {
        #expect(secondsUntilExpectedTrackEnd(isPlaying: true, playbackPositionMs: nil, trackDurationMs: 180_000, elapsedSinceLastKnownPositionSeconds: 0) == nil)
    }

    @Test func returnsNilWithoutAKnownDuration() {
        #expect(secondsUntilExpectedTrackEnd(isPlaying: true, playbackPositionMs: 1_000, trackDurationMs: nil, elapsedSinceLastKnownPositionSeconds: 0) == nil)
    }

    @Test func returnsNilForAZeroDuration() {
        #expect(secondsUntilExpectedTrackEnd(isPlaying: true, playbackPositionMs: 0, trackDurationMs: 0, elapsedSinceLastKnownPositionSeconds: 0) == nil)
    }

    // MARK: - nextPlaybackSyncDelaySeconds (combining base interval + targeted transition check)

    @Test func fallsBackToTheBaseIntervalWithNoKnownTransition() {
        #expect(nextPlaybackSyncDelaySeconds(baseIntervalSeconds: 30, secondsUntilExpectedTrackEnd: nil) == 30)
    }

    @Test func targetsASoonerCheckWhenATransitionIsExpectedBeforeTheBaseInterval() {
        // A track ending in 5s shouldn't wait the full 30s base interval —
        // the targeted check (5s + buffer) must win.
        let delay = nextPlaybackSyncDelaySeconds(baseIntervalSeconds: 30, secondsUntilExpectedTrackEnd: 5, minimumDelaySeconds: 2, trackEndBufferSeconds: 1.5)
        #expect(delay == 6.5)
    }

    @Test func neverProducesADelayLongerThanTheBaseInterval() {
        // A "transition" far in the future (e.g. a long track just started)
        // must never make the loop wait *longer* than the adaptive base
        // interval would already have it wait.
        let delay = nextPlaybackSyncDelaySeconds(baseIntervalSeconds: 10, secondsUntilExpectedTrackEnd: 500, minimumDelaySeconds: 2, trackEndBufferSeconds: 1.5)
        #expect(delay == 10)
    }

    @Test func clampsToTheMinimumDelayWhenTheTrackIsAlreadyAtOrPastItsExpectedEnd() {
        // A negative "seconds remaining" (the projection overshot, or the
        // transition already happened) must never drive this into a tight
        // busy-loop — the floor applies.
        let delay = nextPlaybackSyncDelaySeconds(baseIntervalSeconds: 30, secondsUntilExpectedTrackEnd: -10, minimumDelaySeconds: 2, trackEndBufferSeconds: 1.5)
        #expect(delay == 2)
    }

    // MARK: - playbackSyncDelayRespectingCooldown (rate-limit awareness)

    @Test func cooldownExtendsTheDelayWhenItOutlastsTheComputedOne() {
        let now = Date()
        let cooldownUntil = now.addingTimeInterval(45)
        let delay = playbackSyncDelayRespectingCooldown(computedDelaySeconds: 10, cooldownUntil: cooldownUntil, now: now)
        #expect(delay == 45)
    }

    @Test func computedDelayWinsWhenItAlreadyOutlastsTheCooldown() {
        let now = Date()
        let cooldownUntil = now.addingTimeInterval(5)
        let delay = playbackSyncDelayRespectingCooldown(computedDelaySeconds: 30, cooldownUntil: cooldownUntil, now: now)
        #expect(delay == 30)
    }

    @Test func noCooldownLeavesTheComputedDelayUntouched() {
        #expect(playbackSyncDelayRespectingCooldown(computedDelaySeconds: 10, cooldownUntil: nil) == 10)
    }

    @Test func anAlreadyExpiredCooldownNeverShrinksTheDelay() {
        let now = Date()
        let expiredCooldown = now.addingTimeInterval(-60)
        #expect(playbackSyncDelayRespectingCooldown(computedDelaySeconds: 10, cooldownUntil: expiredCooldown, now: now) == 10)
    }

    // MARK: - playbackSyncOutcome (natural transitions, external pause/resume, external context)

    @Test func matchingAlbumContextReconcilesRegardlessOfPlayingState() {
        // Natural track transitions and external pause/resume both surface
        // through this same outcome — the context still matches the
        // confirmed album either way.
        #expect(playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: "spotify:album:AAA", reportedTrackTitle: "Track Two", isPlaying: true) == .reconcileWithinAlbum)
        #expect(playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: "spotify:album:AAA", reportedTrackTitle: "Track Two", isPlaying: false) == .reconcileWithinAlbum)
    }

    @Test func matchingContextNormalizesBothURIsBeforeComparing() {
        #expect(playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: "  spotify:album:AAA  ", reportedTrackTitle: nil, isPlaying: true) == .reconcileWithinAlbum)
    }

    @Test func activelyPlayingADifferentContextIsMarkedExternal() {
        #expect(playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: "spotify:album:BBB", reportedTrackTitle: "Someone Else's Track", isPlaying: true) == .markExternal(contextURI: "spotify:album:BBB", trackTitle: "Someone Else's Track", isPlaying: true))
    }

    @Test func activelyPlayingWithNoReportedContextIsMarkedExternal() {
        // Spotify can report `isPlaying: true` with no context at all (e.g.
        // a bare track outside any album/playlist) — never confidently
        // "within album" just because context is merely missing.
        #expect(playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: nil, reportedTrackTitle: "Some Track", isPlaying: true) == .markExternal(contextURI: nil, trackTitle: "Some Track", isPlaying: true))
    }

    @Test func pausedWithAMismatchedOrMissingContextIsIgnoredRatherThanMarkedExternal() {
        // Ambiguous — not confident enough to either reconcile (wrong
        // album) or declare a definite external-playback state (nothing is
        // even actively playing). Whatever's currently displayed stays put.
        #expect(playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: "spotify:album:BBB", reportedTrackTitle: nil, isPlaying: false) == .ignore)
        #expect(playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: nil, reportedTrackTitle: nil, isPlaying: false) == .ignore)
    }

    // MARK: - shouldPerformScheduledSync (never interfering with command execution)

    @Test func scheduledSyncProceedsWithNothingInFlight() {
        #expect(shouldPerformScheduledSync(isControlCommandInFlight: false, isPlaybackRequestInFlight: false))
    }

    @Test func scheduledSyncIsSkippedWhileAControlCommandIsInFlight() {
        // The exact race this guards: a pause/resume/skip command's own
        // reconciliation must never be overwritten by an overlapping
        // periodic sync fetch.
        #expect(!shouldPerformScheduledSync(isControlCommandInFlight: true, isPlaybackRequestInFlight: false))
    }

    @Test func scheduledSyncIsSkippedWhileANewPlaybackRequestIsInFlight() {
        #expect(!shouldPerformScheduledSync(isControlCommandInFlight: false, isPlaybackRequestInFlight: true))
    }

    // MARK: - shouldClearSyncLoopTask (stale loop can't clear a newer one's task handle)

    @Test func aLoopMayClearItsOwnTaskHandleWhenNoNewerLoopHasStarted() {
        #expect(shouldClearSyncLoopTask(taskGeneration: 1, currentGeneration: 1))
    }

    @Test func aCancelledLoopMayNotClearANewerLoopsTaskHandle() {
        // The exact race this guards: loop generation 1 is cancelled (e.g.
        // app backgrounded, then immediately foregrounded again), starting
        // generation 2 — when generation 1's `runSyncLoop` notices its own
        // cancellation afterward, it must not nil out generation 2's still-
        // very-much-alive task handle.
        #expect(!shouldClearSyncLoopTask(taskGeneration: 1, currentGeneration: 2))
    }
}
