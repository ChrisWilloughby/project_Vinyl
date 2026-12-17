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
///
/// Verified: every caller (`CollectionViewModel`, `ArtistSelectionViewModel`,
/// `ArtistAlbumsViewModel`) is itself `@MainActor`-isolated, and each
/// constructs its own `CollectionRepository` wrapping the same
/// `@Environment(\.modelContext)` instance — so `modelContext` is only ever
/// touched on the main actor, never from a background thread or a
/// `nonisolated` context, and never concurrently.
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
        #if DEBUG
        let perfStart = PerfLog.begin()
        #endif
        let descriptor = FetchDescriptor<CachedArtist>(
            predicate: #Predicate { $0.spotifyAccountID == accountID },
            sortBy: [SortDescriptor(\.name)]
        )
        let results = try modelContext.fetch(descriptor)
        #if DEBUG
        logger.debug("SwiftData retrieval (CachedArtist by account): \(results.count, privacy: .public) rows in \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms")
        #endif
        return results
    }

    /// Single cached artist lookup by ID — used by the Album Sleeve screen
    /// to resolve an album's primary artist for navigation and genre
    /// display without an extra Spotify request. Returns `nil` if that
    /// artist was never synced locally for this account (e.g. a
    /// various-artists compilation, or an artist not currently followed).
    func fetchArtist(accountID: String, artistID: String) throws -> CachedArtist? {
        var descriptor = FetchDescriptor<CachedArtist>(
            predicate: #Predicate { $0.spotifyArtistID == artistID && $0.spotifyAccountID == accountID }
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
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
        #if DEBUG
        let perfStart = PerfLog.begin()
        #endif
        let descriptor = FetchDescriptor<CachedAlbum>(
            predicate: #Predicate { $0.spotifyAccountID == accountID },
            sortBy: [SortDescriptor(\.title)]
        )
        let results = try modelContext.fetch(descriptor)
        #if DEBUG
        logger.debug("SwiftData retrieval (CachedAlbum by account): \(results.count, privacy: .public) rows in \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms")
        #endif
        return results
    }

    /// Cached albums for a single artist within an account — used by the
    /// artist discography screen so it never has to sort every cached
    /// album for the whole account just to show one artist's.
    ///
    /// Deliberately does NOT push `artistIDs.contains(artistID)` into the
    /// `#Predicate` itself: combining an array-membership check with the
    /// `spotifyAccountID` equality clause crashed with `EXC_BAD_ACCESS`
    /// inside `modelContext.fetch(descriptor)`. `artistIDs` is stored as an
    /// archived `[String]` attribute, not a to-many relationship, and
    /// SwiftData's predicate compiler mishandles pushing `.contains` on it
    /// down to the SQLite translation layer alongside a compound `&&`.
    /// Fetching by the indexed, scalar `spotifyAccountID` column only, then
    /// filtering the (small, per-account) in-memory result, sidesteps the
    /// crash entirely and is still fast at this cache's size.
    func fetchAlbums(accountID: String, artistID: String) throws -> [CachedAlbum] {
        #if DEBUG
        let perfStart = PerfLog.begin()
        #endif
        let descriptor = FetchDescriptor<CachedAlbum>(
            predicate: #Predicate { $0.spotifyAccountID == accountID }
        )
        let accountAlbums = try modelContext.fetch(descriptor)
        let results = accountAlbums.filter { $0.artistIDs.contains(artistID) }
        #if DEBUG
        logger.debug("SwiftData retrieval (CachedAlbum by artist): \(results.count, privacy: .public) of \(accountAlbums.count, privacy: .public) account rows in \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms")
        #endif
        return results
    }

    func albumCount(accountID: String) throws -> Int {
        let descriptor = FetchDescriptor<CachedAlbum>(
            predicate: #Predicate { $0.spotifyAccountID == accountID }
        )
        return try modelContext.fetchCount(descriptor)
    }

    /// Persists a full album-detail fetch: updates this album's own cached
    /// row with the richer fields the details endpoint returned (release
    /// date, total track count, total duration) and stamps
    /// `detailsLastSynchronizedAt`, then replaces its complete track
    /// listing. Does nothing if this album isn't already cached — the
    /// Album Sleeve screen is only ever reached for an already-cached
    /// album, so that should never happen in practice.
    ///
    /// Deliberately all-or-nothing: this is only ever called with a
    /// `SpotifyAlbumDetail` whose track pagination has already fully
    /// completed (`SpotifyService.fetchAlbumDetail` throws rather than
    /// returning a partial listing), so a cached album's track listing is
    /// always either complete or entirely absent — never partial.
    func upsertAlbumDetails(_ detail: SpotifyAlbumDetail, accountID: String) throws {
        let albumID = detail.id
        var descriptor = FetchDescriptor<CachedAlbum>(
            predicate: #Predicate { $0.spotifyAlbumID == albumID && $0.spotifyAccountID == accountID }
        )
        descriptor.fetchLimit = 1
        guard let album = try modelContext.fetch(descriptor).first else {
            #if DEBUG
            logger.error("upsertAlbumDetails called for an album not already cached (id: \(albumID, privacy: .public)) — ignoring.")
            #endif
            return
        }

        if let releaseDate = detail.releaseDate {
            album.releaseDate = releaseDate
        }
        if let releaseDatePrecision = detail.releaseDatePrecision {
            album.releaseDatePrecision = releaseDatePrecision
        }
        if let totalTracks = detail.totalTracks {
            album.totalTracks = totalTracks
        }
        album.totalDurationMs = detail.tracks.items.reduce(0) { $0 + $1.durationMs }
        album.detailsLastSynchronizedAt = .now

        try replaceTracks(detail.tracks.items, albumID: albumID, accountID: accountID)
        #if DEBUG
        logger.debug("Updated cached album details (id: \(albumID, privacy: .public)): \(detail.tracks.items.count, privacy: .public) tracks, total duration \(album.totalDurationMs ?? 0, privacy: .public)ms")
        #endif
    }

    // MARK: - Tracks

    /// Cached tracks for one album, explicitly ordered by disc then track
    /// number — SwiftData's own fetch/storage order is never relied on to
    /// preserve Spotify's original sequencing.
    func fetchTracks(accountID: String, albumID: String) throws -> [CachedTrack] {
        let descriptor = FetchDescriptor<CachedTrack>(
            predicate: #Predicate { $0.spotifyAccountID == accountID && $0.spotifyAlbumID == albumID }
        )
        let results = try modelContext.fetch(descriptor)
        return results.sorted { ($0.discNumber, $0.trackNumber) < ($1.discNumber, $1.trackNumber) }
    }

    /// Replaces this album's cached track listing wholesale: deletes any
    /// previously cached tracks for this album/account pair, then inserts
    /// the given tracks fresh. A full replace (rather than an incremental
    /// per-track upsert) is correct here because a complete track listing
    /// is only ever persisted in one batch — unlike artists/albums, which
    /// trickle in page by page across repeated calls and need to
    /// accumulate — so this is also what keeps a stale track from a
    /// since-edited Spotify listing from lingering alongside the new set.
    private func replaceTracks(_ tracks: [SpotifyTrack], albumID: String, accountID: String) throws {
        let existing = try fetchTracks(accountID: accountID, albumID: albumID)
        for track in existing {
            modelContext.delete(track)
        }
        for track in tracks {
            let cached = CachedTrack(
                spotifyTrackID: track.id,
                spotifyAccountID: accountID,
                spotifyAlbumID: albumID,
                trackURI: track.uri,
                title: track.name,
                discNumber: track.discNumber,
                trackNumber: track.trackNumber,
                durationMs: track.durationMs
            )
            modelContext.insert(cached)
        }
        #if DEBUG
        logger.debug("Replaced cached tracks for album (id: \(albumID, privacy: .public)): \(existing.count, privacy: .public) removed, \(tracks.count, privacy: .public) inserted.")
        #endif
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
