import SwiftUI

/// A small "< Back to X" row used atop pushed screens that otherwise hide
/// the native navigation bar (every screen in this app uses its own custom
/// header rather than native chrome). Tapping it pops the current screen
/// off the enclosing `NavigationStack`.
struct VinylBackNavigationRow: View {
    let title: String

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button {
            dismiss()
        } label: {
            HStack(spacing: VinylSpacing.xxs) {
                Image(systemName: "chevron.left")
                    .font(.system(size: VinylIconSize.navigation, weight: .semibold))
                Text(title)
                    .vinylTypography(.navigation)
            }
            .foregroundStyle(VinylColor.accent)
            .frame(minHeight: VinylMetrics.minimumInteractiveTarget, alignment: .leading)
        }
        .buttonStyle(.plain)
    }
}

#Preview {
    VinylBackNavigationRow(title: "Collection")
        .padding()
        .background(VinylColor.background)
}
