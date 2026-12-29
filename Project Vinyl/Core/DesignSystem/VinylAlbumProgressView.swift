import SwiftUI
import os

/// Album-level (or, when complete track metadata isn't available,
/// track-level) playback progress — Phase 04B.2d. Read-only: no seeking,
/// no tappable track markers. Placed between the current track info and
/// the playback controls in Now Playing.
///
/// Advances its displayed position locally between synchronization fetches
/// using `TimelineView` rather than publishing high-frequency playback
/// state anywhere — no additional Spotify API requests are made to render
/// or update this view. All of the actual math (laying out the album,
/// resolving the current track, projecting the position, clamping/
/// falling back) lives in the pure, independently tested functions in
/// `AlbumPlaybackTimeline.swift`; this view only renders their result.
struct VinylAlbumProgressView: View {
    let tracks: [PlaybackTrackReference]
    let confirmedTrackID: String?
    let discNumber: Int?
    let trackNumber: Int?
    let anchor: PlaybackPositionAnchor?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "AlbumProgress")

    var body: some View {
        if let anchor {
            if anchor.isPlaying {
                // Playing: advance the displayed position locally once a
                // second between synchronization fetches, without
                // publishing any high-frequency state change elsewhere in
                // the app.
                TimelineView(.periodic(from: anchor.timestamp, by: 1)) { context in
                    displayBody(now: context.date, anchor: anchor)
                }
            } else {
                // Paused: render once from the frozen anchor — no
                // `TimelineView` tick needed at all while the position
                // can't change.
                displayBody(now: anchor.timestamp, anchor: anchor)
            }
        }
    }

    @ViewBuilder
    private func displayBody(now: Date, anchor: PlaybackPositionAnchor) -> some View {
        let projectedPositionMs = projectedPlaybackPositionMs(
            basePositionMs: anchor.positionMs,
            anchorTimestamp: anchor.timestamp,
            isPlaying: anchor.isPlaying,
            trackDurationMs: anchor.trackDurationMs,
            now: now
        )
        if let display = albumProgressDisplay(
            tracks: tracks,
            confirmedTrackID: confirmedTrackID,
            discNumber: discNumber,
            trackNumber: trackNumber,
            projectedTrackPositionMs: projectedPositionMs,
            fallbackTrackDurationMs: anchor.trackDurationMs
        ) {
            progressLayout(display)
                .logAlbumProgressDiagnostics(display, tracks: tracks, logger: logger)
        }
    }

    private func progressLayout(_ display: AlbumProgressDisplay) -> some View {
        VStack(alignment: .leading, spacing: VinylSpacing.xs) {
            HStack {
                if let label = trackCountLabel(display) {
                    Text(label)
                }
                Spacer()
                Text(display.isAlbumLevel ? "Album Progress" : "Track Progress")
            }
            .vinylTypography(.metadata)
            .foregroundStyle(VinylColor.secondaryText)

            progressBar(display)
                .frame(height: 6)

            HStack {
                Text(formattedDuration(display.elapsedMs))
                Spacer()
                Text(formattedDuration(display.totalMs))
            }
            .vinylTypography(.metadata)
            .foregroundStyle(VinylColor.secondaryText)
        }
        .padding(.top, VinylSpacing.md)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(display.isAlbumLevel ? "Album progress" : "Track progress"))
        .accessibilityValue(Text(accessibilityValue(display)))
    }

    private func trackCountLabel(_ display: AlbumProgressDisplay) -> String? {
        guard let trackNumber = display.trackNumber else { return nil }
        if let totalTracks = display.totalTracks {
            return "Track \(trackNumber) of \(totalTracks)"
        }
        return "Track \(trackNumber)"
    }

    private func accessibilityValue(_ display: AlbumProgressDisplay) -> String {
        var components = [
            "\(formattedDuration(display.elapsedMs)) elapsed",
            "\(formattedDuration(display.remainingMs)) remaining",
            "total \(formattedDuration(display.totalMs))"
        ]
        if let trackNumber = display.trackNumber, let totalTracks = display.totalTracks {
            components.append("track \(trackNumber) of \(totalTracks)")
        }
        return components.joined(separator: ", ")
    }

    /// The progress indicator itself plus its track boundary markers.
    /// Markers are rendered as thin notches, overlaid *outside* the
    /// capsule's own clip so they can extend slightly above and below it,
    /// and colored per-marker (dark over the filled segment, light over
    /// the unfilled segment) so they stay visible against both — not as
    /// separate views that could be mistaken for tappable controls, and
    /// not exposed individually to accessibility at all, since the parent
    /// `progressLayout` already collapses this entire region into a single
    /// accessibility element (`.accessibilityElement(children: .ignore)`).
    @ViewBuilder
    private func progressBar(_ display: AlbumProgressDisplay) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let barHeight = geometry.size.height

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(VinylColor.surfaceOverlay)

                Capsule()
                    .fill(VinylColor.accent)
                    .frame(width: width * display.normalizedProgress)
                    .animation(reduceMotion ? nil : .linear(duration: 1), value: display.normalizedProgress)
            }
            .clipShape(Capsule())
            .overlay(alignment: .leading) {
                ForEach(Array(display.normalizedTrackBoundaries.enumerated()), id: \.offset) { _, position in
                    if position > 0 && position < 1 {
                        Capsule()
                            .fill(markerColor(forBoundaryAt: position, normalizedProgress: display.normalizedProgress))
                            .frame(width: 2, height: barHeight + 4)
                            .offset(x: width * position - 1)
                    }
                }
            }
        }
    }

    /// Maps a boundary's resolved zone (see `albumProgressMarkerZone` in
    /// `AlbumPlaybackTimeline.swift`) to the design-system color that reads
    /// clearly against that zone's background — dark over the bright
    /// `accent` fill, a dimmed light tone over the near-black
    /// `surfaceOverlay`.
    private func markerColor(forBoundaryAt position: Double, normalizedProgress: Double) -> Color {
        switch albumProgressMarkerZone(forBoundaryAt: position, normalizedProgress: normalizedProgress) {
        case .filled:
            VinylColor.background
        case .unfilled:
            VinylColor.secondaryText.opacity(0.6)
        }
    }

    private func formattedDuration(_ ms: Int) -> String {
        let totalSeconds = max(0, ms) / 1000
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

#if DEBUG
/// Diagnostic snapshot for identifying which display mode rendered and
/// how many tracks/boundaries it resolved — logged only on genuine change
/// (not every per-second `TimelineView` tick) so it stays lightweight.
private struct AlbumProgressDiagnosticsSnapshot: Equatable {
    let isAlbumLevel: Bool
    let suppliedTrackCount: Int
    let totalTracks: Int?
    let boundaryCount: Int
}
#endif

private extension View {
    @ViewBuilder
    func logAlbumProgressDiagnostics(
        _ display: AlbumProgressDisplay,
        tracks: [PlaybackTrackReference],
        logger: Logger
    ) -> some View {
        #if DEBUG
        self.onChange(
            of: AlbumProgressDiagnosticsSnapshot(
                isAlbumLevel: display.isAlbumLevel,
                suppliedTrackCount: tracks.count,
                totalTracks: display.totalTracks,
                boundaryCount: display.normalizedTrackBoundaries.count
            ),
            initial: true
        ) { _, snapshot in
            logger.debug(
                "Album progress mode=\(snapshot.isAlbumLevel ? "album" : "track", privacy: .public) suppliedTracks=\(snapshot.suppliedTrackCount, privacy: .public) totalTracks=\(snapshot.totalTracks.map(String.init) ?? "nil", privacy: .public) boundaries=\(snapshot.boundaryCount, privacy: .public)"
            )
        }
        #else
        self
        #endif
    }
}

#Preview {
    VinylAlbumProgressView(
        tracks: [
            PlaybackTrackReference(id: "1", uri: "spotify:track:1", title: "One", durationMs: 180_000, discNumber: 1, trackNumber: 1),
            PlaybackTrackReference(id: "2", uri: "spotify:track:2", title: "Two", durationMs: 210_000, discNumber: 1, trackNumber: 2),
            PlaybackTrackReference(id: "3", uri: "spotify:track:3", title: "Three", durationMs: 195_000, discNumber: 1, trackNumber: 3)
        ],
        confirmedTrackID: "2",
        discNumber: 1,
        trackNumber: 2,
        anchor: PlaybackPositionAnchor(positionMs: 60_000, timestamp: .now, isPlaying: true, trackDurationMs: 210_000)
    )
    .padding()
    .background(VinylColor.background)
}
