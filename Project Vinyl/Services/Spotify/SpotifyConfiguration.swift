import Foundation

/// Centralized configuration for the Spotify Web API integration.
///
/// Client ID and redirect URI are registered in the Spotify Developer Dashboard
/// against the `com.projectvinyl.app://callback` redirect URI. The matching
/// `CFBundleURLTypes` entry for `com.projectvinyl.app` is configured in Info.plist
/// so ASWebAuthenticationSession can receive the callback.
/// No client secret is used or stored — this app authenticates with PKCE only.
enum SpotifyConfiguration {
    static let clientID = "cc65746fe1de4d6abc3eadc8118507b5"
    static let redirectURI = "com.projectvinyl.app://callback"
    static let callbackURLScheme = "com.projectvinyl.app"

    static let authorizationEndpoint = URL(string: "https://accounts.spotify.com/authorize")!
    static let tokenEndpoint = URL(string: "https://accounts.spotify.com/api/token")!
    static let apiBaseURL = URL(string: "https://api.spotify.com/v1")!

    /// Initial authorization scopes requested at login.
    static let initialScopes = [
        "user-read-private",
        "user-follow-read",
        "user-read-playback-state",
        "user-modify-playback-state",
        "user-read-currently-playing",
    ]
}
