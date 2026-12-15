import SwiftUI

/// A single filter toggle, used for genre/mood/collection filtering rows.
struct VinylFilterChip: View {
    let title: String
    let isSelected: Bool
    /// When true, the chip expands to fill its container's width (e.g. an
    /// equally-distributed row of chips) instead of hugging its text.
    var fillsAvailableWidth: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .vinylTypography(.filter)
                .lineLimit(1)
                .foregroundStyle(isSelected ? VinylColor.accent : VinylColor.primaryText)
                .frame(maxWidth: fillsAvailableWidth ? .infinity : nil)
                .padding(.horizontal, VinylSpacing.lg)
                .frame(minHeight: VinylMetrics.minimumInteractiveTarget)
                .background(
                    RoundedRectangle(cornerRadius: VinylRadius.large, style: .continuous)
                        .fill(isSelected ? VinylColor.surface : VinylColor.surfaceOverlay)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: VinylRadius.large, style: .continuous)
                        .strokeBorder(isSelected ? VinylColor.accent : VinylColor.subtleBorder, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }
}

#Preview {
    HStack(spacing: VinylSpacing.sm) {
        VinylFilterChip(title: "All", isSelected: true) {}
        VinylFilterChip(title: "Jazz", isSelected: false) {}
    }
    .padding()
    .background(VinylColor.background)
}
