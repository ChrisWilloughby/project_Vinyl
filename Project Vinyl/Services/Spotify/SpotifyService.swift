import Foundation

/// High-level Spotify operations used to validate what the current developer
/// app registration and access token actually permit. Each method maps to one
/// of the Phase 01 feasibility checks.
@MainActor
final class SpotifyService {
    private let client: SpotifyAPIClient

    init(client: SpotifyAPIClient) {
        self.client = client
    }

    /// Total HTTP requests sent through this service's client so far —
    /// DEBUG-only verification tooling reads this; it has no effect on
    /// behavior.
    var requestCount: Int { client.requestCount }

    /// The HTTP status code of the most recently completed request —
    /// diagnostic visibility only, see `SpotifyAPIClient.lastHTTPStatusCode`.
    var lastHTTPStatusCode: Int? { client.lastHTTPStatusCode }

    func fetchCurrentUserProfile() async throws -> SpotifyUserProfile {
        try await client.get("me")
    }

    /// Spotify allows up to 50 per page for this endpoint (unlike the 10-per-
    /// page cap on artist albums). Follows the cursor-based `next` link on
    /// the `artists` paging object until every followed artist has been
    /// retrieved — this always returns the complete followed-artist list;
    /// any "how many to actually process" policy belongs to the caller.
    ///
    /// Used by Diagnostics for manual API verification. The Artist
    /// Selection screen deliberately does NOT use this — it uses
    /// `fetchFollowedArtistsPage(limit:after:)` instead, so it never pulls
    /// more than a bounded page of artists up front.
    func fetchFollowedArtists() async throws -> [SpotifyArtist] {
        var allArtists: [SpotifyArtist] = []

        var response: SpotifyFollowedArtistsResponse = try await client.get(
            "me/following",
            queryItems: [
                URLQueryItem(name: "type", value: "artist"),
                URLQueryItem(name: "limit", value: "50"),
            ]
        )
        allArtists.append(contentsOf: response.artists.items)

        // Defensive cap so a misbehaving `next` link can't loop forever.
        var pagesFetched = 1
        while let nextURLString = response.artists.next, let nextURL = URL(string: nextURLString), pagesFetched < 100 {
            response = try await client.get(absoluteURL: nextURL)
            allArtists.append(contentsOf: response.artists.items)
            pagesFetched += 1
        }

        return allArtists
    }

    /// Fetches a single page of followed artists without following the
    /// cursor automatically — used by the Artist Selection screen, which
    /// only ever wants a bounded number of artists up front rather than the
    /// full followed-artist list. Pass the returned `nextCursor` back in as
    /// `after` to fetch the following page later; this keeps pagination
    /// available for future expansion without requiring every artist to be
    /// retrieved today.
    func fetchFollowedArtistsPage(limit: Int, after: String? = nil) async throws -> SpotifyFollowedArtistsPage {
        var queryItems = [
            URLQueryItem(name: "type", value: "artist"),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let after {
            queryItems.append(URLQueryItem(name: "after", value: after))
        }
        let response: SpotifyFollowedArtistsResponse = try await client.get("me/following", queryItems: queryItems)
        return SpotifyFollowedArtistsPage(
            artists: response.artists.items,
            nextCursor: response.artists.cursors.after
        )
    }

    /// Spotify caps this endpoint's `limit` at 10 (unlike most other paging
    /// endpoints, which allow up to 50) — requesting more returns a 400.
    /// `include_groups=album` excludes singles/compilations/appearances so
    /// only full albums come back. Follows `next` until all pages are fetched.
    func fetchArtistAlbums(artistID: String) async throws -> [SpotifyAlbum] {
        var allAlbums: [SpotifyAlbum] = []

        var response: SpotifyPagingObject<SpotifyAlbum> = try await client.get(
            "artists/\(artistID)/albums",
            queryItems: [
                URLQueryItem(name: "include_groups", value: "album"),
                URLQueryItem(name: "limit", value: "10"),
            ]
        )
        allAlbums.append(contentsOf: response.items)

        // Defensive cap so a misbehaving `next` link can't loop forever.
        var pagesFetched = 1
        while let nextURLString = response.next, let nextURL = URL(string: nextURLString), pagesFetched < 50 {
            response = try await client.get(absoluteURL: nextURL)
            allAlbums.append(contentsOf: response.items)
            pagesFetched += 1
        }

        return allAlbums
    }

    /// Spotify's album endpoint embeds only the first page of tracks (same
    /// 50-per-page cap as other paging endpoints) — this follows the
    /// embedded paging object's `next` link until every track has been
    /// retrieved, so callers always get the complete, correctly-ordered
    /// listing in one call. Returns the detail with `tracks.items`
    /// replaced by the full accumulated listing.
    func fetchAlbumDetail(albumID: String) async throws -> SpotifyAlbumDetail {
        let detail: SpotifyAlbumDetail = try await client.get("albums/\(albumID)")
        var allTracks = detail.tracks.items

        // Defensive cap so a misbehaving `next` link can't loop forever.
        var pagesFetched = 1
        var nextURLString = detail.tracks.next
        while let urlString = nextURLString, let nextURL = URL(string: urlString), pagesFetched < 50 {
            let page: SpotifyPagingObject<SpotifyTrack> = try await client.get(absoluteURL: nextURL)
            allTracks.append(contentsOf: page.items)
            nextURLString = page.next
            pagesFetched += 1
        }

        return SpotifyAlbumDetail(
            id: detail.id,
            name: detail.name,
            releaseDate: detail.releaseDate,
            releaseDatePrecision: detail.releaseDatePrecision,
            totalTracks: detail.totalTracks,
            images: detail.images,
            artists: detail.artists,
            tracks: SpotifyPagingObject(
                limit: detail.tracks.limit,
                next: nil,
                previous: nil,
                total: detail.tracks.total,
                items: allTracks
            )
        )
    }

    func fetchAvailableDevices() async throws -> [SpotifyDevice] {
        let response: SpotifyDevicesResponse = try await client.get("me/player/devices")
        return response.devices
    }

    /// Starts playback of an album's full tracklist from its first track
    /// (`offset.position: 0`), regardless of whatever shuffle/repeat state
    /// the active device currently has.
    func startAlbumPlayback(albumURI: String, deviceID: String? = nil) async throws {
        var queryItems: [URLQueryItem] = []
        if let deviceID {
            queryItems.append(URLQueryItem(name: "device_id", value: deviceID))
        }
        try await client.put(
            "me/player/play",
            queryItems: queryItems,
            jsonBody: ["context_uri": albumURI, "offset": ["position": 0]]
        )
    }

    func setShuffle(_ enabled: Bool, deviceID: String? = nil) async throws {
        var queryItems = [URLQueryItem(name: "state", value: enabled ? "true" : "false")]
        if let deviceID {
            queryItems.append(URLQueryItem(name: "device_id", value: deviceID))
        }
        try await client.put("me/player/shuffle", queryItems: queryItems)
    }

    func setRepeatMode(_ mode: SpotifyRepeatMode, deviceID: String? = nil) async throws {
        var queryItems = [URLQueryItem(name: "state", value: mode.rawValue)]
        if let deviceID {
            queryItems.append(URLQueryItem(name: "device_id", value: deviceID))
        }
        try await client.put("me/player/repeat", queryItems: queryItems)
    }

    func fetchCurrentPlaybackState() async throws -> SpotifyPlaybackState? {
        try await client.getOptional("me/player")
    }

    // MARK: - Playback controls (Phase 04B.2b)

    func pausePlayback(deviceID: String? = nil) async throws {
        var queryItems: [URLQueryItem] = []
        if let deviceID {
            queryItems.append(URLQueryItem(name: "device_id", value: deviceID))
        }
        try await client.put("me/player/pause", queryItems: queryItems)
    }

    /// Resumes the current context/track — deliberately no `context_uri`/
    /// `offset` body (unlike `startAlbumPlayback`), which is what makes this
    /// a resume rather than a restart from the album's first track.
    func resumePlayback(deviceID: String? = nil) async throws {
        var queryItems: [URLQueryItem] = []
        if let deviceID {
            queryItems.append(URLQueryItem(name: "device_id", value: deviceID))
        }
        try await client.put("me/player/play", queryItems: queryItems)
    }

    func skipToNext(deviceID: String? = nil) async throws {
        var queryItems: [URLQueryItem] = []
        if let deviceID {
            queryItems.append(URLQueryItem(name: "device_id", value: deviceID))
        }
        try await client.post("me/player/next", queryItems: queryItems)
    }

    func skipToPrevious(deviceID: String? = nil) async throws {
        var queryItems: [URLQueryItem] = []
        if let deviceID {
            queryItems.append(URLQueryItem(name: "device_id", value: deviceID))
        }
        try await client.post("me/player/previous", queryItems: queryItems)
    }
}

/// One page of followed artists, plus the cursor needed to fetch the next
/// page later. Returned by `fetchFollowedArtistsPage(limit:after:)`.
struct SpotifyFollowedArtistsPage {
    let artists: [SpotifyArtist]
    let nextCursor: String?
}

/// Resolves and locally remembers the current Spotify account's opaque
/// identifier, shared by every view model that needs to scope a cache
/// lookup to the signed-in account. Only ever reaches the network
/// (`/me`) once per account, ever — after that, `SpotifyAccountIdentifierStore`
/// answers every subsequent call with no request at all.
@MainActor
enum SpotifyAccountResolver {
    static func resolveAccountID(service: SpotifyService) async throws -> String {
        if let stored = SpotifyAccountIdentifierStore.cachedAccountID {
            return stored
        }
        let profile = try await service.fetchCurrentUserProfile()
        SpotifyAccountIdentifierStore.cachedAccountID = profile.id
        return profile.id
    }
}
