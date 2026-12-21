import SwiftUI

/// Disposable development screen for validating the Spotify integration
/// end-to-end before any production UI is built. Not part of the final app.
struct DiagnosticsView: View {
    @Environment(SpotifyAuthManager.self) private var authManager

    @State private var isRunning = false
    @State private var results: [DiagnosticResult] = []
    @State private var authErrorMessage: String?

    @State private var artistID = ""
    @State private var albumID = ""
    @State private var albumURI = ""
    @State private var selectedArtistName: String?
    @State private var selectedAlbumName: String?
    @State private var lastDevices: [SpotifyDevice] = []

    private var service: SpotifyService {
        SpotifyService(client: SpotifyAPIClient(authManager: authManager))
    }

    var body: some View {
        NavigationStack {
            Form {
                authenticationSection
                if authManager.isAuthorized {
                    inputsSection
                    testsSection
                }
                if !results.isEmpty {
                    resultsSection
                }
            }
            .navigationTitle("Spotify Diagnostics")
            .disabled(isRunning)
        }
    }

    private var authenticationSection: some View {
        Section("Authentication") {
            HStack {
                Text("Status")
                Spacer()
                Text(authManager.isAuthorized ? "Connected" : "Not connected")
                    .foregroundStyle(authManager.isAuthorized ? .green : .secondary)
            }

            if let authErrorMessage {
                Text(authErrorMessage)
                    .foregroundStyle(.red)
                    .font(.footnote)
            }

            Button("Connect to Spotify") { connect() }
                .disabled(authManager.isAuthorized)

            Button("Sign Out", role: .destructive) {
                authManager.signOut()
                results.removeAll()
                artistID = ""
                albumID = ""
                albumURI = ""
                selectedArtistName = nil
                selectedAlbumName = nil
                lastDevices = []
            }
            .disabled(!authManager.isAuthorized)
        }
    }

    private var inputsSection: some View {
        Section("Test Inputs") {
            TextField("Artist ID", text: $artistID)
            if let selectedArtistName {
                Text("Selected artist: \(selectedArtistName) (\(artistID))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            TextField("Album ID", text: $albumID)
            TextField("Album URI (spotify:album:...)", text: $albumURI)
            if let selectedAlbumName {
                Text("Selected album: \(selectedAlbumName) (\(albumID))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var testsSection: some View {
        Section("API Tests") {
            Button("Get My Profile") {
                run(title: "User Profile") {
                    try await service.fetchCurrentUserProfile().summary
                }
            }

            Button("Get Followed Artists") {
                run(title: "Followed Artists") {
                    let artists = try await service.fetchFollowedArtists()
                    if let first = artists.first {
                        artistID = first.id
                        selectedArtistName = first.name
                    }
                    return artists.summary
                }
            }

            Button("Get Artist Albums") {
                run(title: "Artist Albums") {
                    let albums = try await service.fetchArtistAlbums(artistID: artistID)
                    if let first = albums.first {
                        albumID = first.id
                        albumURI = first.uri
                        selectedAlbumName = first.name
                    }
                    return albums.summary
                }
            }
            .disabled(artistID.isEmpty)

            Button("Get Album Details") {
                run(title: "Album Details") {
                    try await service.fetchAlbumDetail(albumID: albumID).summary
                }
            }
            .disabled(albumID.isEmpty)

            Button("Get Playback Devices") {
                run(title: "Playback Devices") {
                    let devices = try await service.fetchAvailableDevices()
                    lastDevices = devices
                    return devices.summary
                }
            }

            Button("Start Album Playback") {
                run(title: "Start Playback") {
                    let activeDeviceID = lastDevices.first(where: { $0.isActive })?.id
                    try await service.startAlbumPlayback(albumURI: albumURI, deviceID: activeDeviceID)
                    return "Playback command sent."
                }
            }
            .disabled(albumURI.isEmpty)

            Button("Get Current Playback State") {
                run(title: "Playback State") {
                    guard let state = try await service.fetchCurrentPlaybackState() else {
                        return "Nothing is currently playing."
                    }
                    return state.summary
                }
            }

            // Phase 04B.2b.2: independent pause/resume diagnostics — go
            // straight through `service` (the same Web API client/rate-limit
            // coordinator every other test on this screen already uses),
            // bypassing `PlaybackManager.canUseControls` entirely and never
            // touching App Remote, so a physical-device tester can pause or
            // resume even when the production controls are reporting
            // unavailable or unresponsive.
            Button("Pause Playback (Web API)") {
                run(title: "Pause (Web API)") {
                    // `service` builds a fresh client on every access — captured
                    // once so the status read below reflects this call, not a
                    // brand new, never-used client instance.
                    let currentService = service
                    let activeDeviceID = lastDevices.first(where: { $0.isActive })?.id
                    try await currentService.pausePlayback(deviceID: activeDeviceID)
                    return "Pause command sent — HTTP status: \(currentService.lastHTTPStatusCode.map(String.init) ?? "unknown")."
                }
            }

            Button("Resume Playback (Web API)") {
                run(title: "Resume (Web API)") {
                    let currentService = service
                    let activeDeviceID = lastDevices.first(where: { $0.isActive })?.id
                    try await currentService.resumePlayback(deviceID: activeDeviceID)
                    return "Resume command sent — HTTP status: \(currentService.lastHTTPStatusCode.map(String.init) ?? "unknown")."
                }
            }
        }
    }

    private var resultsSection: some View {
        Section("Results") {
            ForEach(results) { result in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Image(systemName: result.isSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(result.isSuccess ? .green : .red)
                        Text(result.title).bold()
                    }
                    Text(result.summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func connect() {
        authErrorMessage = nil
        isRunning = true
        Task {
            defer { isRunning = false }
            do {
                try await authManager.authorize()
            } catch {
                authErrorMessage = error.localizedDescription
            }
        }
    }

    private func run(title: String, _ operation: @escaping () async throws -> String) {
        isRunning = true
        Task {
            defer { isRunning = false }
            do {
                let summary = try await operation()
                results.insert(DiagnosticResult(title: title, isSuccess: true, summary: summary), at: 0)
            } catch {
                results.insert(DiagnosticResult(title: title, isSuccess: false, summary: error.localizedDescription), at: 0)
            }
        }
    }
}

private struct DiagnosticResult: Identifiable {
    let id = UUID()
    let title: String
    let isSuccess: Bool
    let summary: String
}

// MARK: - Human-readable summaries (diagnostics-only formatting)

private extension SpotifyUserProfile {
    var summary: String {
        "\(displayName ?? id) · \(product ?? "unknown plan") · \(country ?? "—")"
    }
}

private extension [SpotifyArtist] {
    var summary: String {
        isEmpty ? "No followed artists found." : map(\.name).joined(separator: ", ")
    }
}

private extension [SpotifyAlbum] {
    var summary: String {
        isEmpty ? "No albums found." : map { "\($0.name) (\($0.releaseDate ?? "—"))" }.joined(separator: "; ")
    }
}

private extension SpotifyAlbumDetail {
    var summary: String {
        let trackList = tracks.items.map { "\($0.trackNumber). \($0.name)" }.joined(separator: ", ")
        return "\(name) — \(tracks.items.count) tracks: \(trackList)"
    }
}

private extension [SpotifyDevice] {
    var summary: String {
        isEmpty
            ? "No available devices."
            : map { "\($0.name) (\($0.type))\($0.isActive ? " – active" : "")" }.joined(separator: ", ")
    }
}

private extension SpotifyPlaybackState {
    var summary: String {
        "\(isPlaying ? "Playing" : "Paused"): \(item?.name ?? "unknown item")"
    }
}

#Preview {
    DiagnosticsView()
        .environment(SpotifyAuthManager())
}
