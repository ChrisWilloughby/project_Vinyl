import Foundation

/// Pure album-level playback timeline calculations — Phase 04B.2d. Every
/// function here is independently testable with no SwiftUI, SwiftData, or
/// live Spotify connection involved; `VinylAlbumProgressView` is the only
/// consumer, and it calls these exact functions rather than reimplementing
/// any of this math.

// MARK: - Album timeline layout

/// One track's position within a laid-out album timeline — Spotify's
/// original disc/track ordering, with its cumulative start offset computed
/// from every preceding track's duration.
struct AlbumTimelineTrack: Equatable {
    let reference: PlaybackTrackReference
    let cumulativeStartMs: Int
}

/// A complete album's track listing laid out end-to-end — produced only by
/// `buildAlbumTimeline`, which returns `nil` whenever a meaningful timeline
/// can't be derived (no tracks, or every track reports zero duration), so a
/// caller always has a clear signal to fall back to track-level-only
/// progress rather than rendering a fabricated bar.
struct AlbumTimeline: Equatable {
    let tracks: [AlbumTimelineTrack]
    let totalDurationMs: Int

    /// Normalized (0...1) start position of each track, in the same order
    /// as `tracks` — the raw values a caller turns into track boundary
    /// markers. The first track's boundary is always `0`; callers rendering
    /// markers typically filter that (and any `1`) out since it coincides
    /// with the bar's own edge.
    var normalizedTrackStarts: [Double] {
        guard totalDurationMs > 0 else { return [] }
        return tracks.map { Double($0.cumulativeStartMs) / Double(totalDurationMs) }
    }
}

/// Lays out `tracks` in Spotify's original disc/track order (never by
/// title, which isn't guaranteed unique) and computes each one's cumulative
/// start offset. Negative or missing durations are treated as zero — never
/// allowed to shift a later track backward or make the running total
/// negative. The whole timeline is discarded (`nil`) if every track is
/// zero-duration, since a progress bar with no span to measure against
/// would be fabricated, not derived.
func buildAlbumTimeline(tracks: [PlaybackTrackReference]) -> AlbumTimeline? {
    guard !tracks.isEmpty else { return nil }
    let sorted = tracks.sorted { ($0.discNumber, $0.trackNumber) < ($1.discNumber, $1.trackNumber) }
    var cumulativeMs = 0
    var laidOut: [AlbumTimelineTrack] = []
    laidOut.reserveCapacity(sorted.count)
    for track in sorted {
        laidOut.append(AlbumTimelineTrack(reference: track, cumulativeStartMs: cumulativeMs))
        cumulativeMs += max(0, track.durationMs)
    }
    guard cumulativeMs > 0 else { return nil }
    return AlbumTimeline(tracks: laidOut, totalDurationMs: cumulativeMs)
}

/// Resolves which laid-out track is currently playing — confirmed track
/// identity (Spotify's track ID) first, since it's unambiguous; disc/track
/// position as a fallback for whenever identity alone can't resolve a
/// match. Never matches by title. `nil` whenever neither signal resolves,
/// so a caller never guesses at a current track.
func resolveCurrentTrackIndex(
    in timeline: AlbumTimeline,
    confirmedTrackID: String?,
    discNumber: Int?,
    trackNumber: Int?
) -> Int? {
    if let confirmedTrackID, let index = timeline.tracks.firstIndex(where: { $0.reference.id == confirmedTrackID }) {
        return index
    }
    if let discNumber, let trackNumber,
       let index = timeline.tracks.firstIndex(where: { $0.reference.discNumber == discNumber && $0.reference.trackNumber == trackNumber }) {
        return index
    }
    return nil
}

// MARK: - Album-level progress

/// Fully resolved album-level playback progress for one locally projected
/// track position.
struct AlbumPlaybackProgress: Equatable {
    let currentTrackIndex: Int
    let totalTracks: Int
    let elapsedMs: Int
    let totalDurationMs: Int
    let remainingMs: Int
    let normalizedProgress: Double
    let normalizedTrackBoundaries: [Double]
}

/// Combines a laid-out `timeline` with one resolved current-track index and
/// a locally projected position within that track into the full album-level
/// snapshot. `projectedTrackPositionMs` is clamped to the current track's
/// own duration first, so a projection that has run ahead of the last
/// confirmed position can never push the album-level elapsed time into the
/// next track's span before Spotify actually confirms the transition.
func albumPlaybackProgress(
    timeline: AlbumTimeline,
    currentTrackIndex: Int,
    projectedTrackPositionMs: Int
) -> AlbumPlaybackProgress? {
    guard timeline.tracks.indices.contains(currentTrackIndex) else { return nil }
    let track = timeline.tracks[currentTrackIndex]
    let trackDurationMs = max(0, track.reference.durationMs)
    let clampedPositionMs = min(max(0, projectedTrackPositionMs), trackDurationMs)
    let elapsedMs = track.cumulativeStartMs + clampedPositionMs
    let totalDurationMs = timeline.totalDurationMs
    let remainingMs = max(0, totalDurationMs - elapsedMs)
    let normalizedProgress = totalDurationMs > 0
        ? min(max(Double(elapsedMs) / Double(totalDurationMs), 0), 1)
        : 0
    return AlbumPlaybackProgress(
        currentTrackIndex: currentTrackIndex,
        totalTracks: timeline.tracks.count,
        elapsedMs: elapsedMs,
        totalDurationMs: totalDurationMs,
        remainingMs: remainingMs,
        normalizedProgress: normalizedProgress,
        normalizedTrackBoundaries: timeline.normalizedTrackStarts
    )
}

/// End-to-end: lays out `tracks`, resolves the current track from confirmed
/// identity/position, and projects album-level progress — `nil` whenever
/// any step can't be resolved (no/incomplete track listing, or the
/// currently confirmed track can't be matched against it), so a caller
/// always has a clear signal to fall back to track-level-only progress
/// instead (see `albumProgressDisplay`).
func resolveAlbumPlaybackProgress(
    tracks: [PlaybackTrackReference],
    confirmedTrackID: String?,
    discNumber: Int?,
    trackNumber: Int?,
    projectedTrackPositionMs: Int
) -> AlbumPlaybackProgress? {
    guard let timeline = buildAlbumTimeline(tracks: tracks),
          let index = resolveCurrentTrackIndex(in: timeline, confirmedTrackID: confirmedTrackID, discNumber: discNumber, trackNumber: trackNumber) else {
        return nil
    }
    return albumPlaybackProgress(timeline: timeline, currentTrackIndex: index, projectedTrackPositionMs: projectedTrackPositionMs)
}

// MARK: - Local playback position projection

/// Anchor for local position projection — the last confirmed playback
/// position paired with the wall-clock time it was observed, plus the
/// confirmed track's own duration and play/pause state. `PlaybackManager`
/// exposes one of these (`playbackPositionAnchor`) built from the same
/// `lastConfirmedInfo`/`lastKnownPlaybackTimestamp` every other
/// confirmation and reconciliation path already maintains — re-anchored
/// every time authoritative Web API state arrives.
struct PlaybackPositionAnchor: Equatable {
    let positionMs: Int
    let timestamp: Date
    let isPlaying: Bool
    let trackDurationMs: Int?
}

/// Projects a track-level playback position forward from the last
/// confirmed anchor using elapsed wall-clock time — frozen (returns
/// `basePositionMs` unchanged) while paused, and clamped to
/// `trackDurationMs` (when known) so projection can never run past the
/// current track's known end before Spotify actually confirms a
/// transition. `trackDurationMs == nil` projects unclamped.
func projectedPlaybackPositionMs(
    basePositionMs: Int,
    anchorTimestamp: Date,
    isPlaying: Bool,
    trackDurationMs: Int?,
    now: Date = .now
) -> Int {
    let clampedBase = max(0, basePositionMs)
    guard isPlaying else { return clampedBase }
    let elapsedMs = max(0, now.timeIntervalSince(anchorTimestamp) * 1000)
    let projectedMs = Double(clampedBase) + elapsedMs
    guard let trackDurationMs else { return Int(projectedMs) }
    return Int(min(projectedMs, Double(max(0, trackDurationMs))))
}

// MARK: - Display-ready progress (album-level, with track-level fallback)

/// What `VinylAlbumProgressView` renders — either full album-level progress
/// (`isAlbumLevel == true`) or, when complete/reliable track metadata isn't
/// available, a track-level-only fallback clearly distinguished by the same
/// flag. `nil` whenever neither is possible (no track duration known at
/// all), so the view renders nothing rather than fabricating a bar.
struct AlbumProgressDisplay: Equatable {
    let elapsedMs: Int
    let totalMs: Int
    let remainingMs: Int
    let normalizedProgress: Double
    let trackNumber: Int?
    let totalTracks: Int?
    let normalizedTrackBoundaries: [Double]
    let isAlbumLevel: Bool
}

/// Builds the display-ready snapshot — album-level progress whenever
/// `resolveAlbumPlaybackProgress` can resolve one, otherwise a track-level
/// fallback built from `fallbackTrackDurationMs` (the confirmed track's own
/// known duration) if even that is available.
func albumProgressDisplay(
    tracks: [PlaybackTrackReference],
    confirmedTrackID: String?,
    discNumber: Int?,
    trackNumber: Int?,
    projectedTrackPositionMs: Int,
    fallbackTrackDurationMs: Int?
) -> AlbumProgressDisplay? {
    if let progress = resolveAlbumPlaybackProgress(
        tracks: tracks,
        confirmedTrackID: confirmedTrackID,
        discNumber: discNumber,
        trackNumber: trackNumber,
        projectedTrackPositionMs: projectedTrackPositionMs
    ) {
        return AlbumProgressDisplay(
            elapsedMs: progress.elapsedMs,
            totalMs: progress.totalDurationMs,
            remainingMs: progress.remainingMs,
            normalizedProgress: progress.normalizedProgress,
            trackNumber: progress.currentTrackIndex + 1,
            totalTracks: progress.totalTracks,
            normalizedTrackBoundaries: progress.normalizedTrackBoundaries,
            isAlbumLevel: true
        )
    }

    guard let fallbackTrackDurationMs, fallbackTrackDurationMs > 0 else { return nil }
    let clampedMs = min(max(0, projectedTrackPositionMs), fallbackTrackDurationMs)
    let normalizedProgress = min(max(Double(clampedMs) / Double(fallbackTrackDurationMs), 0), 1)
    return AlbumProgressDisplay(
        elapsedMs: clampedMs,
        totalMs: fallbackTrackDurationMs,
        remainingMs: fallbackTrackDurationMs - clampedMs,
        normalizedProgress: normalizedProgress,
        trackNumber: trackNumber,
        totalTracks: nil,
        normalizedTrackBoundaries: [],
        isAlbumLevel: false
    )
}

// MARK: - Track boundary marker presentation

/// Which side of the progress indicator's fill edge a track boundary
/// marker falls on — a renderer needs this because no single flat color
/// has enough contrast against both the bright filled segment and the
/// near-black unfilled one; `.filled` markers need a dark tone, `.unfilled`
/// markers need a light tone.
enum AlbumProgressMarkerZone: Equatable {
    case filled
    case unfilled
}

/// Classifies one normalized track boundary position against the current
/// normalized playback progress. A boundary exactly at the fill edge is
/// treated as `.unfilled` (not yet reached) rather than `.filled`.
func albumProgressMarkerZone(forBoundaryAt position: Double, normalizedProgress: Double) -> AlbumProgressMarkerZone {
    position < normalizedProgress ? .filled : .unfilled
}
