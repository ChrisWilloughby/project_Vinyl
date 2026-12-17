import SwiftUI

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Typography tokens for Project Vinyl. Each case carries an explicit,
/// fixed point size and weight. These do not scale with Dynamic Type —
/// see `VinylTypographyModifier` for why.
enum VinylFont {
    case screenTitle
    case albumTitle
    case trackTitle
    case body
    case filter
    case metadata
    case navigation
    case eyebrow

    var size: CGFloat {
        switch self {
        case .screenTitle: return 34
        case .albumTitle: return 15
        case .trackTitle: return 16
        case .body: return 14
        case .filter: return 13
        case .metadata: return 12
        case .navigation: return 11
        case .eyebrow: return 11
        }
    }

    var weight: Font.Weight {
        switch self {
        case .screenTitle: return .bold
        case .albumTitle: return .semibold
        case .trackTitle: return .medium
        case .body: return .regular
        case .filter: return .semibold
        case .metadata: return .regular
        case .navigation: return .semibold
        case .eyebrow: return .semibold
        }
    }

    fileprivate var interPostScriptName: String {
        switch weight {
        case .bold: return "Inter-Bold"
        case .semibold: return "Inter-SemiBold"
        default: return "Inter-Regular"
        }
    }
}

/// Resolves `VinylFont` tokens to the bundled Inter font family when present,
/// falling back to the system font otherwise. Both paths use fixed point
/// sizes with no Dynamic Type scaling of any kind.
enum VinylTypography {
    /// Whether the bundled Inter font was found and registered. When `false`,
    /// every `VinylFont` style renders with the system font instead.
    static let isInterAvailable: Bool = isFontAvailable("Inter-Regular")

    static func font(for style: VinylFont) -> Font {
        if isInterAvailable {
            // `fixedSize:` is required here — the two-argument `.custom(_:size:)`
            // auto-scales relative to `.body` on its own, which previously
            // doubled up with other scaling. `fixedSize:` never scales.
            return .custom(style.interPostScriptName, fixedSize: style.size)
        }
        return .system(size: style.size, weight: style.weight, design: .default)
    }
}

#if canImport(UIKit)
private func isFontAvailable(_ name: String) -> Bool {
    UIFont(name: name, size: 12) != nil
}
#elseif canImport(AppKit)
private func isFontAvailable(_ name: String) -> Bool {
    NSFont(name: name, size: 12) != nil
}
#else
private func isFontAvailable(_ name: String) -> Bool { false }
#endif

private struct VinylTypographyModifier: ViewModifier {
    let style: VinylFont

    func body(content: Content) -> some View {
        // Deliberately no `@ScaledMetric` and no relative text style: this
        // app's typography scale is fixed regardless of the device's Dynamic
        // Type setting. A prior version scaled these sizes, which looked
        // correct in Simulator/Previews (both default to the standard
        // Dynamic Type size) but rendered oversized on a physical device
        // with a larger-than-default text size preference, since any
        // scaling mechanism — even a bug-free one — inflates further from
        // whatever the device setting already is.
        content.font(VinylTypography.font(for: style))
    }
}

extension View {
    /// Applies a `VinylFont` typography token as a fixed-size font.
    func vinylTypography(_ style: VinylFont) -> some View {
        modifier(VinylTypographyModifier(style: style))
    }
}
