import Foundation

/// Errors surfaced by `SpotifyAPIClient`, designed to be readable directly in
/// a diagnostics UI rather than requiring log inspection.
enum SpotifyAPIError: LocalizedError {
    case notAuthorized
    case invalidResponse
    case transportError(underlying: Error)
    case decodingFailed(underlying: Error)
    case restricted(status: Int, reason: String?, message: String?)
    case rateLimited(retryAfterSeconds: Int?)
    case httpError(status: Int, message: String?)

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
        case .restricted(let status, let reason, let message):
            if reason == "PREMIUM_REQUIRED" {
                return "This action requires Spotify Premium."
            }
            return "Spotify restricted this request (\(status))\(reason.map { " [\($0)]" } ?? "")\(message.map { ": \($0)" } ?? "")."
        case .rateLimited(let retryAfterSeconds):
            if let retryAfterSeconds {
                return "Rate limited by Spotify. Retry after \(retryAfterSeconds)s."
            }
            return "Rate limited by Spotify. Please retry shortly."
        case .httpError(let status, let message):
            return "Spotify API error (\(status))\(message.map { ": \($0)" } ?? "")."
        }
    }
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

    init(authManager: SpotifyAuthManager, session: URLSession = .shared) {
        self.authManager = authManager
        self.session = session
    }

    func get<T: Decodable>(_ path: String, queryItems: [URLQueryItem] = []) async throws -> T {
        guard let data = try await send(method: "GET", path: path, queryItems: queryItems, body: nil) else {
            throw SpotifyAPIError.invalidResponse
        }
        return try decode(data)
    }

    /// For endpoints that may legitimately return 204 No Content (e.g. no active playback).
    func getOptional<T: Decodable>(_ path: String, queryItems: [URLQueryItem] = []) async throws -> T? {
        guard let data = try await send(method: "GET", path: path, queryItems: queryItems, body: nil) else {
            return nil
        }
        return try decode(data)
    }

    func put(_ path: String, queryItems: [URLQueryItem] = [], jsonBody: [String: Any] = [:]) async throws {
        let bodyData = jsonBody.isEmpty ? nil : try? JSONSerialization.data(withJSONObject: jsonBody)
        _ = try await send(method: "PUT", path: path, queryItems: queryItems, body: bodyData)
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw SpotifyAPIError.decodingFailed(underlying: error)
        }
    }

    private func send(
        method: String,
        path: String,
        queryItems: [URLQueryItem],
        body: Data?,
        isRetry: Bool = false
    ) async throws -> Data? {
        let accessToken: String
        do {
            accessToken = try await authManager.validAccessToken(forceRefresh: isRetry)
        } catch {
            throw SpotifyAPIError.notAuthorized
        }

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

        switch httpResponse.statusCode {
        case 200..<300:
            return httpResponse.statusCode == 204 ? nil : data
        case 401:
            if !isRetry {
                return try await send(method: method, path: path, queryItems: queryItems, body: body, isRetry: true)
            }
            throw SpotifyAPIError.notAuthorized
        case 403:
            let envelope = try? JSONDecoder().decode(SpotifyErrorEnvelope.self, from: data)
            throw SpotifyAPIError.restricted(
                status: httpResponse.statusCode,
                reason: envelope?.error.reason,
                message: envelope?.error.message
            )
        case 429:
            let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
            throw SpotifyAPIError.rateLimited(retryAfterSeconds: retryAfter)
        default:
            let envelope = try? JSONDecoder().decode(SpotifyErrorEnvelope.self, from: data)
            throw SpotifyAPIError.httpError(status: httpResponse.statusCode, message: envelope?.error.message)
        }
    }
}
