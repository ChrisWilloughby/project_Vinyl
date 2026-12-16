import Foundation
import SwiftData

/// Tracks synchronization bookkeeping for one Spotify account's collection
/// cache — separate from the cached artist/album rows themselves so sync
/// state survives even if individual cache rows are pruned or rewritten.
///
/// `lastAttemptedSyncAt` updates whenever a sync starts; `lastSuccessfulSyncAt`
/// only updates when a sync actually completes, so the two can diverge and
/// expose a stalled or failing sync to the rest of the app.
@Model
final class CollectionSyncMetadata {
    #Unique<CollectionSyncMetadata>([\.spotifyAccountID])

    /// The Spotify account this sync bookkeeping belongs to.
    var spotifyAccountID: String

    var lastSuccessfulSyncAt: Date?
    var lastAttemptedSyncAt: Date?

    init(
        spotifyAccountID: String,
        lastSuccessfulSyncAt: Date? = nil,
        lastAttemptedSyncAt: Date? = nil
    ) {
        self.spotifyAccountID = spotifyAccountID
        self.lastSuccessfulSyncAt = lastSuccessfulSyncAt
        self.lastAttemptedSyncAt = lastAttemptedSyncAt
    }
}
