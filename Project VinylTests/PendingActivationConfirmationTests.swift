import Foundation
import Testing
@testable import Project_Vinyl

/// Deterministic tests for the pure pending-activation-confirmation
/// decision behind Phase 04B.2b.3 — the fix for cold-start App Remote
/// activations that sometimes never received a Web API confirmation
/// opportunity at all, because confirmation depended entirely on an
/// observable foreground-return scene-phase transition that doesn't
/// reliably occur (e.g. when Spotify was already authorized and no
/// visible app switch happened). These exercise `pendingActivationOutcome`
/// — the exact function `PlaybackManager` calls from
/// `handleScenePhaseChange`, `performPlayAlbumViaAppRemote`'s
/// activation-result completion, and `reconcileWithAppRemoteState`'s
/// ambient App Remote corroboration — not a parallel reimplementation.
struct PendingActivationConfirmationTests {

    /// A fresh `PlaybackRequestID` with no bearing on any particular
    /// album — `PlaybackRequestID` has no public initializer (by design,
    /// so only `PlaybackRequestTracker.begin` can mint one), matching
    /// every other test file's existing pattern.
    private static func newRequestID() -> PlaybackRequestID {
        var tracker = PlaybackRequestTracker()
        return tracker.begin(albumURI: "spotify:album:unused")
    }

    // MARK: - Foreground event arriving before or after the authorization callback

    @Test func foregroundReturnStartsConfirmationWhenItArrivesFirst() {
        let requestID = Self.newRequestID()
        let pending = PendingActivationSlot(requestID: requestID, albumURI: "spotify:album:AAA")
        let outcome = pendingActivationOutcome(for: .foregroundReturn, pending: pending, currentRequestID: requestID)
        #expect(outcome == .startConfirmation(requestID: requestID))
    }

    @Test func activationResultCompletionStartsConfirmationWhenItArrivesFirst() {
        // Simulates the App Remote activation call itself resolving
        // before any observable foreground transition — the exact gap
        // that previously left cold-start activations unconfirmed even
        // after the full 30-second window physical-device testing waited.
        let requestID = Self.newRequestID()
        let pending = PendingActivationSlot(requestID: requestID, albumURI: "spotify:album:AAA")
        let outcome = pendingActivationOutcome(for: .activationResultCompletion, pending: pending, currentRequestID: requestID)
        #expect(outcome == .startConfirmation(requestID: requestID))
    }

    @Test func foregroundReturnArrivingAfterTheActivationCallbackAlreadyConsumedIsIgnored() {
        // Whichever of the two signals is actually delivered first wins
        // — `PlaybackManager` clears `pendingActivation` immediately, so
        // the other signal sees `pending: nil` regardless of real-world
        // callback ordering.
        let requestID = Self.newRequestID()
        let outcome = pendingActivationOutcome(for: .foregroundReturn, pending: nil, currentRequestID: requestID)
        #expect(outcome == .ignore)
    }

    // MARK: - Duplicate confirmation triggers

    @Test func duplicateForegroundReturnsNeverStartASecondConfirmation() {
        // The real `.active → .inactive → .active` churn a scene can
        // produce — only the first transition finds a non-`nil` slot.
        let requestID = Self.newRequestID()
        let pending = PendingActivationSlot(requestID: requestID, albumURI: "spotify:album:AAA")
        let first = pendingActivationOutcome(for: .foregroundReturn, pending: pending, currentRequestID: requestID)
        #expect(first == .startConfirmation(requestID: requestID))
        let second = pendingActivationOutcome(for: .foregroundReturn, pending: nil, currentRequestID: requestID)
        #expect(second == .ignore)
    }

    @Test func ambientCorroborationAfterAnotherTriggerAlreadyConsumedTheSlotIsIgnored() {
        let requestID = Self.newRequestID()
        let outcome = pendingActivationOutcome(
            for: .appRemoteCorroboration(reportedAlbumURI: "spotify:album:AAA"),
            pending: nil,
            currentRequestID: requestID
        )
        #expect(outcome == .ignore)
    }

    // MARK: - Late App Remote state following a confirmed pause

    @Test func lateAppRemoteEventAfterConfirmationIsIgnoredEvenForTheSameAlbum() {
        // Once a request is confirmed (and, per the Phase 04B.2b.2
        // investigation's verified root cause, possibly since paused via
        // a Web-API-reconciled control command), `pendingActivation` has
        // already been consumed — a late/ambient App Remote player-state
        // event for the very same album must never be mistaken for
        // something to reconfirm, and must never reach `status` at all.
        let requestID = Self.newRequestID()
        let outcome = pendingActivationOutcome(
            for: .appRemoteCorroboration(reportedAlbumURI: "spotify:album:AAA"),
            pending: nil,
            currentRequestID: requestID
        )
        #expect(outcome == .ignore)
    }

    // MARK: - Late App Remote state following a newer album request

    @Test func lateAppRemoteEventForAStillPendingButSupersededAlbumIsDiscardedNotConfirmed() {
        // The stale activation still technically pending belongs to the
        // *first* request/album; a late event reporting that same old
        // album must not be mistaken for confirmation now that a second,
        // newer request is current.
        let firstRequestID = Self.newRequestID()
        let secondRequestID = Self.newRequestID()
        let stalePending = PendingActivationSlot(requestID: firstRequestID, albumURI: "spotify:album:AAA")

        let outcome = pendingActivationOutcome(
            for: .appRemoteCorroboration(reportedAlbumURI: "spotify:album:AAA"),
            pending: stalePending,
            currentRequestID: secondRequestID
        )
        #expect(outcome == .ignore)
        #expect(firstRequestID != secondRequestID)
    }

    @Test func ambientEventForADifferentAlbumThanThePendingOneIsIgnored() {
        let requestID = Self.newRequestID()
        let pending = PendingActivationSlot(requestID: requestID, albumURI: "spotify:album:AAA")
        let outcome = pendingActivationOutcome(
            for: .appRemoteCorroboration(reportedAlbumURI: "spotify:album:BBB"),
            pending: pending,
            currentRequestID: requestID
        )
        #expect(outcome == .ignore)
    }

    // MARK: - Successful Web API confirmation while App Remote remains unresolved

    @Test func activationResultCompletionTriggersConfirmationEvenWhenAppRemoteItselfNeverResolved() {
        // `appRemoteActivationHandling` maps both `.connectionUnavailable`
        // and `.confirmationPending` to `.deferToWebAPIConfirmation` (see
        // `AppRemoteActivationHandlingTests`) — `PlaybackManager` feeds
        // either outcome into this same signal, and it must still start
        // confirmation rather than leaving the request stuck.
        let requestID = Self.newRequestID()
        let pending = PendingActivationSlot(requestID: requestID, albumURI: "spotify:album:AAA")
        let outcome = pendingActivationOutcome(for: .activationResultCompletion, pending: pending, currentRequestID: requestID)
        #expect(outcome == .startConfirmation(requestID: requestID))
    }

    @Test func matchingAmbientCorroborationAlsoTriggersConfirmationAsAThirdIndependentPath() {
        // A third possible trigger: Spotify eventually reports a player
        // state after both the activation call and any foreground
        // transition already missed their chance to confirm.
        let requestID = Self.newRequestID()
        let pending = PendingActivationSlot(requestID: requestID, albumURI: "spotify:album:AAA")
        let outcome = pendingActivationOutcome(
            for: .appRemoteCorroboration(reportedAlbumURI: "spotify:album:AAA"),
            pending: pending,
            currentRequestID: requestID
        )
        #expect(outcome == .startConfirmation(requestID: requestID))
    }

    // MARK: - Superseded activation requests

    @Test func foregroundReturnDiscardsAPendingActivationBelongingToASupersededRequest() {
        let staleRequestID = Self.newRequestID()
        let newRequestID = Self.newRequestID()
        let stalePending = PendingActivationSlot(requestID: staleRequestID, albumURI: "spotify:album:AAA")

        let outcome = pendingActivationOutcome(for: .foregroundReturn, pending: stalePending, currentRequestID: newRequestID)
        #expect(outcome == .discardSuperseded)
        #expect(staleRequestID != newRequestID)
    }

    @Test func activationResultCompletionDiscardsAPendingActivationBelongingToASupersededRequest() {
        let staleRequestID = Self.newRequestID()
        let newRequestID = Self.newRequestID()
        let stalePending = PendingActivationSlot(requestID: staleRequestID, albumURI: "spotify:album:AAA")

        let outcome = pendingActivationOutcome(for: .activationResultCompletion, pending: stalePending, currentRequestID: newRequestID)
        #expect(outcome == .discardSuperseded)
    }

    // MARK: - Nothing pending

    @Test func nothingPendingIsAlwaysIgnoredRegardlessOfSignal() {
        let requestID = Self.newRequestID()
        #expect(pendingActivationOutcome(for: .foregroundReturn, pending: nil, currentRequestID: requestID) == .ignore)
        #expect(pendingActivationOutcome(for: .activationResultCompletion, pending: nil, currentRequestID: requestID) == .ignore)
        #expect(pendingActivationOutcome(for: .appRemoteCorroboration(reportedAlbumURI: "spotify:album:AAA"), pending: nil, currentRequestID: requestID) == .ignore)
    }

    // MARK: - Confirmation failure without duplicate playback activation

    @Test func noOutcomeEverImpliesReissuingAPlaybackCommand() {
        // `PendingActivationOutcome` only ever asks `PlaybackManager` to
        // start *read-only* Web API verification, discard a stale slot,
        // or do nothing — there is no case that re-triggers `playAlbum`
        // or a fresh App Remote activation, so a delayed or ultimately
        // unresolved confirmation can never cause a duplicate playback
        // command. This exhaustive switch is itself the guarantee: it
        // would fail to compile if a fourth, activation-triggering case
        // were ever added to the enum without being handled here.
        let requestID = Self.newRequestID()
        let pending = PendingActivationSlot(requestID: requestID, albumURI: "spotify:album:AAA")
        let outcomes: [PendingActivationOutcome] = [
            pendingActivationOutcome(for: .foregroundReturn, pending: pending, currentRequestID: requestID),
            pendingActivationOutcome(for: .activationResultCompletion, pending: nil, currentRequestID: requestID),
            pendingActivationOutcome(for: .appRemoteCorroboration(reportedAlbumURI: "spotify:album:BBB"), pending: nil, currentRequestID: requestID),
        ]
        for outcome in outcomes {
            switch outcome {
            case .startConfirmation, .discardSuperseded, .ignore:
                break
            }
        }
        #expect(outcomes.count == 3)
    }
}
