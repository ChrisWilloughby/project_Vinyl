import SwiftUI

/// Minimal loading state shown only while `SpotifyAuthManager` is checking
/// the Keychain at launch, before it knows whether to show the connect
/// screen or the main app.
struct VinylLoadingView: View {
    var body: some View {
        ZStack {
            VinylColor.background.ignoresSafeArea()

            ProgressView()
                .tint(VinylColor.accent)
        }
    }
}

#Preview {
    VinylLoadingView()
}
