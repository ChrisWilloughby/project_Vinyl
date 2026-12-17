import Foundation
import SwiftData

/// Locally cached projection of a Spotify album belonging to one of the
/// authenticated account's followed artists. Like `CachedArtist`, this is a
/// temporary, renewable cache — safe to delete and re-fetch at any time —
/// not a user-owned record.
///
/// Scoped per Spotify account so that signing in with a different account on
/// the same device never mixes or leaks another account's collection.
@Model
final class CachedAlbum {
    #Unique<CachedAlbum>([\.spotifyAlbumID, \.spotifyAccountID])

    /// Spotify's own album ID (e.g. `"4aawyAB9vmqN3uQ7FjRGTy"`).
    var spotifyAlbumID: String

    /// The Spotify account this cached record belongs to.
    var spotifyAccountID: String

    var albumURI: String
    var title: String

    /// Every contributing artist's Spotify ID, in Spotify's returned order.
    var artistIDs: [String]

    /// Every contributing artist's display name, parallel to `artistIDs`.
    var artistNames: [String]

    /// Raw ISO-8601-ish date string as Spotify returns it (format varies
    /// with `releaseDatePrecision` — e.g. `"1981"`, `"1981-12"`, or
    /// `"1981-12-15"`). Kept as the original string rather than a parsed
    /// `Date` so precision isn't lost or guessed at.
    var releaseDate: String?
    var releaseDatePrecision: String?

    var artworkURLString: String?
    var totalTracks: Int?
    var albumType: String?

    /// Sum of every cached track's `durationMs`, computed and stored
    /// whenever the complete track listing is fetched. `nil` until then —
    /// never estimated or invented from `totalTracks` alone.
    var totalDurationMs: Int?

    /// When this album's *complete* details (full paginated track
    /// listing, authoritative release date, total duration) were last
    /// successfully retrieved from the album-details endpoint. `nil`
    /// means only the lightweight fields from the followed-artist
    /// discography listing are known — this is what distinguishes a
    /// "complete" cached album from a merely "listed" one, and what lets
    /// the Album Sleeve screen skip a redundant details request once it's
    /// been fetched at least once.
    var detailsLastSynchronizedAt: Date?

    /// When this record was last refreshed from the Spotify API — used to
    /// decide whether the cached copy is still fresh or needs revalidation.
    var lastSynchronizedAt: Date

    init(
        spotifyAlbumID: String,
        spotifyAccountID: String,
        albumURI: String,
        title: String,
        artistIDs: [String] = [],
        artistNames: [String] = [],
        releaseDate: String? = nil,
        releaseDatePrecision: String? = nil,
        artworkURLString: String? = nil,
        totalTracks: Int? = nil,
        albumType: String? = nil,
        totalDurationMs: Int? = nil,
        detailsLastSynchronizedAt: Date? = nil,
        lastSynchronizedAt: Date = .now
    ) {
        self.spotifyAlbumID = spotifyAlbumID
        self.spotifyAccountID = spotifyAccountID
        self.albumURI = albumURI
        self.title = title
        self.artistIDs = artistIDs
        self.artistNames = artistNames
        self.releaseDate = releaseDate
        self.releaseDatePrecision = releaseDatePrecision
        self.artworkURLString = artworkURLString
        self.totalTracks = totalTracks
        self.albumType = albumType
        self.totalDurationMs = totalDurationMs
        self.detailsLastSynchronizedAt = detailsLastSynchronizedAt
        self.lastSynchronizedAt = lastSynchronizedAt
    }
}
