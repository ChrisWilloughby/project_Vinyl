import SwiftUI

/// Minimal Now Playing destination for this phase: reflects live playback
/// state, with no track-level controls or complete Now Playing interface
/// yet — those arrive in a later phase.
///
/// On iOS, this reads directly from the shared `SpotifyAppRemoteManager`'s
/// player-state subscription — the primary, continuously-updating source of
/// truth for what Spotify is actually doing, independent of whatever
/// triggered playback. On other platforms this app target also runs on
/// (where the App Remote SDK isn't available), it falls back to
/// `PlaybackManager`'s one-shot Web API confirmation.
struct NowPlayingView: View {
    @Environment(PlaybackManager.self) private var playbackManager
    #if canImport(SpotifyiOS)
    @Environment(SpotifyAppRemoteManager.self) private var appRemoteManager
    #endif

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
        #if canImport(SpotifyiOS)
        if case .confirmed(let snapshot) = appRemoteManager.playbackStatus {
            confirmedContent(
                albumTitle: snapshot.contextTitle,
                artistName: snapshot.artistName,
                statusText: snapshot.isPaused ? "Paused on Spotify" : "Playing on Spotify"
            )
        } else {
            placeholderContent
        }
        #else
        if case .confirmed(let info) = playbackManager.status {
            confirmedContent(
                albumTitle: info.albumTitle,
                artistName: info.artistName,
                statusText: "Confirmed playing on Spotify"
            )
        } else {
            placeholderContent
        }
        #endif
    }

    private func confirmedContent(albumTitle: String, artistName: String, statusText: String) -> some View {
        VStack(spacing: VinylSpacing.sm) {
            Text(albumTitle)
                .vinylTypography(.screenTitle)
                .foregroundStyle(VinylColor.primaryText)
                .multilineTextAlignment(.center)

            Text(artistName)
                .vinylTypography(.body)
                .foregroundStyle(VinylColor.secondaryText)

            Text(statusText)
                .vinylTypography(.metadata)
                .foregroundStyle(VinylColor.accent)
        }
    }

    private var placeholderContent: some View {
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

#Preview {
    let authManager = SpotifyAuthManager()
    #if canImport(SpotifyiOS)
    let appRemoteManager = SpotifyAppRemoteManager()
    let playbackManager = PlaybackManager(authManager: authManager, appRemoteManager: appRemoteManager)
    #else
    let playbackManager = PlaybackManager(authManager: authManager)
    #endif

    NowPlayingView()
        .environment(playbackManager)
        #if canImport(SpotifyiOS)
        .environment(appRemoteManager)
        #endif
}
