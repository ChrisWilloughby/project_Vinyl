import Foundation
import Testing
@testable import Project_Vinyl

/// Deterministic tests for the pure confirmation/warning decisions behind
/// Phase 04B.1i — the fix for the verified root cause that App Remote
/// activation's visible `status` depended entirely on App Remote's own
/// (slow, sometimes-never-resolving) player-state confirmation instead of
/// independent Web API confirmation. These exercise the exact functions
/// `PlaybackManager` calls, not a parallel reimplementation.
struct PlaybackConfirmationUnificationTests {

    // MARK: - shouldApplyLateResult

    @Test func lateResultIsAppliedWhenNothingHasConfirmedYet() {
        #expect(shouldApplyLateResult(currentStatus: .starting))
    }

    @Test func lateResultIsAppliedOverAnotherUnconfirmedStatus() {
        #expect(shouldApplyLateResult(currentStatus: .unconfirmed(message: "Couldn't confirm playback started. Please try again.")))
    }

    @Test func lateResultIsIgnoredOnceAlreadyConfirmed() {
        // The exact race this guards: independent Web API confirmation
        // succeeds first, then App Remote's own (slower) activation
        // result arrives as a rejection — it must never downgrade the
        // already-confirmed status.
        let confirmed = AlbumPlaybackStatus.confirmed(NowPlayingAlbumInfo(albumTitle: "Blue Hours", artistName: "Mara Vale"))
        #expect(!shouldApplyLateResult(currentStatus: confirmed))
    }

}

#if canImport(SpotifyiOS)
/// `appRemoteActivationHandling` depends on `SpotifyAppRemoteActivationResult`,
/// which is declared only where the (iOS-only) App Remote SDK is available —
/// guarded the same way the production code is.
struct AppRemoteActivationHandlingTests {

    @Test func confirmedActivationResultIsHandledImmediately() {
        let snapshot = SpotifyAppRemotePlaybackSnapshot(
            contextTitle: "Blue Hours",
            contextURI: "spotify:album:AAA",
            trackName: "Track One",
            trackURI: "spotify:track:AAA1",
            albumURI: "spotify:album:AAA",
            artistName: "Mara Vale",
            isPaused: false
        )
        #expect(appRemoteActivationHandling(for: .confirmed(snapshot)) == .confirmedImmediately)
    }

    @Test func spotifyNotInstalledIsADefinitiveRejection() {
        guard case .rejected = appRemoteActivationHandling(for: .spotifyNotInstalled) else {
            Issue.record("Expected .rejected")
            return
        }
    }

    @Test func authorizationFailureIsADefinitiveRejection() {
        guard case .rejected = appRemoteActivationHandling(for: .authorizationFailed(message: "declined")) else {
            Issue.record("Expected .rejected")
            return
        }
    }

    @Test func activationFailureIsADefinitiveRejection() {
        guard case .rejected = appRemoteActivationHandling(for: .activationFailed(message: "play command failed")) else {
            Issue.record("Expected .rejected")
            return
        }
    }

    @Test func connectionUnavailableDefersToWebAPIConfirmationRatherThanFailing() {
        // The verified root cause: this must never be treated as a
        // definitive failure — App Remote's connection not resolving is
        // not evidence that playback itself failed.
        #expect(appRemoteActivationHandling(for: .connectionUnavailable(message: "couldn't connect")) == .deferToWebAPIConfirmation)
    }

    @Test func confirmationPendingDefersToWebAPIConfirmationRatherThanFailing() {
        // The other half of the verified root cause: App Remote's own
        // 20-second timeout firing must not itself produce a user-facing
        // warning — independent Web API confirmation decides instead.
        var tracker = PlaybackRequestTracker()
        let requestID = tracker.begin(albumURI: "spotify:album:AAA")
        #expect(appRemoteActivationHandling(for: .confirmationPending(requestID: requestID)) == .deferToWebAPIConfirmation)
    }

    @Test func alreadyInFlightIsIgnorable() {
        #expect(appRemoteActivationHandling(for: .alreadyInFlight) == .ignorable)
    }
}
#endif
