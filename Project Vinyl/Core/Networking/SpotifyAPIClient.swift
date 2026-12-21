import Foundation
import os

/// Errors surfaced by `SpotifyAPIClient`, designed to be readable directly in
/// a diagnostics UI rather than requiring log inspection.
enum SpotifyAPIError: LocalizedError {
    case notAuthorized
    case invalidResponse
    case transportError(underlying: Error)
    case decodingFailed(underlying: Error)
    case restricted(status: Int, url: String, reason: String?, message: String?)
    /// Spotify returned `NO_ACTIVE_DEVICE`: the account has no Spotify
    /// Connect device currently active, so a playback command has nowhere
    /// to go. Recoverable by the user opening Spotify somewhere and
    /// starting playback there first.
    case noActiveDevice
    /// Spotify is actively rate-limiting this app (an HTTP 429 was just
    /// received, or one was received recently enough that
    /// `SpotifyRateLimitCoordinator` is still within its cooldown).
    /// `cooldownUntil` is the absolute deadline, so UI built on this case
    /// can recompute a live countdown rather than a snapshot string.
    case rateLimitCooldown(cooldownUntil: Date)
    case httpError(status: Int, url: String, message: String?)

    var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return "Not authorized with Spotify."
        case .invalidResponse:
            return "Received an invalid response from Spotify."
        case .transportError(let underlying):
            return "Network error: \(underlying.localizedDescription)"
        case .decodingFailed:
            return "Received an unexpected response shape from Spotify."
        case .restricted(let status, let url, let reason, let message):
            let base: String
            if reason == "PREMIUM_REQUIRED" {
                base = "This action requires Spotify Premium."
            } else {
                base = "Spotify restricted this request\(reason.map { " [\($0)]" } ?? "")\(message.map { ": \($0)" } ?? "")."
            }
            return "\(base)\nHTTP \(status) · \(url)"
        case .noActiveDevice:
            return "No active Spotify device was found."
        case .rateLimitCooldown:
            // Deliberately generic — call sites that need the countdown for
            // display (e.g. `CollectionLoadState.rateLimited`) read
            // `cooldownUntil` directly rather than this string.
            return "Spotify is temporarily limiting requests. Please try again later."
        case .httpError(let status, let url, let message):
            return "Spotify API error\(message.map { ": \($0)" } ?? "").\nHTTP \(status) · \(url)"
        }
    }
}

/// Strips any query item that could carry a credential before a URL is shown
/// in diagnostic output. None of this client's own requests put tokens in the
/// URL (the bearer token is header-only), but this guards future endpoints too.
private func sanitizedURLString(_ url: URL) -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
        return url.absoluteString
    }
    let sensitiveKeys: Set<String> = ["access_token", "refresh_token", "token", "client_secret", "authorization"]
    components.queryItems = components.queryItems?.map { item in
        sensitiveKeys.contains(item.name.lowercased()) ? URLQueryItem(name: item.name, value: "REDACTED") : item
    }
    return components.url?.absoluteString ?? url.absoluteString
}

private struct SpotifyErrorEnvelope: Decodable {
    struct ErrorBody: Decodable {
        let status: Int
        let message: String
        let reason: String?
    }
    let error: ErrorBody
}

/// Thin, reusable authenticated client for the Spotify Web API. Handles
/// bearer-token attachment, a single refresh-and-retry on 401, decoding, and
/// surfacing rate-limit/restriction conditions as typed errors.
@MainActor
final class SpotifyAPIClient {
    private let authManager: SpotifyAuthManager
    private let session: URLSession
    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "SpotifyAPIClient")

    /// Counts every HTTP request actually sent (including an internal 401
    /// retry). DEBUG-only verification tooling elsewhere (e.g. collection
    /// sync logging) reads this; it has no effect on behavior.
    private(set) var requestCount = 0

    /// The HTTP status code of the most recently completed request —
    /// diagnostic visibility only (e.g. pause/resume control logging), so a
    /// DEBUG log can report "HTTP response status" without this client's
    /// `put`/`post`/`get` call sites needing to return it themselves. Never
    /// read by any routing/retry decision — those already act on the typed
    /// `SpotifyAPIError` thrown below.
    private(set) var lastHTTPStatusCode: Int?

    init(authManager: SpotifyAuthManager, session: URLSession = .shared) {
        self.authManager = authManager
        self.session = session
    }

    func get<T: Decodable>(_ path: String, queryItems: [URLQueryItem] = []) async throws -> T {
        let url = try resolveURL(path: path, queryItems: queryItems)
        guard let data = try await send(method: "GET", url: url, body: nil) else {
            throw SpotifyAPIError.invalidResponse
        }
        return try decode(data)
    }

    /// Follows a paging object's `next` link directly, since Spotify returns it as a
    /// complete absolute URL (already including the original query parameters).
    func get<T: Decodable>(absoluteURL: URL) async throws -> T {
        guard let data = try await send(method: "GET", url: absoluteURL, body: nil) else {
            throw SpotifyAPIError.invalidResponse
        }
        return try decode(data)
    }

    /// For endpoints that may legitimately return 204 No Content (e.g. no active playback).
    func getOptional<T: Decodable>(_ path: String, queryItems: [URLQueryItem] = []) async throws -> T? {
        let url = try resolveURL(path: path, queryItems: queryItems)
        guard let data = try await send(method: "GET", url: url, body: nil) else {
            return nil
        }
        return try decode(data)
    }

    func put(_ path: String, queryItems: [URLQueryItem] = [], jsonBody: [String: Any] = [:]) async throws {
        let bodyData = jsonBody.isEmpty ? nil : try? JSONSerialization.data(withJSONObject: jsonBody)
        let url = try resolveURL(path: path, queryItems: queryItems)
        _ = try await send(method: "PUT", url: url, body: bodyData)
    }

    /// Spotify's skip-to-previous/next endpoints are `POST`s with no body
    /// (unlike `/me/player/play`'s `PUT`) — added for those, alongside the
    /// existing `get`/`put`.
    func post(_ path: String, queryItems: [URLQueryItem] = []) async throws {
        let url = try resolveURL(path: path, queryItems: queryItems)
        _ = try await send(method: "POST", url: url, body: nil)
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw SpotifyAPIError.decodingFailed(underlying: error)
        }
    }

    private func resolveURL(path: String, queryItems: [URLQueryItem]) throws -> URL {
        guard var components = URLComponents(
            url: SpotifyConfiguration.apiBaseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        ) else {
            throw SpotifyAPIError.invalidResponse
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw SpotifyAPIError.invalidResponse
        }
        return url
    }

    private func send(
        method: String,
        url: URL,
        body: Data?,
        isRetry: Bool = false
    ) async throws -> Data? {
        // Centralized gate: every request this client sends (including the
        // internal 401 retry) passes through here, so an active cooldown
        // blocks all of them before any network I/O or token refresh —
        // never just the request that happened to trigger the 429.
        if let cooldownUntil = SpotifyRateLimitCoordinator.cooldownUntil {
            #if DEBUG
            logger.debug("Prevented Spotify API request during rate-limit cooldown (active until \(cooldownUntil, privacy: .public)): \(sanitizedURLString(url), privacy: .public)")
            #endif
            throw SpotifyAPIError.rateLimitCooldown(cooldownUntil: cooldownUntil)
        }

        requestCount += 1
        let accessToken: String
        do {
            accessToken = try await authManager.validAccessToken(forceRefresh: isRetry)
        } catch {
            throw SpotifyAPIError.notAuthorized
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw SpotifyAPIError.transportError(underlying: error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SpotifyAPIError.invalidResponse
        }
        lastHTTPStatusCode = httpResponse.statusCode

        switch httpResponse.statusCode {
        case 200..<300:
            return httpResponse.statusCode == 204 ? nil : data
        case 401:
            if !isRetry {
                return try await send(method: method, url: url, body: body, isRetry: true)
            }
            throw SpotifyAPIError.notAuthorized
        case 403:
            let envelope = try? JSONDecoder().decode(SpotifyErrorEnvelope.self, from: data)
            throw SpotifyAPIError.restricted(
                status: httpResponse.statusCode,
                url: sanitizedURLString(url),
                reason: envelope?.error.reason,
                message: envelope?.error.message
            )
        case 404:
            let envelope = try? JSONDecoder().decode(SpotifyErrorEnvelope.self, from: data)
            if envelope?.error.reason == "NO_ACTIVE_DEVICE" {
                throw SpotifyAPIError.noActiveDevice
            }
            throw SpotifyAPIError.httpError(
                status: httpResponse.statusCode,
                url: sanitizedURLString(url),
                message: envelope?.error.message
            )
        case 429:
            let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init) ?? 60
            let cooldownUntil = SpotifyRateLimitCoordinator.recordRateLimit(retryAfterSeconds: retryAfter)
            #if DEBUG
            logger.debug("Spotify returned HTTP 429 (Retry-After: \(retryAfter, privacy: .public)s) for \(sanitizedURLString(url), privacy: .public) — cooldown now active until \(cooldownUntil, privacy: .public).")
            #endif
            throw SpotifyAPIError.rateLimitCooldown(cooldownUntil: cooldownUntil)
        default:
            let envelope = try? JSONDecoder().decode(SpotifyErrorEnvelope.self, from: data)
            throw SpotifyAPIError.httpError(
                status: httpResponse.statusCode,
                url: sanitizedURLString(url),
                message: envelope?.error.message
            )
        }
    }
}
