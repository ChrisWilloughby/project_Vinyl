import Foundation
import Observation
import AuthenticationServices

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

/// Drives the OAuth 2.0 Authorization Code Flow with PKCE against Spotify's
/// accounts service, and keeps the resulting tokens in the Keychain.
@MainActor
@Observable
final class SpotifyAuthManager: NSObject {
    private(set) var isAuthorized: Bool

    private let tokenStore = SpotifyTokenStore()
    private var codeVerifier: String?
    private var pendingState: String?
    private var authSession: ASWebAuthenticationSession?

    override init() {
        isAuthorized = tokenStore.load() != nil
        super.init()
    }

    func authorize() async throws {
        let verifier = SpotifyPKCE.generateCodeVerifier()
        let challenge = SpotifyPKCE.codeChallenge(for: verifier)
        codeVerifier = verifier

        let state = UUID().uuidString
        pendingState = state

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
            URLQueryItem(name: "state", value: state),
        ]

        guard let authURL = components.url else {
            throw SpotifyAuthError.invalidAuthorizationURL
        }

        let callbackURL = try await presentAuthenticationSession(for: authURL)
        try await exchangeCodeForTokens(callbackURL: callbackURL)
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
        isAuthorized = false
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
            isAuthorized = true
            return
        }

        if let reason = callbackComponents?.queryItems?.first(where: { $0.name == "error" })?.value {
            throw SpotifyAuthError.authorizationDenied(reason)
        }

        throw SpotifyAuthError.missingAuthorizationCode
    }

    private func refresh(using refreshToken: String) async throws -> SpotifyTokens {
        let tokens = try await requestTokens(
            parameters: [
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
                "client_id": SpotifyConfiguration.clientID,
            ],
            fallbackRefreshToken: refreshToken
        )
        try tokenStore.save(tokens)
        return tokens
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
