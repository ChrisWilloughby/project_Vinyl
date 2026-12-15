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

    func fetchCurrentUserProfile() async throws -> SpotifyUserProfile {
        try await client.get("me")
    }

    func fetchFollowedArtists(limit: Int = 20) async throws -> [SpotifyArtist] {
        let response: SpotifyFollowedArtistsResponse = try await client.get(
            "me/following",
            queryItems: [
                URLQueryItem(name: "type", value: "artist"),
                URLQueryItem(name: "limit", value: String(limit)),
            ]
        )
        return response.artists.items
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

    func fetchAlbumDetail(albumID: String) async throws -> SpotifyAlbumDetail {
        try await client.get("albums/\(albumID)")
    }

    func fetchAvailableDevices() async throws -> [SpotifyDevice] {
        let response: SpotifyDevicesResponse = try await client.get("me/player/devices")
        return response.devices
    }

    func startAlbumPlayback(albumURI: String, deviceID: String? = nil) async throws {
        var queryItems: [URLQueryItem] = []
        if let deviceID {
            queryItems.append(URLQueryItem(name: "device_id", value: deviceID))
        }
        try await client.put("me/player/play", queryItems: queryItems, jsonBody: ["context_uri": albumURI])
    }

    func fetchCurrentPlaybackState() async throws -> SpotifyPlaybackState? {
        try await client.getOptional("me/player")
    }
}
