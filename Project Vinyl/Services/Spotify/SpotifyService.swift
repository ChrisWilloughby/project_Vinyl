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

    func fetchArtistAlbums(artistID: String, limit: Int = 20) async throws -> [SpotifyAlbum] {
        let response: SpotifyPagingObject<SpotifyAlbum> = try await client.get(
            "artists/\(artistID)/albums",
            queryItems: [URLQueryItem(name: "limit", value: String(limit))]
        )
        return response.items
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
