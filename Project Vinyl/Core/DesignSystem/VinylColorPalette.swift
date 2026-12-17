import SwiftUI

/// Core color tokens for Project Vinyl's dark, editorial visual language.
enum VinylColor {
    static let background = Color(vinylHex: 0x0B1220)
    static let surface = Color(vinylHex: 0x060C16)
    static let primaryText = Color(vinylHex: 0xF4F7FC)
    static let secondaryText = Color(vinylHex: 0xB8C8DC)
    static let accent = Color(vinylHex: 0xB6CADC)

    /// Elevated-panel surface, slightly translucent over the background.
    static let surfaceOverlay = surface.opacity(0.89)

    /// Faint accent-tinted border for low-emphasis separation (cards, chips, panels).
    static let subtleBorder = accent.opacity(0.32)

    /// Near-black charcoal used for the Album Sleeve's reverse side —
    /// deliberately independent of `surface` (and of any Spotify artwork)
    /// so that panel can never be mistaken for a treatment of the
    /// artwork itself.
    static let reverseSleeveSurface = Color(vinylHex: 0x141414)
}

private extension Color {
    init(vinylHex hex: UInt32) {
        let red = Double((hex >> 16) & 0xFF) / 255
        let green = Double((hex >> 8) & 0xFF) / 255
        let blue = Double(hex & 0xFF) / 255
        self.init(red: red, green: green, blue: blue)
    }
}
