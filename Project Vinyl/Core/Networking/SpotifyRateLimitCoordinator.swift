import Foundation
import os

/// Centralized, persisted tracker for Spotify's HTTP 429 rate limiting.
///
/// Persisting the cooldown deadline (rather than just an in-memory flag)
/// means a cooldown recorded before the app was terminated is still
/// honored the next time it launches: `SpotifyAPIClient` consults
/// `cooldownUntil` before sending any request, so a relaunch can never
/// "reset" an active cooldown into a fresh burst of requests.
enum SpotifyRateLimitCoordinator {
    private static let cooldownUntilKey = "com.projectvinyl.app.spotify.rateLimitCooldownUntil"
    private static let logger = Logger(subsystem: "com.projectvinyl.app", category: "SpotifyRateLimit")

    /// The active cooldown deadline, or `nil` when no cooldown has ever
    /// been recorded or a previously recorded one has already passed.
    /// Self-healing: reading this after the deadline has passed clears the
    /// stored timestamp so it doesn't linger in `UserDefaults` forever.
    static var cooldownUntil: Date? {
        let timestamp = UserDefaults.standard.double(forKey: cooldownUntilKey)
        guard timestamp > 0 else { return nil }
        let date = Date(timeIntervalSince1970: timestamp)
        guard date > .now else {
            UserDefaults.standard.removeObject(forKey: cooldownUntilKey)
            #if DEBUG
            logger.debug("Rate-limit cooldown expired — Spotify requests resumed.")
            #endif
            return nil
        }
        return date
    }

    /// Records a new cooldown deadline from a 429 response's `Retry-After`
    /// value and returns it. Overwrites any existing cooldown — Spotify's
    /// own `Retry-After` is always the authoritative deadline.
    @discardableResult
    static func recordRateLimit(retryAfterSeconds: Int) -> Date {
        let seconds = max(retryAfterSeconds, 1)
        let until = Date().addingTimeInterval(TimeInterval(seconds))
        UserDefaults.standard.set(until.timeIntervalSince1970, forKey: cooldownUntilKey)
        #if DEBUG
        logger.debug("Spotify rate limit detected — cooldown active until \(until, privacy: .public) (\(seconds, privacy: .public)s).")
        #endif
        return until
    }

    #if DEBUG
    /// Test-only hook for verification: lets synthetic-429 tests force or
    /// clear a cooldown without a live network response.
    static func debugSetCooldown(until date: Date?) {
        if let date {
            UserDefaults.standard.set(date.timeIntervalSince1970, forKey: cooldownUntilKey)
        } else {
            UserDefaults.standard.removeObject(forKey: cooldownUntilKey)
        }
    }
    #endif
}
