import SwiftUI

/// Placeholder destination. Full Discover functionality arrives in a later phase.
struct DiscoverView: View {
    var body: some View {
        VStack(spacing: VinylSpacing.lg) {
            Spacer()

            VinylSectionLabel(title: "Discover")

            Text("Discover")
                .vinylTypography(.screenTitle)
                .foregroundStyle(VinylColor.primaryText)

            Text("New artists, genres, and moods to explore are coming soon.")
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
    DiscoverView()
}
