import Foundation

/// Caches the authenticated Spotify account's user ID locally (`UserDefaults`
/// — not a credential, just an opaque identifier) so collection cache
/// lookups can scope to an account without a `/me` network request on every
/// launch. Cleared on sign-out so a different account signing in afterward
/// can never inherit the previous account's remembered ID.
enum SpotifyAccountIdentifierStore {
    private static let key = "com.projectvinyl.app.spotify.accountID"

    static var cachedAccountID: String? {
        get { UserDefaults.standard.string(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}
