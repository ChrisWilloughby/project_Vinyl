import SwiftUI

/// Top-of-screen header: an optional small brand signature above a large
/// title, with an optional supporting subtitle.
struct VinylScreenHeader: View {
    var brandSignature: String? = nil
    let title: String
    var subtitle: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: VinylSpacing.xs) {
            if let brandSignature {
                Text(brandSignature.uppercased())
                    .vinylTypography(.eyebrow)
                    .foregroundStyle(VinylColor.accent)
            }

            Text(title)
                .vinylTypography(.screenTitle)
                .foregroundStyle(VinylColor.primaryText)

            if let subtitle {
                Text(subtitle)
                    .vinylTypography(.body)
                    .foregroundStyle(VinylColor.secondaryText)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    VinylScreenHeader(
        brandSignature: "Project Vinyl",
        title: "Your Collection",
        subtitle: "42 albums, sorted by artist"
    )
    .padding()
    .background(VinylColor.background)
}
