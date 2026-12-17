import SwiftUI

/// Friendly, countdown-aware notice shown in place of raw HTTP/network
/// error text whenever Spotify is actively rate-limiting this app (HTTP
/// 429). `TimelineView` recomputes the remaining-time text and the Retry
/// button's enabled state on a fixed schedule, so the button re-enables
/// itself the moment the cooldown passes without the user needing to
/// manually refresh anything.
struct VinylRateLimitNotice: View {
    let cooldownUntil: Date
    let retryAction: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let remaining = cooldownUntil.timeIntervalSince(context.date)
            let isCoolingDown = remaining > 0

            VStack(alignment: .leading, spacing: VinylSpacing.md) {
                Text("Temporarily unavailable")
                    .vinylTypography(.filter)
                    .foregroundStyle(VinylColor.primaryText)

                Text("Spotify is temporarily limiting requests.")
                    .vinylTypography(.body)
                    .foregroundStyle(VinylColor.secondaryText)

                if isCoolingDown {
                    Text("Try again in approximately \(Self.humanReadable(remaining)).")
                        .vinylTypography(.metadata)
                        .foregroundStyle(VinylColor.secondaryText)
                }

                Button("Retry", action: retryAction)
                    .buttonStyle(.plain)
                    .vinylTypography(.filter)
                    .foregroundStyle(isCoolingDown ? VinylColor.secondaryText : VinylColor.accent)
                    .frame(minHeight: VinylMetrics.minimumInteractiveTarget)
                    .disabled(isCoolingDown)
            }
        }
    }

    /// Rounds up to the nearest minute (never shows "0 minutes" for a
    /// cooldown that's about to expire) and switches to an "Xh Ym" format
    /// past one hour.
    private static func humanReadable(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(1, Int((seconds / 60).rounded(.up)))
        guard totalMinutes >= 60 else {
            return totalMinutes == 1 ? "1 minute" : "\(totalMinutes) minutes"
        }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        guard minutes > 0 else {
            return hours == 1 ? "1 hour" : "\(hours) hours"
        }
        return "\(hours)h \(minutes)m"
    }
}

#Preview("Minutes remaining") {
    VinylRateLimitNotice(cooldownUntil: Date().addingTimeInterval(8 * 60)) {}
        .padding(VinylSpacing.xxl)
        .background(VinylColor.background)
}

#Preview("Hours remaining") {
    VinylRateLimitNotice(cooldownUntil: Date().addingTimeInterval(2906)) {}
        .padding(VinylSpacing.xxl)
        .background(VinylColor.background)
}
