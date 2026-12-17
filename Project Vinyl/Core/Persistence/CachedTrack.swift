import Foundation
import SwiftData

/// Locally cached projection of one track from a Spotify album's complete
/// track listing. Like `CachedAlbum`/`CachedArtist`, a temporary,
/// renewable cache — not a user-owned record — safe to delete and
/// re-fetch at any time.
///
/// Linked to its album via a plain `spotifyAlbumID` foreign key rather
/// than a SwiftData relationship, consistent with how `CachedAlbum`
/// already references its artists via `artistIDs` rather than a
/// relationship to `CachedArtist`: see `CollectionRepository.fetchAlbums(
/// accountID:artistID:)` for the prior crash this project hit combining
/// relationship/array-membership predicates with an equality clause.
/// Scoped per Spotify account, same as every other cached entity.
@Model
final class CachedTrack {
    /// Identifies a cached row by the album *position* it occupies
    /// (account + album + disc + track number) rather than by Spotify's
    /// track ID: the same Spotify track can legitimately appear on more
    /// than one album (e.g. a studio album and a compilation), and each
    /// appearance needs its own cached row rather than colliding with
    /// (and silently overwriting) another album's entry.
    #Unique<CachedTrack>([\.spotifyAccountID, \.spotifyAlbumID, \.discNumber, \.trackNumber])

    /// Spotify's own track ID — preserved for playback, but no longer part
    /// of this row's unique identity (see above).
    var spotifyTrackID: String

    /// The Spotify account this cached record belongs to.
    var spotifyAccountID: String

    /// The album this track belongs to (`CachedAlbum.spotifyAlbumID`).
    var spotifyAlbumID: String

    var trackURI: String
    var title: String

    /// Together, `discNumber` and `trackNumber` preserve Spotify's
    /// original ordering — callers must sort by these explicitly rather
    /// than relying on SwiftData's storage/fetch order.
    var discNumber: Int
    var trackNumber: Int

    var durationMs: Int

    init(
        spotifyTrackID: String,
        spotifyAccountID: String,
        spotifyAlbumID: String,
        trackURI: String,
        title: String,
        discNumber: Int,
        trackNumber: Int,
        durationMs: Int
    ) {
        self.spotifyTrackID = spotifyTrackID
        self.spotifyAccountID = spotifyAccountID
        self.spotifyAlbumID = spotifyAlbumID
        self.trackURI = trackURI
        self.title = title
        self.discNumber = discNumber
        self.trackNumber = trackNumber
        self.durationMs = durationMs
    }
}
