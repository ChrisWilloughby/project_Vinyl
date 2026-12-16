import Foundation
import SwiftData
import os

/// Dedicated gateway for all SwiftData operations on the Spotify cache
/// (`CachedArtist`, `CachedAlbum`, `CollectionSyncMetadata`). Every method is
/// `@MainActor`-isolated — consistent with the rest of the app's Spotify-
/// related types (`SpotifyAuthManager`, `SpotifyAPIClient`, `SpotifyService`,
/// `CollectionViewModel`) — so the underlying `ModelContext` is never
/// mutated concurrently from more than one place.
///
/// Dedup/upsert keys match the models' own `#Unique` constraints
/// (`spotifyArtistID`/`spotifyAlbumID` scoped to `spotifyAccountID`), so
/// repeated synchronization for the same account updates existing rows in
/// place rather than inserting duplicates.
@MainActor
final class CollectionRepository {
    private let modelContext: ModelContext
    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "CollectionRepository")

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    // MARK: - Artists

    /// Inserts a new cached artist or updates the existing one for this
    /// account. Returns `true` if a new row was inserted, `false` if an
    /// existing row was updated.
    @discardableResult
    func upsertArtist(_ artist: SpotifyArtist, accountID: String) throws -> Bool {
        let artistID = artist.id
        var descriptor = FetchDescriptor<CachedArtist>(
            predicate: #Predicate { $0.spotifyArtistID == artistID && $0.spotifyAccountID == accountID }
        )
        descriptor.fetchLimit = 1

        if let existing = try modelContext.fetch(descriptor).first {
            existing.name = artist.name
            existing.genres = artist.genres ?? []
            existing.artworkURLString = artist.images?.first?.url
            existing.lastSynchronizedAt = .now
            #if DEBUG
            logger.debug("Updated cached artist (id: \(artistID, privacy: .public))")
            #endif
            return false
        }

        let cached = CachedArtist(
            spotifyArtistID: artist.id,
            spotifyAccountID: accountID,
            name: artist.name,
            genres: artist.genres ?? [],
            artworkURLString: artist.images?.first?.url
        )
        modelContext.insert(cached)
        #if DEBUG
        logger.debug("Inserted new cached artist (id: \(artistID, privacy: .public))")
        #endif
        return true
    }

    func fetchArtists(accountID: String) throws -> [CachedArtist] {
        let descriptor = FetchDescriptor<CachedArtist>(
            predicate: #Predicate { $0.spotifyAccountID == accountID },
            sortBy: [SortDescriptor(\.name)]
        )
        return try modelContext.fetch(descriptor)
    }

    func artistCount(accountID: String) throws -> Int {
        let descriptor = FetchDescriptor<CachedArtist>(
            predicate: #Predicate { $0.spotifyAccountID == accountID }
        )
        return try modelContext.fetchCount(descriptor)
    }

    // MARK: - Albums

    /// Inserts a new cached album or updates the existing one for this
    /// account. Returns `true` if a new row was inserted, `false` if an
    /// existing row was updated.
    @discardableResult
    func upsertAlbum(_ album: SpotifyAlbum, accountID: String) throws -> Bool {
        let albumID = album.id
        var descriptor = FetchDescriptor<CachedAlbum>(
            predicate: #Predicate { $0.spotifyAlbumID == albumID && $0.spotifyAccountID == accountID }
        )
        descriptor.fetchLimit = 1

        if let existing = try modelContext.fetch(descriptor).first {
            existing.albumURI = album.uri
            existing.title = album.name
            existing.artistIDs = album.artists?.map(\.id) ?? []
            existing.artistNames = album.artists?.map(\.name) ?? []
            existing.releaseDate = album.releaseDate
            existing.releaseDatePrecision = album.releaseDatePrecision
            existing.artworkURLString = album.images?.first?.url
            existing.totalTracks = album.totalTracks
            existing.albumType = album.albumType
            existing.lastSynchronizedAt = .now
            #if DEBUG
            logger.debug("Updated cached album (id: \(albumID, privacy: .public))")
            #endif
            return false
        }

        let cached = CachedAlbum(
            spotifyAlbumID: album.id,
            spotifyAccountID: accountID,
            albumURI: album.uri,
            title: album.name,
            artistIDs: album.artists?.map(\.id) ?? [],
            artistNames: album.artists?.map(\.name) ?? [],
            releaseDate: album.releaseDate,
            releaseDatePrecision: album.releaseDatePrecision,
            artworkURLString: album.images?.first?.url,
            totalTracks: album.totalTracks,
            albumType: album.albumType
        )
        modelContext.insert(cached)
        #if DEBUG
        logger.debug("Inserted new cached album (id: \(albumID, privacy: .public))")
        #endif
        return true
    }

    func fetchAlbums(accountID: String) throws -> [CachedAlbum] {
        let descriptor = FetchDescriptor<CachedAlbum>(
            predicate: #Predicate { $0.spotifyAccountID == accountID },
            sortBy: [SortDescriptor(\.title)]
        )
        return try modelContext.fetch(descriptor)
    }

    func albumCount(accountID: String) throws -> Int {
        let descriptor = FetchDescriptor<CachedAlbum>(
            predicate: #Predicate { $0.spotifyAccountID == accountID }
        )
        return try modelContext.fetchCount(descriptor)
    }

    // MARK: - Sync metadata

    func syncMetadata(accountID: String) throws -> CollectionSyncMetadata? {
        var descriptor = FetchDescriptor<CollectionSyncMetadata>(
            predicate: #Predicate { $0.spotifyAccountID == accountID }
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    func recordSyncAttempt(accountID: String) throws {
        let metadata = try syncMetadata(accountID: accountID) ?? insertNewMetadata(accountID: accountID)
        metadata.lastAttemptedSyncAt = .now
        try save()
    }

    func recordSyncSuccess(accountID: String) throws {
        let metadata = try syncMetadata(accountID: accountID) ?? insertNewMetadata(accountID: accountID)
        metadata.lastSuccessfulSyncAt = .now
        try save()
    }

    private func insertNewMetadata(accountID: String) -> CollectionSyncMetadata {
        let metadata = CollectionSyncMetadata(spotifyAccountID: accountID)
        modelContext.insert(metadata)
        return metadata
    }

    // MARK: - Save

    /// Persists any pending inserts/updates. Safe to call frequently — it's
    /// a no-op when there's nothing pending.
    func save() throws {
        guard modelContext.hasChanges else { return }
        do {
            try modelContext.save()
            #if DEBUG
            logger.debug("Database save succeeded.")
            #endif
        } catch {
            #if DEBUG
            logger.error("Database save failed: \(error.localizedDescription, privacy: .public)")
            #endif
            throw error
        }
    }
}
