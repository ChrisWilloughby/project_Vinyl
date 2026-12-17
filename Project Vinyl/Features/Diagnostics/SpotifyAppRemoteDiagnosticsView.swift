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
struct SpotifyAppRemoteDiagnosticsView: View {
    @Environment(SpotifyAppRemoteManager.self) private var appRemoteManager
    @Query(sort: \CachedAlbum.title) private var cachedAlbums: [CachedAlbum]

    @State private var albumURI = ""
    @State private var selectedAlbum: CachedAlbum?

    var body: some View {
        Form {
            statusSection
            albumInputSection
            playbackSection
        }
        .navigationTitle("App Remote PoC")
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

            Button("Play Album (Test)") {
                Task {
                    await appRemoteManager.playAlbum(uri: albumURI)
                }
            }
            .disabled(albumURI.isEmpty || appRemoteManager.isActivating)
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
                LabeledContent("Context", value: "\(snapshot.contextTitle) (\(snapshot.contextURI))")
                LabeledContent("Track", value: "\(snapshot.trackName) (\(snapshot.trackURI))")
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
    .modelContainer(for: [CachedAlbum.self], inMemory: true)
}
#endif
