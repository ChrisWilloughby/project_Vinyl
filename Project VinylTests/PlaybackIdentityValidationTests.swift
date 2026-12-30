import Foundation
import Testing
@testable import Project_Vinyl

/// Deterministic tests for Phase 04B.2e.2a's playback identity validation —
/// `trackIdentityEvidence`, the strengthened `webAPIConfirmsPlayback`/
/// `playbackSyncOutcome`, `shouldApplyReconciledTrack`, and
/// `coldStartCorrectiveAction`. `PlaybackManager` calls these exact
/// functions — they aren't a parallel reimplementation — so these exercise
/// the real rules without a live Spotify connection or network mocking.
struct PlaybackIdentityValidationTests {

    private static let requestedAlbumID = "album-AAA"

    // MARK: - trackIdentityEvidence

    @Test func matchingReportedAlbumIDConfirmsIdentity() {
        #expect(trackIdentityEvidence(
            requestedAlbumID: Self.requestedAlbumID,
            reportedTrackID: "track-1",
            reportedTrackAlbumID: Self.requestedAlbumID,
            reportedLinkedFromTrackID: nil,
            currentlyPlayingType: "track",
            cachedTrackIDs: []
        ) == .matchesRequestedAlbum)
    }

    @Test func differentReportedAlbumIDContradictsIdentityEvenWithNoOtherEvidence() {
        // This is the core Phase 04B.2e.2a fix: a track whose *own*
        // embedded album clearly differs must never be waved through just
        // because some other signal (e.g. context URI, checked
        // separately) happened to match.
        #expect(trackIdentityEvidence(
            requestedAlbumID: Self.requestedAlbumID,
            reportedTrackID: "track-999",
            reportedTrackAlbumID: "album-UNRELATED",
            reportedLinkedFromTrackID: nil,
            currentlyPlayingType: "track",
            cachedTrackIDs: []
        ) == .contradictsRequestedAlbum)
    }

    @Test func nonTrackItemTypeContradictsRegardlessOfAlbumOrTrackID() {
        // An episode or ad can never be the requested album, even if (for
        // whatever reason) its reported album id happened to match.
        #expect(trackIdentityEvidence(
            requestedAlbumID: Self.requestedAlbumID,
            reportedTrackID: "episode-1",
            reportedTrackAlbumID: Self.requestedAlbumID,
            reportedLinkedFromTrackID: nil,
            currentlyPlayingType: "episode",
            cachedTrackIDs: []
        ) == .contradictsRequestedAlbum)
    }

    @Test func missingAlbumIDFallsBackToCachedTrackListingMatch() {
        #expect(trackIdentityEvidence(
            requestedAlbumID: Self.requestedAlbumID,
            reportedTrackID: "track-1",
            reportedTrackAlbumID: nil,
            reportedLinkedFromTrackID: nil,
            currentlyPlayingType: nil,
            cachedTrackIDs: ["track-1", "track-2"]
        ) == .matchesRequestedAlbum)
    }

    @Test func trackIDAbsentFromCachedListingIsInconclusiveNotContradiction() {
        // Shared tracks across album editions / an incomplete cache mean
        // "not found" alone must never be treated as proof it's a
        // *different* album — only an explicit album-id mismatch, or a
        // non-track item type, may do that.
        #expect(trackIdentityEvidence(
            requestedAlbumID: Self.requestedAlbumID,
            reportedTrackID: "track-not-in-cache",
            reportedTrackAlbumID: nil,
            reportedLinkedFromTrackID: nil,
            currentlyPlayingType: "track",
            cachedTrackIDs: ["track-1", "track-2"]
        ) == .inconclusive)
    }

    @Test func relinkedTrackMatchesViaItsOriginalCatalogID() {
        // Regional track relinking: the actually-playing item's own `id`
        // is the relinked substitute, but `linked_from.id` is the original
        // catalog id the cached album listing contains.
        #expect(trackIdentityEvidence(
            requestedAlbumID: Self.requestedAlbumID,
            reportedTrackID: "relinked-track-id",
            reportedTrackAlbumID: nil,
            reportedLinkedFromTrackID: "track-1",
            currentlyPlayingType: "track",
            cachedTrackIDs: ["track-1", "track-2"]
        ) == .matchesRequestedAlbum)
    }

    @Test func missingOrIncompleteCachedMetadataIsInconclusive() {
        // No album id, no cached listing at all (e.g. an album whose
        // details were never fetched) — no evidence either way.
        #expect(trackIdentityEvidence(
            requestedAlbumID: Self.requestedAlbumID,
            reportedTrackID: "track-1",
            reportedTrackAlbumID: nil,
            reportedLinkedFromTrackID: nil,
            currentlyPlayingType: nil,
            cachedTrackIDs: []
        ) == .inconclusive)
    }

    @Test func emptyRequestedAlbumIDNeverTreatsAReportedAlbumIDAsContradiction() {
        // If Vinyl's own requested album id is unknown, it must never
        // itself manufacture a false contradiction.
        #expect(trackIdentityEvidence(
            requestedAlbumID: "",
            reportedTrackID: "track-1",
            reportedTrackAlbumID: "album-SOMETHING",
            reportedLinkedFromTrackID: nil,
            currentlyPlayingType: "track",
            cachedTrackIDs: []
        ) == .inconclusive)
    }

    // MARK: - webAPIConfirmsPlayback (strengthened)

    @Test func confirmsWhenContextMatchesAndIdentityIsConsistent() {
        #expect(webAPIConfirmsPlayback(isPlaying: true, contextURI: "spotify:album:AAA", requestedAlbumURI: "spotify:album:AAA", identityEvidence: .matchesRequestedAlbum))
        #expect(webAPIConfirmsPlayback(isPlaying: true, contextURI: "spotify:album:AAA", requestedAlbumURI: "spotify:album:AAA", identityEvidence: .inconclusive))
    }

    @Test func matchingContextNeverConfirmsWhenIdentityContradicts() {
        // The exact Phase 04B.2e.2a defect: cold activation reports a
        // context that matches while Spotify actually resumed unrelated
        // content — a matching context URI alone must never be enough.
        #expect(!webAPIConfirmsPlayback(isPlaying: true, contextURI: "spotify:album:AAA", requestedAlbumURI: "spotify:album:AAA", identityEvidence: .contradictsRequestedAlbum))
    }

    @Test func defaultIdentityEvidencePreservesPriorBehaviorForExistingCallers() {
        // Existing callers that don't pass identity evidence must see
        // exactly the pre-04B.2e.2a behavior.
        #expect(webAPIConfirmsPlayback(isPlaying: true, contextURI: "spotify:album:AAA", requestedAlbumURI: "spotify:album:AAA"))
    }

    @Test func http204ShapedReadNeverFalselyConfirmsRegardlessOfIdentityEvidence() {
        // A 204 produces isPlaying: false / contextURI: nil (never reaches
        // this function with a real state at all, verified in Phase
        // 04B.2e.1b) — even if identity evidence somehow claimed a match,
        // the isPlaying/context gate must still reject it first.
        #expect(!webAPIConfirmsPlayback(isPlaying: false, contextURI: nil, requestedAlbumURI: "spotify:album:AAA", identityEvidence: .matchesRequestedAlbum))
    }

    // MARK: - playbackSyncOutcome (strengthened)

    @Test func matchingContextAndValidAlbumTrackReconciles() {
        #expect(playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: "spotify:album:AAA", reportedTrackTitle: "Track Two", isPlaying: true, identityEvidence: .matchesRequestedAlbum) == .reconcileWithinAlbum)
    }

    @Test func matchingContextButConfirmedUnrelatedTrackIsMarkedExternalNotReconciled() {
        // A matching context URI must not override contradictory track
        // identity evidence.
        #expect(playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: "spotify:album:AAA", reportedTrackTitle: "Unrelated Song", isPlaying: true, identityEvidence: .contradictsRequestedAlbum) == .markExternal(contextURI: "spotify:album:AAA", trackTitle: "Unrelated Song", isPlaying: true))
    }

    @Test func pausedWithMatchingContextButContradictingIdentityIsIgnoredNotReconciled() {
        // Contradicting evidence while paused is too ambiguous to confirm
        // external playback either — but it must still never reconcile.
        let outcome = playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: "spotify:album:AAA", reportedTrackTitle: "Unrelated Song", isPlaying: false, identityEvidence: .contradictsRequestedAlbum)
        #expect(outcome == .ignore)
    }

    @Test func differentContextAndUnrelatedTrackIsMarkedExternal() {
        #expect(playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: "spotify:album:BBB", reportedTrackTitle: "Unrelated Song", isPlaying: true, identityEvidence: .contradictsRequestedAlbum) == .markExternal(contextURI: "spotify:album:BBB", trackTitle: "Unrelated Song", isPlaying: true))
    }

    @Test func missingContextWithReliableTrackIdentityStillReconciles() {
        // Strong positive identity evidence rescues a momentarily missing
        // context (e.g. right after playback starts, before Spotify's own
        // context field has propagated) rather than falsely flagging the
        // user's own album as external.
        #expect(playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: nil, reportedTrackTitle: "Track One", isPlaying: true, identityEvidence: .matchesRequestedAlbum) == .reconcileWithinAlbum)
    }

    @Test func inconclusiveIdentityLeavesContextOnlyBehaviorUnchanged() {
        // Existing behavior (no identity evidence supplied) is preserved
        // exactly: missing context alone, even while playing, still marks
        // external rather than reconciling.
        #expect(playbackSyncOutcome(currentAlbumURI: "spotify:album:AAA", reportedContextURI: nil, reportedTrackTitle: "Some Track", isPlaying: true) == .markExternal(contextURI: nil, trackTitle: "Some Track", isPlaying: true))
    }

    // MARK: - shouldApplyReconciledTrack

    @Test func reconciliationAppliesWhenIdentityMatchesOrIsInconclusive() {
        #expect(shouldApplyReconciledTrack(identityEvidence: .matchesRequestedAlbum))
        #expect(shouldApplyReconciledTrack(identityEvidence: .inconclusive))
    }

    @Test func reconciliationIsDiscardedWhenIdentityContradicts() {
        #expect(!shouldApplyReconciledTrack(identityEvidence: .contradictsRequestedAlbum))
    }

    // MARK: - Legitimate backwards position changes (no blanket monotonicity restriction)

    @Test func backwardsPositionIsAppliedWhenIdentityDoesNotContradict() {
        // Seeking, restarting, or an external control legitimately moving
        // position backward for the *same, verified* track must never be
        // blocked — only identity (never position value) gates the merge.
        #expect(shouldApplyReconciledTrack(identityEvidence: .matchesRequestedAlbum))
        let current = NowPlayingAlbumInfo(
            albumID: "album-1",
            albumURI: "spotify:album:AAA",
            albumTitle: "Blue Hours",
            artistName: "Mara Vale",
            trackID: "track-1",
            trackTitle: "Opening",
            trackDurationMs: 180_000,
            playbackPositionMs: 150_000,
            isPlaying: true,
            discNumber: 1,
            trackNumber: 1
        )
        let updated = reconciledNowPlayingInfo(
            current: current,
            trackID: "track-1",
            trackTitle: "Opening",
            trackDurationMs: 180_000,
            playbackPositionMs: 0,
            isPlaying: true,
            matchedTrack: nil
        )
        #expect(updated.playbackPositionMs == 0)
    }

    // MARK: - coldStartCorrectiveAction (Phase 04B.2e.2a §2)

    @Test func correctiveCommandIsIssuedWhenAnActiveDeviceContradictsTheRequestedAlbum() {
        #expect(coldStartCorrectiveAction(
            identityEvidence: .contradictsRequestedAlbum,
            hasActiveDevice: true,
            correctiveCommandAlreadyIssued: false
        ) == .issueCorrectiveStartAlbumPlayback)
    }

    @Test func noCorrectiveCommandWithoutAnActiveDeviceYet() {
        // Nothing to correct yet — still waiting for Spotify to wake up
        // at all; issuing a command here would just be a second,
        // redundant handoff.
        #expect(coldStartCorrectiveAction(
            identityEvidence: .contradictsRequestedAlbum,
            hasActiveDevice: false,
            correctiveCommandAlreadyIssued: false
        ) == .none)
    }

    @Test func noCorrectiveCommandWhenIdentityMatchesOrIsInconclusive() {
        // Successful activation must never trigger a duplicate command.
        #expect(coldStartCorrectiveAction(identityEvidence: .matchesRequestedAlbum, hasActiveDevice: true, correctiveCommandAlreadyIssued: false) == .none)
        #expect(coldStartCorrectiveAction(identityEvidence: .inconclusive, hasActiveDevice: true, correctiveCommandAlreadyIssued: false) == .none)
    }

    @Test func correctiveCommandIsNeverIssuedTwiceForTheSameRequest() {
        // Bounded to exactly one retry regardless of how many further
        // contradicting samples are observed afterward.
        #expect(coldStartCorrectiveAction(
            identityEvidence: .contradictsRequestedAlbum,
            hasActiveDevice: true,
            correctiveCommandAlreadyIssued: true
        ) == .none)
    }

    // MARK: - Superseded playback requests remain unaffected by identity validation

    @Test func supersededRequestsAreStillDiscardedRegardlessOfIdentityEvidence() {
        // Identity validation is an additional gate, not a replacement for
        // the existing request-staleness guard — a superseded request's
        // reconciliation must still never apply, even with matching
        // identity evidence.
        var tracker = PlaybackRequestTracker()
        let firstRequestID = tracker.begin(albumURI: "spotify:album:AAA")
        let secondRequestID = tracker.begin(albumURI: "spotify:album:BBB")

        #expect(!shouldApplyControlReconciliation(commandRequestID: firstRequestID, currentRequestID: secondRequestID))
        #expect(shouldApplyReconciledTrack(identityEvidence: .matchesRequestedAlbum))
        #expect(secondRequestID != firstRequestID)
    }
}
