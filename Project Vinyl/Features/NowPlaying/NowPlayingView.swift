import SwiftUI

/// Now Playing: shows the last *confirmed* album — reading
/// `PlaybackManager.nowPlayingDisplayState` rather than `status` directly,
/// so switching tabs or starting a different album from elsewhere never
/// blanks or replaces what's shown here until a new confirmation actually
/// lands — plus pause/resume/skip controls (Phase 04B.2b). No progress bar,
/// seek, shuffle/repeat, or queue controls yet.
struct NowPlayingView: View {
    @Environment(PlaybackManager.self) private var playbackManager

    var body: some View {
        Group {
            switch playbackManager.nowPlayingDisplayState {
            case .confirmed(let info):
                confirmedLayout(info)
            case .external(let snapshot):
                placeholderLayout(
                    title: "Playing Elsewhere",
                    message: snapshot.trackTitle.map { "Spotify is now playing \"\($0)\" outside Vinyl." } ?? "Spotify is playing something outside Vinyl.",
                    showsProgress: false
                )
            case .awaitingConfirmation:
                placeholderLayout(
                    title: "Starting Playback",
                    message: "Confirming playback on Spotify…",
                    showsProgress: true
                )
            case .empty:
                placeholderLayout(
                    title: "Nothing Playing",
                    message: "Play an album from your collection to see it here.",
                    showsProgress: false
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VinylColor.background.ignoresSafeArea())
    }

    // MARK: - Confirmed

    private func confirmedLayout(_ info: NowPlayingAlbumInfo) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VinylSpacing.xl) {
                VinylSectionLabel(title: "Now Playing")

                artwork(url: info.artworkURL)
                    .padding(.horizontal, VinylSpacing.md)

                VStack(alignment: .leading, spacing: VinylSpacing.xxs) {
                    Text(info.albumTitle)
                        .vinylTypography(.screenTitle)
                        .foregroundStyle(VinylColor.primaryText)
                        .lineLimit(2)

                    Text(info.artistName)
                        .vinylTypography(.body)
                        .foregroundStyle(VinylColor.secondaryText)
                        .lineLimit(1)

                    if let trackTitle = info.trackTitle {
                        Text(trackTitle)
                            .vinylTypography(.trackTitle)
                            .foregroundStyle(VinylColor.accent)
                            .lineLimit(1)
                            .padding(.top, VinylSpacing.sm)
                    }

                    Text(info.isPlaying ? "Playing on Spotify" : "Paused on Spotify")
                        .vinylTypography(.metadata)
                        .foregroundStyle(VinylColor.secondaryText)
                        .padding(.top, VinylSpacing.xxs)
                }

                VinylAlbumProgressView(
                    tracks: playbackManager.currentAlbumTracks,
                    confirmedTrackID: info.trackID,
                    discNumber: info.discNumber,
                    trackNumber: info.trackNumber,
                    anchor: playbackManager.playbackPositionAnchor
                )

                playbackControls(info)
            }
            .padding(.horizontal, VinylSpacing.xxl)
            .padding(.top, VinylSpacing.xl)
            // Extra clearance so the last line can scroll completely clear
            // of the persistent bottom navigation bar, which overlays this
            // screen's content.
            .padding(.bottom, VinylSpacing.xxl + 80)
        }
    }

    // MARK: - Placeholder (no active playback / awaiting confirmation)

    private func placeholderLayout(title: String, message: String, showsProgress: Bool) -> some View {
        VStack(spacing: VinylSpacing.lg) {
            Spacer()

            VinylSectionLabel(title: "Now Playing")

            VStack(spacing: VinylSpacing.sm) {
                if showsProgress {
                    ProgressView()
                        .tint(VinylColor.accent)
                }

                Text(title)
                    .vinylTypography(.screenTitle)
                    .foregroundStyle(VinylColor.primaryText)

                Text(message)
                    .vinylTypography(.body)
                    .foregroundStyle(VinylColor.secondaryText)
                    .multilineTextAlignment(.center)
            }

            Spacer()
        }
        .padding(VinylSpacing.xxl)
    }

    // MARK: - Playback controls

    /// Previous / Play-Pause / Next, centered beneath the track info. The
    /// central control carries the strongest visual hierarchy (larger,
    /// filled, circular) — Previous/Next are plain icon buttons. Each
    /// button is individually disabled by `PlaybackManager`'s own
    /// availability rules (`canUseControls`/`canSkipToNext`/
    /// `canSkipToPrevious`) rather than a single all-or-nothing switch, so
    /// e.g. Next alone can go quiet at the album's last track while Previous
    /// and the play/pause toggle stay usable.
    private func playbackControls(_ info: NowPlayingAlbumInfo) -> some View {
        HStack(spacing: VinylSpacing.xxl) {
            Spacer(minLength: 0)

            controlButton(
                systemName: "backward.fill",
                accessibilityLabel: "Previous Track",
                isEnabled: playbackManager.canSkipToPrevious,
                action: playbackManager.skipToPrevious
            )

            playPauseButton(isPlaying: info.isPlaying)

            controlButton(
                systemName: "forward.fill",
                accessibilityLabel: "Next Track",
                isEnabled: playbackManager.canSkipToNext,
                action: playbackManager.skipToNext
            )

            Spacer(minLength: 0)
        }
        .padding(.top, VinylSpacing.md)
    }

    private func controlButton(systemName: String, accessibilityLabel: String, isEnabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: VinylIconSize.playbackSecondary, weight: .semibold))
                .foregroundStyle(VinylColor.primaryText)
                .frame(width: VinylMetrics.minimumInteractiveTarget, height: VinylMetrics.minimumInteractiveTarget)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.35)
        .accessibilityLabel(Text(accessibilityLabel))
    }

    /// Calls `pause()`/`resume()` directly rather than a single combined
    /// toggle method on `PlaybackManager` — the two are kept as distinct
    /// application-level operations (Phase 04B.2b §1), this is simply the
    /// one place that decides which to call based on the confirmed state.
    private func playPauseButton(isPlaying: Bool) -> some View {
        Button {
            if isPlaying {
                playbackManager.pause()
            } else {
                playbackManager.resume()
            }
        } label: {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: VinylIconSize.playbackPrimary, weight: .semibold))
                .foregroundStyle(VinylColor.background)
                .frame(width: VinylMetrics.playbackPrimaryControlDiameter, height: VinylMetrics.playbackPrimaryControlDiameter)
                .background(VinylColor.accent)
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!playbackManager.canUseControls)
        .opacity(playbackManager.canUseControls ? 1 : 0.5)
        .accessibilityLabel(Text(isPlaying ? "Pause" : "Play"))
    }

    // MARK: - Artwork

    /// Square, unaltered artwork — no cropping, filters, or overlays —
    /// matching the treatment established on the Album Sleeve's front face.
    /// Falls back to a plain placeholder both when no artwork URL is known
    /// at all and when a known URL fails to load.
    @ViewBuilder
    private func artwork(url: URL?) -> some View {
        Group {
            if let url {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    default:
                        artworkPlaceholder
                    }
                }
            } else {
                artworkPlaceholder
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: VinylRadius.medium, style: .continuous))
    }

    private var artworkPlaceholder: some View {
        ZStack {
            Rectangle()
                .fill(VinylColor.surface)
            Image(systemName: "photo")
                .font(.system(size: VinylIconSize.navigation))
                .foregroundStyle(VinylColor.secondaryText)
        }
    }
}

#Preview {
    let authManager = SpotifyAuthManager()
    #if canImport(SpotifyiOS)
    let playbackManager = PlaybackManager(authManager: authManager, appRemoteManager: SpotifyAppRemoteManager())
    #else
    let playbackManager = PlaybackManager(authManager: authManager)
    #endif

    NowPlayingView()
        .environment(playbackManager)
}
