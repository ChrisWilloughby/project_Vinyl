import SwiftUI

/// Minimal Now Playing destination for this phase: reflects
/// `PlaybackManager`'s own confirmed state, with no track-level controls or
/// continuous playback polling yet — those arrive in a later phase.
///
/// Phase 04B.1h: reads `PlaybackManager.status` directly rather than
/// `SpotifyAppRemoteManager`'s live player-state subscription — the Web API
/// is now the primary playback transport (App Remote is only a no-device
/// fallback), so `PlaybackManager` is the one source of truth that's
/// accurate regardless of which transport actually confirmed playback.
struct NowPlayingView: View {
    @Environment(PlaybackManager.self) private var playbackManager

    var body: some View {
        VStack(spacing: VinylSpacing.lg) {
            Spacer()

            VinylSectionLabel(title: "Now Playing")

            content

            Spacer()
        }
        .padding(VinylSpacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VinylColor.background.ignoresSafeArea())
    }

    @ViewBuilder
    private var content: some View {
        if case .confirmed(let info) = playbackManager.status {
            VStack(spacing: VinylSpacing.sm) {
                Text(info.albumTitle)
                    .vinylTypography(.screenTitle)
                    .foregroundStyle(VinylColor.primaryText)
                    .multilineTextAlignment(.center)

                Text(info.artistName)
                    .vinylTypography(.body)
                    .foregroundStyle(VinylColor.secondaryText)

                Text("Confirmed playing on Spotify")
                    .vinylTypography(.metadata)
                    .foregroundStyle(VinylColor.accent)
            }
        } else {
            VStack(spacing: VinylSpacing.sm) {
                Text("Nothing Playing")
                    .vinylTypography(.screenTitle)
                    .foregroundStyle(VinylColor.primaryText)

                Text("Playback controls and the current album will appear here.")
                    .vinylTypography(.body)
                    .foregroundStyle(VinylColor.secondaryText)
                    .multilineTextAlignment(.center)
            }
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
