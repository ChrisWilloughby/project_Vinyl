import SwiftUI

/// Where a `VinylTabBarItem`'s icon comes from.
enum VinylTabBarIcon: Equatable {
    /// A plain SF Symbol.
    case system(String)
    /// A custom template image asset from the asset catalog.
    case asset(name: String)
}

/// Data for a single `VinylTabBar` destination. Deliberately app-agnostic —
/// the bar itself doesn't know what screens exist, only how to render items.
struct VinylTabBarItem: Identifiable, Equatable {
    let id: String
    let title: String
    let icon: VinylTabBarIcon

    init(id: String, title: String, icon: VinylTabBarIcon) {
        self.id = id
        self.title = title
        self.icon = icon
    }
}

/// Custom bottom navigation bar built from Vinyl design tokens: equally
/// distributed destinations, 20pt icons, 11pt semibold labels, 4pt
/// icon/label spacing, 8pt top padding above the icons, a 56pt content
/// height (excluding the home indicator safe area, which the native bottom
/// safe area already reserves), and a subtle active indicator beneath the
/// selected item's label.
struct VinylTabBar: View {
    let items: [VinylTabBarItem]
    @Binding var selection: VinylTabBarItem.ID

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items) { item in
                tabButton(for: item)
            }
        }
        .background(VinylColor.surfaceOverlay)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(VinylColor.subtleBorder)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private func tabButton(for item: VinylTabBarItem) -> some View {
        let isSelected = item.id == selection

        Button {
            selection = item.id
        } label: {
            VStack(spacing: VinylSpacing.xs) {
                iconView(for: item.icon, isSelected: isSelected)

                Text(item.title)
                    .vinylTypography(.navigation)
                    .lineLimit(1)
                    .foregroundStyle(isSelected ? VinylColor.accent : VinylColor.secondaryText)

                Capsule()
                    .fill(isSelected ? VinylColor.accent : .clear)
                    .frame(width: 17, height: 2)
            }
            .padding(.top, VinylSpacing.md)
            .frame(maxWidth: .infinity, minHeight: 56)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(item.title))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    /// Both branches render into a fixed 20×20pt frame so SF Symbols and the
    /// custom template asset line up identically in the bar regardless of
    /// their own intrinsic/glyph dimensions.
    @ViewBuilder
    private func iconView(for icon: VinylTabBarIcon, isSelected: Bool) -> some View {
        let tint = isSelected ? VinylColor.accent : VinylColor.secondaryText

        switch icon {
        case .system(let name):
            Image(systemName: name)
                .font(.system(size: VinylIconSize.navigation, weight: .regular))
                .foregroundStyle(tint)
                .frame(width: VinylIconSize.navigation, height: VinylIconSize.navigation)
        case .asset(let name):
            Image(name)
                .renderingMode(.template)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: VinylIconSize.navigation, height: VinylIconSize.navigation)
                .foregroundStyle(tint)
        }
    }
}

private struct VinylTabBarPreviewWrapper: View {
    @State private var selection = "collection"

    var body: some View {
        VinylTabBar(
            items: [
                VinylTabBarItem(id: "collection", title: "Collection", icon: .asset(name: "VinylCollectionIcon")),
                VinylTabBarItem(id: "discover", title: "Discover", icon: .system("magnifyingglass")),
                VinylTabBarItem(id: "nowPlaying", title: "Now Playing", icon: .system("waveform")),
            ],
            selection: $selection
        )
    }
}

#Preview {
    VStack {
        Spacer()
        VinylTabBarPreviewWrapper()
    }
    .background(VinylColor.background)
}
