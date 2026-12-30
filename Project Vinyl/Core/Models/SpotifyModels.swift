import Foundation

// MARK: - Paging

struct SpotifyPagingObject<Item: Decodable>: Decodable {
    let limit: Int
    let next: String?
    let previous: String?
    let total: Int
    let items: [Item]
}

struct SpotifyCursorPagingObject<Item: Decodable>: Decodable {
    struct Cursors: Decodable {
        let after: String?
        let before: String?
    }
    let limit: Int
    let next: String?
    let cursors: Cursors
    let total: Int?
    let items: [Item]
}

// MARK: - Shared

struct SpotifyImage: Decodable {
    let url: String
    let height: Int?
    let width: Int?
}

struct SpotifySimplifiedArtist: Decodable {
    let id: String
    let name: String
}

// MARK: - User

struct SpotifyUserProfile: Decodable {
    let id: String
    let displayName: String?
    let email: String?
    let country: String?
    let product: String?
    let images: [SpotifyImage]?

    enum CodingKeys: String, CodingKey {
        case id, email, country, product, images
        case displayName = "display_name"
    }
}

// MARK: - Artists

struct SpotifyArtist: Decodable {
    let id: String
    let name: String
    let genres: [String]?
    let images: [SpotifyImage]?
}

struct SpotifyFollowedArtistsResponse: Decodable {
    let artists: SpotifyCursorPagingObject<SpotifyArtist>
}

// MARK: - Albums & tracks

struct SpotifyAlbum: Decodable {
    let id: String
    let name: String
    let uri: String
    let albumType: String?
    let releaseDate: String?
    let releaseDatePrecision: String?
    let totalTracks: Int?
    let images: [SpotifyImage]?
    let artists: [SpotifySimplifiedArtist]?

    enum CodingKeys: String, CodingKey {
        case id, name, uri, images, artists
        case albumType = "album_type"
        case releaseDate = "release_date"
        case releaseDatePrecision = "release_date_precision"
        case totalTracks = "total_tracks"
    }
}

struct SpotifyTrack: Decodable {
    let id: String
    let name: String
    let uri: String
    let discNumber: Int
    let trackNumber: Int
    let durationMs: Int
    let artists: [SpotifySimplifiedArtist]

    enum CodingKeys: String, CodingKey {
        case id, name, uri, artists
        case discNumber = "disc_number"
        case trackNumber = "track_number"
        case durationMs = "duration_ms"
    }
}

struct SpotifyAlbumDetail: Decodable {
    let id: String
    let name: String
    let releaseDate: String?
    let releaseDatePrecision: String?
    let totalTracks: Int?
    let images: [SpotifyImage]?
    let artists: [SpotifySimplifiedArtist]?
    let tracks: SpotifyPagingObject<SpotifyTrack>

    enum CodingKeys: String, CodingKey {
        case id, name, images, artists, tracks
        case releaseDate = "release_date"
        case releaseDatePrecision = "release_date_precision"
        case totalTracks = "total_tracks"
    }
}

// MARK: - Playback

struct SpotifyDevice: Decodable {
    let id: String?
    let isActive: Bool
    let name: String
    let type: String
    let volumePercent: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, type
        case isActive = "is_active"
        case volumePercent = "volume_percent"
    }
}

struct SpotifyDevicesResponse: Decodable {
    let devices: [SpotifyDevice]
}

struct SpotifyPlaybackItem: Decodable {
    let id: String
    let name: String
    let durationMs: Int?
    /// The track's own album — distinct from `SpotifyPlaybackState.context`
    /// (the *playback* context the session was started from). Decoded for
    /// diagnostic visibility only (Phase 04B.2e.1b investigation); no
    /// production code reads this — album identity for production
    /// playback decisions still comes exclusively from `context.uri`,
    /// matching `playbackSyncOutcome`'s existing design.
    let album: SpotifyPlaybackItemAlbum?
    let artists: [SpotifySimplifiedArtist]?
    /// Present when Spotify served a regionally relinked substitute for
    /// the originally cataloged track — `linked_from.id` is the
    /// *original* catalog track id (what a cached album track listing
    /// actually contains), distinct from `id` above (the relinked track
    /// that's actually playing). Used for identity validation (Phase
    /// 04B.2e.2a) so a relinked track is never mistaken for an unrelated
    /// one just because its own `id` doesn't appear in the cache.
    let linkedFrom: SpotifyPlaybackLinkedTrack?

    enum CodingKeys: String, CodingKey {
        case id, name, album, artists
        case durationMs = "duration_ms"
        case linkedFrom = "linked_from"
    }
}

/// The track's own album, as embedded in a playback item — Spotify's
/// player-state response nests a simplified album object here (just
/// `id`/`name`), not the full `SpotifyAlbum` shape.
struct SpotifyPlaybackItemAlbum: Decodable {
    let id: String
    let name: String
}

/// The original catalog track a regionally relinked `SpotifyPlaybackItem`
/// was substituted for — only `id` is needed for identity validation.
struct SpotifyPlaybackLinkedTrack: Decodable {
    let id: String
}

/// Spotify's supported values for `PUT /me/player/repeat`'s `state` query
/// parameter.
enum SpotifyRepeatMode: String {
    case off
    case track
    case context
}

/// The playback context Spotify reports alongside player state (e.g. the
/// album, playlist, or artist currently being played from) — `uri` is what
/// `PlaybackManager` compares against a requested album URI to verify
/// *which* album is actually playing, not just that something is.
struct SpotifyPlaybackContext: Decodable {
    let uri: String
    let type: String?
}

struct SpotifyPlaybackState: Decodable {
    let isPlaying: Bool
    let progressMs: Int?
    let item: SpotifyPlaybackItem?
    let device: SpotifyDevice?
    let context: SpotifyPlaybackContext?
    /// Spotify's own classification of what `item` actually is (e.g.
    /// `"track"`, `"episode"`, `"ad"`, `"unknown"`) — decoded for
    /// diagnostic visibility only (Phase 04B.2e.1b investigation into
    /// unsupported playback item types); no production code reads this.
    let currentlyPlayingType: String?

    enum CodingKeys: String, CodingKey {
        case item, device, context
        case isPlaying = "is_playing"
        case progressMs = "progress_ms"
        case currentlyPlayingType = "currently_playing_type"
    }
}
