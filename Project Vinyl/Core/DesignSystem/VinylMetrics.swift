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
    /// Diameter of the central play/pause control in Now Playing —
    /// intentionally larger than `minimumInteractiveTarget` so it reads as
    /// the dominant control in the playback control group.
    static let playbackPrimaryControlDiameter: CGFloat = 64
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
    /// Previous/Next controls in Now Playing — smaller than
    /// `playbackPrimary` so the central play/pause control keeps the
    /// strongest visual hierarchy in the group.
    static let playbackSecondary: CGFloat = 20
    /// Central play/pause control in Now Playing.
    static let playbackPrimary: CGFloat = 26
}
