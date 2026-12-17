import Foundation
import SwiftData

/// Builds the `ModelContainer` for Spotify-derived cache data.
///
/// Deliberately isolated to its own schema/store file (`VinylSpotifyCache`)
/// rather than a single app-wide container, so that any future user-created
/// curation data (favorites, moods, custom collections) can live in a
/// separate container. That separation means the entire Spotify cache can be
/// wiped wholesale — e.g. on account disconnect — without touching anything
/// the user created locally.
enum VinylCacheStore {
    static let schema = Schema([
        CachedArtist.self,
        CachedAlbum.self,
        CachedTrack.self,
        CollectionSyncMetadata.self,
    ])

    @MainActor
    static func makeContainer() -> ModelContainer {
        let configuration = ModelConfiguration(
            "VinylSpotifyCache",
            schema: schema,
            isStoredInMemoryOnly: false
        )
        do {
            return try ModelContainer(for: schema, configurations: [configuration])
        } catch {
            fatalError("Failed to configure the Spotify cache ModelContainer: \(error)")
        }
    }
}
