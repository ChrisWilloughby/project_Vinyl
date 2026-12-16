import Foundation
import SwiftData

/// Locally cached projection of a Spotify artist the authenticated account
/// follows. This is a temporary, renewable cache of Spotify metadata — not a
/// user-owned record — so it carries only what the Collection screen needs
/// to render without a network round trip. Rows are safe to delete and
/// re-fetch at any time; nothing here is the source of truth.
///
/// Scoped per Spotify account so that signing in with a different account on
/// the same device never mixes or leaks another account's followed artists.
@Model
final class CachedArtist {
    #Unique<CachedArtist>([\.spotifyArtistID, \.spotifyAccountID])

    /// Spotify's own artist ID (e.g. `"0OdUWJ0sBjDrqHygGUXeCF"`).
    var spotifyArtistID: String

    /// The Spotify account this cached record belongs to.
    var spotifyAccountID: String

    var name: String
    var genres: [String]
    var artworkURLString: String?

    /// When this record was last refreshed from the Spotify API — used to
    /// decide whether the cached copy is still fresh or needs revalidation.
    var lastSynchronizedAt: Date

    init(
        spotifyArtistID: String,
        spotifyAccountID: String,
        name: String,
        genres: [String] = [],
        artworkURLString: String? = nil,
        lastSynchronizedAt: Date = .now
    ) {
        self.spotifyArtistID = spotifyArtistID
        self.spotifyAccountID = spotifyAccountID
        self.name = name
        self.genres = genres
        self.artworkURLString = artworkURLString
        self.lastSynchronizedAt = lastSynchronizedAt
    }
}
