import SwiftUI

/// A search entry point styled like a search field but presented as a single
/// tappable control (e.g. to push a dedicated search screen), rather than an
/// inline editable text field.
struct VinylSearchControl: View {
    var placeholder: String = "Search"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: VinylSpacing.sm) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: VinylIconSize.searchIcon, weight: .regular))
                    .foregroundStyle(VinylColor.secondaryText)

                Text(placeholder)
                    .vinylTypography(.body)
                    .foregroundStyle(VinylColor.secondaryText)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, VinylSpacing.lg)
            .frame(minHeight: VinylMetrics.minimumInteractiveTarget)
            .background(
                RoundedRectangle(cornerRadius: VinylRadius.medium, style: .continuous)
                    .fill(VinylColor.surfaceOverlay)
            )
            .overlay(
                RoundedRectangle(cornerRadius: VinylRadius.medium, style: .continuous)
                    .strokeBorder(VinylColor.subtleBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(placeholder))
        .accessibilityAddTraits([.isButton, .isSearchField])
    }
}

#Preview {
    VinylSearchControl(placeholder: "Search albums, artists") {}
        .padding()
        .background(VinylColor.background)
}
