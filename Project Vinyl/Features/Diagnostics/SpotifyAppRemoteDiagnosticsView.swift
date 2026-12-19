#if DEBUG && canImport(SpotifyiOS)
import SwiftUI
import SwiftData

/// DEBUG-only diagnostic screen for the Spotify App Remote SDK, reached via
/// the developer menu. Uses the exact same shared `SpotifyAppRemoteManager`
/// instance as production playback (`PlaybackManager`) — one connection,
/// one source of truth — so this screen doubles as a live view into the
/// production transport's state, separate from `DiagnosticsView`'s existing
/// Web API tests. See `docs/spotify-app-remote-feasibility.md` for the
/// original investigation.
///
/// Phase 04B.1g adds three independent, isolated transport tests (direct
/// App Remote play, silent-reconnect-only, and Web API play) alongside the
/// original full-activation test — each exercises exactly one path with no
/// fallback to another, so a physical-device tester can tell precisely
/// which transport is or isn't working without ever triggering a visible
/// Spotify handoff by accident.
struct SpotifyAppRemoteDiagnosticsView: View {
    @Environment(SpotifyAppRemoteManager.self) private var appRemoteManager
    @Environment(SpotifyAuthManager.self) private var authManager
    @Query(sort: \CachedAlbum.title) private var cachedAlbums: [CachedAlbum]

    @State private var albumURI = ""
    @State private var selectedAlbum: CachedAlbum?

    @State private var isRunningDirectPlay = false
    @State private var directPlayResultText: String?

    @State private var isRunningSilentReconnect = false
    @State private var silentReconnectResultText: String?

    @State private var isRunningWebAPIPlay = false
    @State private var webAPIResultText: String?

    private var webAPIService: SpotifyService {
        SpotifyService(client: SpotifyAPIClient(authManager: authManager))
    }

    var body: some View {
        Form {
            statusSection
            albumInputSection
            independentTransportSection
            fullActivationSection
            playbackSection
        }
        .navigationTitle("App Remote Diagnostics")
    }

    // MARK: - Status

    private var statusSection: some View {
        Section("Status") {
            HStack {
                Text("Spotify Installed")
                Spacer()
                Text(appRemoteManager.isSpotifyInstalled ? "Yes" : "No")
                    .foregroundStyle(appRemoteManager.isSpotifyInstalled ? .green : .red)
            }

            HStack {
                Text("Connection")
                Spacer()
                Text(connectionStatusText)
                    .foregroundStyle(connectionStatusColor)
            }

            HStack {
                Text("Access Token")
                Spacer()
                // Presence only — the diagnostic screen never displays the
                // token's value.
                Text(appRemoteManager.hasAccessToken ? "Present" : "None")
                    .foregroundStyle(appRemoteManager.hasAccessToken ? .green : .secondary)
            }

            LabeledContent("Last Event", value: appRemoteManager.lastConnectionEvent ?? "—")
                .font(.footnote)

            if let errorMessage = connectionErrorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private var connectionStatusText: String {
        switch appRemoteManager.connectionStatus {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .failed: return "Failed"
        }
    }

    private var connectionStatusColor: Color {
        switch appRemoteManager.connectionStatus {
        case .connected: return .green
        case .connecting: return .orange
        case .disconnected: return .secondary
        case .failed: return .red
        }
    }

    private var connectionErrorMessage: String? {
        if case .failed(let message) = appRemoteManager.connectionStatus {
            return message
        }
        return nil
    }

    // MARK: - Album input

    private var albumInputSection: some View {
        Section("Album URI") {
            if !cachedAlbums.isEmpty {
                Picker("From Collection", selection: $selectedAlbum) {
                    Text("None").tag(CachedAlbum?.none)
                    ForEach(cachedAlbums) { album in
                        Text("\(album.title) — \(album.artistNames.first ?? "Unknown Artist")")
                            .tag(CachedAlbum?.some(album))
                    }
                }
                .onChange(of: selectedAlbum) { _, newValue in
                    if let newValue {
                        albumURI = newValue.albumURI
                    }
                }
            }

            TextField("spotify:album:...", text: $albumURI)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
        }
    }

    // MARK: - Independent transport tests (Phase 04B.1g)

    /// Each action here exercises exactly one transport path with no
    /// fallback — none of them may open Spotify on their own.
    private var independentTransportSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Button("App Remote: Direct Play (No Fallback)") {
                    runDirectPlay()
                }
                .disabled(albumURI.isEmpty || isRunningDirectPlay || appRemoteManager.isActivating)
                if let directPlayResultText {
                    Text(directPlayResultText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Button("App Remote: Silent Reconnect Only") {
                    runSilentReconnect()
                }
                .disabled(isRunningSilentReconnect)
                if let silentReconnectResultText {
                    Text(silentReconnectResultText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Button("Web API: Play on Active Device") {
                    runWebAPIPlay()
                }
                .disabled(albumURI.isEmpty || isRunningWebAPIPlay)
                if let webAPIResultText {
                    Text(webAPIResultText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Independent Transport Tests")
        } footer: {
            Text("Each test exercises exactly one path and never falls back to another — none of these can open Spotify on their own.")
        }
    }

    private func runDirectPlay() {
        isRunningDirectPlay = true
        directPlayResultText = nil
        Task {
            let result = await appRemoteManager.diagnosticDirectPlay(uri: albumURI)
            directPlayResultText = describe(result)
            isRunningDirectPlay = false
        }
    }

    private func runSilentReconnect() {
        isRunningSilentReconnect = true
        silentReconnectResultText = nil
        Task {
            let (connected, elapsedMilliseconds) = await appRemoteManager.diagnosticSilentReconnect()
            silentReconnectResultText = "\(connected ? "Connected" : "Not connected") in \(String(format: "%.0f", elapsedMilliseconds))ms"
            isRunningSilentReconnect = false
        }
    }

    private func runWebAPIPlay() {
        isRunningWebAPIPlay = true
        webAPIResultText = nil
        Task {
            do {
                try await webAPIService.startAlbumPlayback(albumURI: albumURI)
                webAPIResultText = "Play command sent to the active device."
            } catch {
                webAPIResultText = "Failed: \(error.localizedDescription)"
            }
            isRunningWebAPIPlay = false
        }
    }

    private func describe(_ result: SpotifyAppRemoteActivationResult) -> String {
        switch result {
        case .confirmed(let snapshot):
            return "Confirmed: \(snapshot.trackName)"
        case .spotifyNotInstalled:
            return "Spotify isn't installed."
        case .authorizationFailed(let message):
            return "Authorization failed: \(message)"
        case .connectionUnavailable(let message):
            return "Connection unavailable: \(message)"
        case .activationFailed(let message):
            return "Activation failed: \(message)"
        case .confirmationPending:
            return "Still waiting for confirmation (timed out, but still tracked)."
        case .alreadyInFlight:
            return "Already running — ignored."
        }
    }

    // MARK: - Full activation (existing test, retained)

    private var fullActivationSection: some View {
        Section {
            Button("Full Activation (may open Spotify)") {
                Task {
                    await appRemoteManager.playAlbum(uri: albumURI)
                }
            }
            .disabled(albumURI.isEmpty || appRemoteManager.isActivating)
        } footer: {
            Text("Exercises the exact production path: reuses or silently reconnects an existing connection when possible, and only falls back to a visible Spotify handoff when direct connection truly isn't available.")
        }
    }

    // MARK: - Playback

    private var playbackSection: some View {
        Section("Playback") {
            HStack {
                Text("Status")
                Spacer()
                Text(playbackStatusText)
                    .foregroundStyle(playbackStatusColor)
            }

            if let snapshot = confirmedSnapshot {
                LabeledContent("Context URI", value: snapshot.contextURI)
                LabeledContent("Track's Album URI", value: snapshot.albumURI)
                LabeledContent("Track", value: snapshot.trackName)
            }

            if let errorMessage = playbackErrorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private var confirmedSnapshot: SpotifyAppRemotePlaybackSnapshot? {
        if case .confirmed(let snapshot) = appRemoteManager.playbackStatus {
            return snapshot
        }
        return nil
    }

    private var playbackErrorMessage: String? {
        if case .error(let message) = appRemoteManager.playbackStatus {
            return message
        }
        return nil
    }

    private var playbackStatusText: String {
        switch appRemoteManager.playbackStatus {
        case .idle: return "Not started"
        case .awaitingConfirmation: return "Activating…"
        case .confirmed(let snapshot): return snapshot.isPaused ? "Paused" : "Playing"
        case .error: return "Error"
        }
    }

    private var playbackStatusColor: Color {
        switch appRemoteManager.playbackStatus {
        case .confirmed(let snapshot): return snapshot.isPaused ? .orange : .green
        case .awaitingConfirmation: return .orange
        case .idle: return .secondary
        case .error: return .red
        }
    }
}

#Preview {
    NavigationStack {
        SpotifyAppRemoteDiagnosticsView()
    }
    .environment(SpotifyAppRemoteManager())
    .environment(SpotifyAuthManager())
    .modelContainer(for: [CachedAlbum.self], inMemory: true)
}
#endif
