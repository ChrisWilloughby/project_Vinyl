import Foundation
import Observation
import AuthenticationServices
import os

#if os(iOS) || os(visionOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum SpotifyAuthError: LocalizedError {
    case invalidAuthorizationURL
    case missingCallbackURL
    case missingAuthorizationCode
    case missingCodeVerifier
    case authorizationDenied(String)
    case stateMismatch
    case tokenRequestFailed(Int)
    case notAuthorized

    var errorDescription: String? {
        switch self {
        case .invalidAuthorizationURL:
            return "Could not build the Spotify authorization URL."
        case .missingCallbackURL:
            return "No callback URL was returned from Spotify."
        case .missingAuthorizationCode:
            return "The Spotify callback did not include an authorization code."
        case .missingCodeVerifier:
            return "Missing PKCE code verifier for token exchange."
        case .authorizationDenied(let reason):
            return "Spotify authorization was denied: \(reason)"
        case .stateMismatch:
            return "The authorization response did not match the request that was sent. Please try connecting again."
        case .tokenRequestFailed(let statusCode):
            return "The request to Spotify's token endpoint failed with status \(statusCode)."
        case .notAuthorized:
            return "Not authorized with Spotify."
        }
    }
}

/// Centralized, observable application-level authentication state. This is
/// the single source of truth the whole app (root routing, the connect
/// screen, diagnostics) reads to know what to show.
enum VinylAuthState: Equatable {
    /// Session restoration from the Keychain hasn't run yet.
    case initializing
    /// No valid session: never authorized, signed out, or restoration
    /// determined the stored refresh token is no longer valid.
    case disconnected
    /// Either the interactive OAuth flow or a launch-time token refresh is
    /// in progress.
    case authenticating
    /// A valid (or just-refreshed) access token is available.
    case connected
    /// A recoverable failure occurred; the message is safe to show to the
    /// user. Stored credentials are preserved — see `restoreSession()`.
    case error(String)
}

/// Drives the OAuth 2.0 Authorization Code Flow with PKCE against Spotify's
/// accounts service, keeps the resulting tokens in the Keychain, and tracks
/// the app's overall connection state. This is the single authentication
/// manager and token store for the whole app — the main application shell
/// and the DEBUG diagnostics screen both read the same instance via
/// `@Environment`.
@MainActor
@Observable
final class SpotifyAuthManager: NSObject {
    private(set) var state: VinylAuthState = .initializing

    /// Preserved for existing call sites (diagnostics) that only care
    /// whether a session is currently usable, not the full state machine.
    var isAuthorized: Bool { state == .connected }

    private let tokenStore = SpotifyTokenStore()
    private var codeVerifier: String?
    private var pendingState: String?
    private var authSession: ASWebAuthenticationSession?

    /// Coalesces concurrent refresh attempts into a single in-flight
    /// request, so two callers racing on an expired token (e.g. a
    /// diagnostics call and a launch-time restoration) never fire two
    /// simultaneous refreshes against the same refresh token.
    private var refreshTask: Task<SpotifyTokens, Error>?

    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "SpotifyAuthManager")

    /// Runs once at launch: checks the Keychain, restores an existing
    /// session if the access token is still valid, refreshes it if expired,
    /// and otherwise leaves the app in a clean `.disconnected` state so the
    /// connect screen can prompt for interactive authentication. Safe to
    /// call more than once — only the first call (while still
    /// `.initializing`) does anything.
    func restoreSession() async {
        guard state == .initializing else { return }

        #if DEBUG
        let perfStart = PerfLog.begin()
        defer {
            logger.debug("Session restoration: \(PerfLog.elapsedMilliseconds(since: perfStart), format: .fixed(precision: 1), privacy: .public)ms (end state: \(String(describing: self.state), privacy: .public))")
        }
        // `SpotifyRateLimitCoordinator` persists its cooldown deadline to
        // UserDefaults, so it's already restored by the time this reads it
        // — this just confirms that at launch for diagnostics purposes.
        if let cooldownUntil = SpotifyRateLimitCoordinator.cooldownUntil {
            logger.debug("Restored active Spotify rate-limit cooldown until \(cooldownUntil, privacy: .public) — Spotify API requests remain blocked until then.")
        }
        #endif

        guard let tokens = tokenStore.load() else {
            state = .disconnected
            return
        }

        if !tokens.isExpired {
            state = .connected
            return
        }

        state = .authenticating
        do {
            _ = try await refresh(using: tokens.refreshToken)
            state = .connected
        } catch SpotifyAuthError.tokenRequestFailed(let status) where status == 400 || status == 401 {
            // The refresh token itself was rejected (revoked/expired) — an
            // expected terminal outcome, not a transient failure. Clear the
            // stale credentials and let the user reconnect.
            try? tokenStore.clear()
            state = .disconnected
        } catch {
            // Transient failure (network, server, decoding) — preserve the
            // stored credentials and let the user retry rather than forcing
            // a full re-authorization.
            state = .error(error.localizedDescription)
        }
    }

    func authorize() async throws {
        state = .authenticating
        do {
            let verifier = SpotifyPKCE.generateCodeVerifier()
            let challenge = SpotifyPKCE.codeChallenge(for: verifier)
            codeVerifier = verifier

            let authState = UUID().uuidString
            pendingState = authState

            guard var components = URLComponents(
                url: SpotifyConfiguration.authorizationEndpoint,
                resolvingAgainstBaseURL: false
            ) else {
                throw SpotifyAuthError.invalidAuthorizationURL
            }

            components.queryItems = [
                URLQueryItem(name: "client_id", value: SpotifyConfiguration.clientID),
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "redirect_uri", value: SpotifyConfiguration.redirectURI),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "code_challenge", value: challenge),
                URLQueryItem(name: "scope", value: SpotifyConfiguration.initialScopes.joined(separator: " ")),
                URLQueryItem(name: "state", value: authState),
            ]

            guard let authURL = components.url else {
                throw SpotifyAuthError.invalidAuthorizationURL
            }

            let callbackURL = try await presentAuthenticationSession(for: authURL)
            try await exchangeCodeForTokens(callbackURL: callbackURL)
            state = .connected
        } catch {
            state = .error(error.localizedDescription)
            throw error
        }
    }

    /// Returns a usable access token, refreshing first if the stored token is
    /// expired or if `forceRefresh` is set (used by the API client to recover
    /// from a 401 that the local expiration check didn't anticipate).
    func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        guard let tokens = tokenStore.load() else {
            throw SpotifyAuthError.notAuthorized
        }

        if !forceRefresh && !tokens.isExpired {
            return tokens.accessToken
        }

        let refreshed = try await refresh(using: tokens.refreshToken)
        return refreshed.accessToken
    }

    func signOut() {
        try? tokenStore.clear()
        // A different account signing in afterward must never inherit the
        // previous account's remembered ID (and thus its cached collection).
        SpotifyAccountIdentifierStore.clear()
        state = .disconnected
    }

    // MARK: - ASWebAuthenticationSession

    private func presentAuthenticationSession(for authURL: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: authURL,
                callbackURLScheme: SpotifyConfiguration.callbackURLScheme
            ) { callbackURL, error in
                if let callbackURL {
                    continuation.resume(returning: callbackURL)
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(throwing: SpotifyAuthError.missingCallbackURL)
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = true
            self.authSession = session
            session.start()
        }
    }

    // MARK: - Token exchange

    private func exchangeCodeForTokens(callbackURL: URL) async throws {
        let callbackComponents = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)

        let returnedState = callbackComponents?.queryItems?.first(where: { $0.name == "state" })?.value
        let expectedState = pendingState
        pendingState = nil
        guard returnedState != nil, returnedState == expectedState else {
            throw SpotifyAuthError.stateMismatch
        }

        if let code = callbackComponents?.queryItems?.first(where: { $0.name == "code" })?.value {
            guard let verifier = codeVerifier else {
                throw SpotifyAuthError.missingCodeVerifier
            }

            let tokens = try await requestTokens(parameters: [
                "grant_type": "authorization_code",
                "code": code,
                "redirect_uri": SpotifyConfiguration.redirectURI,
                "client_id": SpotifyConfiguration.clientID,
                "code_verifier": verifier,
            ])

            codeVerifier = nil
            try tokenStore.save(tokens)
            return
        }

        if let reason = callbackComponents?.queryItems?.first(where: { $0.name == "error" })?.value {
            throw SpotifyAuthError.authorizationDenied(reason)
        }

        throw SpotifyAuthError.missingAuthorizationCode
    }

    private func refresh(using refreshToken: String) async throws -> SpotifyTokens {
        if let refreshTask {
            return try await refreshTask.value
        }

        let task = Task<SpotifyTokens, Error> { [weak self] in
            guard let self else { throw SpotifyAuthError.notAuthorized }
            let tokens = try await self.requestTokens(
                parameters: [
                    "grant_type": "refresh_token",
                    "refresh_token": refreshToken,
                    "client_id": SpotifyConfiguration.clientID,
                ],
                fallbackRefreshToken: refreshToken
            )
            try self.tokenStore.save(tokens)
            return tokens
        }
        refreshTask = task

        defer { refreshTask = nil }
        return try await task.value
    }

    private func requestTokens(
        parameters: [String: String],
        fallbackRefreshToken: String? = nil
    ) async throws -> SpotifyTokens {
        var request = URLRequest(url: SpotifyConfiguration.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formURLEncode(parameters)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, (200..<300).contains(httpResponse.statusCode) else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw SpotifyAuthError.tokenRequestFailed(statusCode)
        }

        let tokenResponse = try JSONDecoder().decode(SpotifyTokenResponse.self, from: data)
        return SpotifyTokens(
            accessToken: tokenResponse.accessToken,
            refreshToken: tokenResponse.refreshToken ?? fallbackRefreshToken ?? "",
            expirationDate: Date().addingTimeInterval(TimeInterval(tokenResponse.expiresIn)),
            scope: tokenResponse.scope
        )
    }

    private static func formURLEncode(_ parameters: [String: String]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")

        let pairs = parameters.map { key, value -> String in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(encodedKey)=\(encodedValue)"
        }
        return pairs.joined(separator: "&").data(using: .utf8) ?? Data()
    }
}

extension SpotifyAuthManager: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(iOS) || os(visionOS)
        return UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first ?? ASPresentationAnchor()
        #elseif os(macOS)
        return NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? ASPresentationAnchor()
        #endif
    }
}

private struct SpotifyTokenResponse: Decodable {
    let accessToken: String
    let tokenType: String
    let scope: String
    let expiresIn: Int
    let refreshToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case scope
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
    }
}
