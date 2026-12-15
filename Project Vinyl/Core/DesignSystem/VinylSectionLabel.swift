import SwiftUI

/// Small uppercase label used to introduce a section (e.g. "RECENTLY ADDED").
struct VinylSectionLabel: View {
    let title: String

    var body: some View {
        Text(title.uppercased())
            .vinylTypography(.eyebrow)
            .foregroundStyle(VinylColor.secondaryText)
    }
}

#Preview {
    VinylSectionLabel(title: "Recently Added")
        .padding()
        .background(VinylColor.background)
}
