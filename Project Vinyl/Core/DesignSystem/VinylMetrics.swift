import Foundation

/// Spacing scale used for padding, stack spacing, and layout gaps.
enum VinylSpacing {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let sm: CGFloat = 6
    static let md: CGFloat = 8
    static let lg: CGFloat = 12
    static let xl: CGFloat = 16
    static let xxl: CGFloat = 24
}

/// Corner radius scale for cards, chips, and panels.
enum VinylRadius {
    static let small: CGFloat = 5
    static let medium: CGFloat = 12
    static let large: CGFloat = 22
}

enum VinylMetrics {
    /// Minimum width/height for any tappable control, per Apple's HIG.
    static let minimumInteractiveTarget: CGFloat = 44
}

/// Fixed icon point sizes, applied directly with no Dynamic Type scaling —
/// icon sizing must never be left to inherit an ambient/heading font or a
/// scaling mechanism, both of which previously let icons render oversized
/// or unpredictably sized.
enum VinylIconSize {
    /// No brand icon exists in the UI yet (brand signature is text-only);
    /// this token is defined for when one is introduced.
    static let brandIcon: CGFloat = 16
    static let searchIcon: CGFloat = 18
    static let sortIcon: CGFloat = 16
    static let navigation: CGFloat = 20
}
