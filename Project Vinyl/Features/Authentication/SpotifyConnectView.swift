import SwiftUI

/// Shown whenever there's no usable Spotify session: before the user has
/// ever connected, after signing out, or when a stored session couldn't be
/// restored at launch. Drives the existing PKCE flow in `SpotifyAuthManager`
/// and reflects its state back — it doesn't implement any auth logic itself.
struct SpotifyConnectView: View {
    @Environment(SpotifyAuthManager.self) private var authManager

    var body: some View {
        ZStack {
            VinylColor.background.ignoresSafeArea()

            VStack(spacing: VinylSpacing.xxl) {
                Spacer()

                VinylScreenHeader(
                    brandSignature: "Project Vinyl",
                    title: "Your music. Your collection.",
                    subtitle: "Connect Spotify to explore the albums from the artists you follow."
                )

                statusContent

                Spacer()
            }
            .padding(VinylSpacing.xxl)
        }
    }

    @ViewBuilder
    private var statusContent: some View {
        switch authManager.state {
        case .authenticating:
            ProgressView()
                .tint(VinylColor.accent)
                .frame(minHeight: VinylMetrics.minimumInteractiveTarget)
                .accessibilityLabel(Text("Connecting to Spotify"))

        case .error(let message):
            VStack(alignment: .leading, spacing: VinylSpacing.md) {
                Text(message)
                    .vinylTypography(.metadata)
                    .foregroundStyle(VinylColor.secondaryText)

                connectButton(title: "Try Again")
            }

        case .initializing, .disconnected, .connected:
            connectButton(title: "Connect to Spotify")
        }
    }

    private func connectButton(title: String) -> some View {
        Button {
            Task { try? await authManager.authorize() }
        } label: {
            Text(title)
                .vinylTypography(.filter)
                .foregroundStyle(VinylColor.background)
                .frame(maxWidth: .infinity, minHeight: VinylMetrics.minimumInteractiveTarget)
                .background(
                    RoundedRectangle(cornerRadius: VinylRadius.large, style: .continuous)
                        .fill(VinylColor.accent)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
    }
}

#Preview {
    SpotifyConnectView()
        .environment(SpotifyAuthManager())
}
