import SwiftUI

/// Placeholder destination. Playback UI and controls arrive in a later phase.
struct NowPlayingView: View {
    var body: some View {
        VStack(spacing: VinylSpacing.lg) {
            Spacer()

            VinylSectionLabel(title: "Now Playing")

            Text("Nothing Playing")
                .vinylTypography(.screenTitle)
                .foregroundStyle(VinylColor.primaryText)

            Text("Playback controls and the current album will appear here.")
                .vinylTypography(.body)
                .foregroundStyle(VinylColor.secondaryText)
                .multilineTextAlignment(.center)

            Spacer()
        }
        .padding(VinylSpacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VinylColor.background.ignoresSafeArea())
    }
}

#Preview {
    NowPlayingView()
}
