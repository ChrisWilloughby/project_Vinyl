import SwiftUI
import SwiftData
import os

/// Dedicated Album Sleeve screen, reached by tapping an album on the
/// Collection landing page or in an artist's discography. Shows the
/// tapped album's already-cached metadata and artwork immediately, then
/// requests this one album's complete details (track listing, total
/// duration) only if they aren't already cached. Tapping the artwork, or
/// the Flip button, reveals the reverse sleeve's track listing. Play
/// Album, Favorite, Liner Notes, and Edit Tags are visual placeholders
/// for later tickets.
struct AlbumSleeveView: View {
    let album: CachedAlbum
    let authManager: SpotifyAuthManager
    let modelContext: ModelContext

    @State private var viewModel: AlbumSleeveViewModel?
    @State private var isFlipped = false
    // Identifies *this screen's own* playback request — so a
    // `playbackManager.status` change caused by some other screen, or by a
    // newer request this same screen has since started, never triggers a
    // stale navigate-to-Now-Playing. Unlike a one-shot "am I still
    // watching" flag, this is never cleared on error/timeout — a delayed
    // confirmation for the same request is still honored if it arrives
    // later while the user is still browsing (see the `onChange` below).
    @State private var trackedRequestID: PlaybackRequestID?
    @Environment(\.dismiss) private var dismiss
    @Environment(PlaybackManager.self) private var playbackManager
    @Environment(VinylTabSelection.self) private var tabSelection
    private let logger = Logger(subsystem: "com.projectvinyl.app", category: "AlbumSleeveView")

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VinylSpacing.xl) {
                header
                    .padding(.horizontal, VinylSpacing.xxl)

                sleeve
                    .padding(.horizontal, VinylSpacing.md)

                VStack(alignment: .leading, spacing: VinylSpacing.lg) {
                    titleAndArtist
                    metadataLine
                    primaryActionsRow
                    secondaryActionsRow
                    personalMoodsSection
                }
                .padding(.horizontal, VinylSpacing.xxl)
            }
            .padding(.top, VinylSpacing.xl)
            // Extra clearance (beyond the usual bottom content padding) so
            // the last section can scroll completely clear of the
            // persistent bottom navigation bar, which overlays this
            // screen's content.
            .padding(.bottom, VinylSpacing.xxl + 80)
        }
        .background(VinylColor.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task {
            // Guarded so this only ever runs once per screen lifetime.
            if viewModel == nil {
                let service = SpotifyService(client: SpotifyAPIClient(authManager: authManager))
                let repository = CollectionRepository(modelContext: modelContext)
                let model = AlbumSleeveViewModel(album: album, service: service, repository: repository)
                viewModel = model
                model.load()
                await model.loadDetailsIfNeeded()
            }
        }
        // This view's own `@State` can outlive a single album if the same
        // navigation node is ever reused for a different push — reset
        // explicitly rather than relying on that not happening.
        .onChange(of: album.spotifyAlbumID) {
            isFlipped = false
        }
        .onChange(of: playbackManager.status) { _, newStatus in
            // Only react if this status change belongs to *this screen's*
            // most recent request — a newer request (from this screen or
            // another) always wins by simply replacing `trackedRequestID`,
            // and browsing away from this screen entirely stops it from
            // reacting at all, since the view — and this `onChange` —
            // no longer exists. This same check gates the alert below, so
            // a delayed result for a request the user has moved on from
            // can never pop up and interrupt unrelated browsing.
            guard isShowingOwnRequestResult else {
                logger.debug("Warning presentation decision: suppressed — status change belongs to a different or superseded request.")
                return
            }
            if case .confirmed = newStatus {
                logger.debug("Navigation decision: navigating to Now Playing for request \(trackedRequestID?.description ?? "?", privacy: .public).")
                self.trackedRequestID = nil
                tabSelection.selection = "nowPlaying"
            } else {
                // Deliberately the only other outcome handled here —
                // `.unconfirmed`/`.rejected`/etc. never permanently discard
                // the request (a late `.confirmed` for the same ID can
                // still arrive and navigate).
                logger.debug("Warning presentation decision: showing for request \(trackedRequestID?.description ?? "?", privacy: .public) — status: \(String(describing: newStatus), privacy: .public).")
            }
        }
        .alert(
            playbackAlertTitle,
            isPresented: Binding(
                get: { playbackAlertMessage != nil },
                set: { isPresented in
                    if !isPresented { playbackManager.clearError() }
                }
            ),
            presenting: playbackAlertMessage
        ) { _ in
            Button("OK") { playbackManager.clearError() }
        } message: { message in
            Text(message)
        }
    }

    /// Whether `playbackManager`'s current status still belongs to the
    /// request *this screen* most recently made — `false` once a newer
    /// request (from here or elsewhere) has superseded it. Shared by the
    /// navigation `onChange` above and the alert below, so a stale/delayed
    /// result can never trigger either one once the user has moved on.
    private var isShowingOwnRequestResult: Bool {
        guard let trackedRequestID else { return false }
        return playbackManager.currentRequestID == trackedRequestID
    }

    /// "Still Starting Playback" for an unconfirmed-but-not-rejected
    /// request (per Phase 04B.1f: an unconfirmed request must never read
    /// as a definitive failure), the harder "Couldn't Start Playback" for
    /// every other recoverable condition.
    private var playbackAlertTitle: String {
        if case .unconfirmed = playbackManager.status {
            return "Still Starting Playback"
        }
        return "Couldn't Start Playback"
    }

    /// Friendly, user-facing copy for whatever went wrong starting
    /// playback — never the raw API error or endpoint URL. `nil` while
    /// idle, starting, after playback has been confirmed, or whenever the
    /// current status belongs to a request this screen didn't make (or no
    /// longer cares about) — see `isShowingOwnRequestResult`.
    private var playbackAlertMessage: String? {
        guard isShowingOwnRequestResult else { return nil }
        switch playbackManager.status {
        case .noActiveDevice:
            return "Open Spotify and start playback on a device, then try again."
        case .rateLimited:
            return "Spotify is temporarily limiting requests. Please wait a moment and try again."
        case .rejected(let message):
            return message
        case .connectionUnavailable(let message):
            return message
        case .unconfirmed(let message):
            return message
        case .idle, .starting, .confirmed:
            return nil
        }
    }

    /// Whether this album is already the current confirmed Now Playing
    /// session — Phase 04B.2b.1 fix: "Play Album" is never disabled once a
    /// session is confirmed (so the user can still reach this screen by
    /// browsing back to it), so without this check, tapping it again
    /// replayed the already-playing album from its first track, including
    /// a redundant second Spotify application handoff if the active device
    /// had since gone idle. Pausing/resuming/skipping belong to Now
    /// Playing's own controls instead.
    ///
    /// Phase 04B.2e.2a.1 fix: routed through `isPlaybackRequestBlockedAsReplay`
    /// (shared with `PlaybackManager.playAlbum`'s own internal guard)
    /// rather than a bare `isReplayOfConfirmedAlbum` check — the previous
    /// version had no external-playback bypass of its own, so once
    /// Spotify was reported "Playing Elsewhere" this button stayed
    /// disabled for the previously confirmed album even though `playAlbum`
    /// itself would have happily started it, leaving the user with no way
    /// to reclaim playback for exactly that album.
    private var isAlreadyCurrentAlbum: Bool {
        isPlaybackRequestBlockedAsReplay(
            requestedAlbumURI: album.albumURI,
            lastConfirmedAlbumURI: playbackManager.lastConfirmedInfo?.albumURI,
            isExternalPlaybackActive: playbackManager.externalPlayback != nil
        )
    }

    private func playAlbum() {
        let expectedTracks = tracks.map { track in
            PlaybackTrackReference(
                id: track.spotifyTrackID,
                uri: track.trackURI,
                title: track.title,
                durationMs: track.durationMs,
                discNumber: track.discNumber,
                trackNumber: track.trackNumber
            )
        }
        trackedRequestID = playbackManager.playAlbum(
            albumID: album.spotifyAlbumID,
            uri: album.albumURI,
            title: viewModel?.title ?? album.title,
            artistName: viewModel?.artistName ?? (album.artistNames.first ?? "Unknown Artist"),
            artworkURL: viewModel?.artworkURL ?? album.artworkURLString.flatMap(URL.init(string:)),
            expectedTracks: expectedTracks
        )
    }

    /// Spotify's artwork guidelines forbid animating their content, so
    /// this is a plain, unanimated state toggle — see `sleeve` below.
    private func flip() {
        isFlipped.toggle()
    }

    private func selectTrack(_ track: CachedTrack) {
        // Hook for future playback integration — intentionally a no-op
        // until playback is implemented.
    }

    // MARK: - Header

    /// Back chevron on the leading edge with an independent, centered
    /// "ALBUM SLEEVE" label — distinct from the large `VinylScreenHeader`
    /// title used elsewhere, since the album title itself (below the
    /// artwork) is this screen's actual prominent heading.
    private var header: some View {
        ZStack {
            HStack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: VinylIconSize.navigation, weight: .semibold))
                        .foregroundStyle(VinylColor.accent)
                        .frame(minWidth: VinylMetrics.minimumInteractiveTarget, minHeight: VinylMetrics.minimumInteractiveTarget, alignment: .leading)
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)
            }

            Text("Album Sleeve")
                .vinylTypography(.navigation)
                .foregroundStyle(VinylColor.secondaryText)
        }
    }

    // MARK: - Sleeve (front artwork / reverse track listing)

    /// Front and reverse faces of the sleeve, sharing one fixed square so
    /// switching between them never shifts anything around them, and
    /// never animates or otherwise transforms the Spotify artwork on the
    /// front face — per Spotify's artwork guidelines, the swap is an
    /// instant, unanimated state change. Only the front face carries the
    /// tap-to-flip gesture, so scrolling or tapping a track row on the
    /// reverse face can never accidentally flip it back.
    @ViewBuilder
    private var sleeve: some View {
        Group {
            if isFlipped {
                reverseSleeve
            } else {
                frontArtwork
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: VinylRadius.medium, style: .continuous))
    }

    /// Square, unaltered artwork — no cropping, filters, or overlays — kept
    /// as the screen's dominant visual element. Tapping it reveals the
    /// reverse sleeve's track listing.
    @ViewBuilder
    private var frontArtwork: some View {
        AsyncImage(url: viewModel?.artworkURL) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            default:
                Rectangle()
                    .fill(VinylColor.surface)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture(perform: flip)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Text("Album artwork"))
        .accessibilityHint(Text("Flips to show the track listing"))
    }

    // MARK: - Reverse sleeve (track listing)

    private var tracks: [CachedTrack] {
        viewModel?.tracks ?? []
    }

    private var showsDiscHeadings: Bool {
        Set(tracks.map(\.discNumber)).count > 1
    }

    /// Typographic reverse sleeve: album title/artist, then the cached
    /// track listing (disc headings only when the album actually has more
    /// than one disc), scrolling independently of the rest of the screen
    /// when it's longer than the square sleeve area. Deliberately plain —
    /// no play icons, borders, or other decoration.
    private var reverseSleeve: some View {
        VStack(alignment: .leading, spacing: VinylSpacing.md) {
            reverseSleeveHeader
            reverseSleeveTrackListing
        }
        .padding(VinylSpacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // A fixed background layer behind the whole square — it never
        // scrolls with `reverseSleeveTrackListing`'s inner `ScrollView`,
        // and the outer `sleeve` rounded clip shape already bounds it to
        // the sleeve's own dimensions.
        .background(reverseSleeveBackground)
    }

    /// A plain near-black charcoal panel — deliberately contains no
    /// Spotify artwork of any kind, per Spotify's artwork guidelines. The
    /// faint paper texture layered on top is generated procedurally from
    /// a fixed seed, entirely independent of the album's own imagery.
    private var reverseSleeveBackground: some View {
        ZStack {
            VinylColor.reverseSleeveSurface
            paperTexture
        }
    }

    /// Very subtle, fixed-seed noise so the reverse sleeve doesn't read
    /// as a completely flat fill. Redrawn identically every time (the
    /// seed never changes), so it never flickers as this view re-renders
    /// for unrelated reasons.
    private var paperTexture: some View {
        Canvas { context, size in
            var generator = VinylSeededGenerator(seed: 1)
            let dotCount = Int((size.width * size.height / 900).rounded())
            for _ in 0..<dotCount {
                let x = CGFloat.random(in: 0...size.width, using: &generator)
                let y = CGFloat.random(in: 0...size.height, using: &generator)
                let diameter = CGFloat.random(in: 0.4...1.0, using: &generator)
                let rect = CGRect(x: x, y: y, width: diameter, height: diameter)
                context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(0.035)))
            }
        }
        .allowsHitTesting(false)
    }

    private var reverseSleeveHeader: some View {
        VStack(alignment: .leading, spacing: VinylSpacing.xxs) {
            Text(viewModel?.title ?? album.title)
                .vinylTypography(.albumTitle)
                .foregroundStyle(VinylColor.primaryText)
                .lineLimit(2)

            Text(viewModel?.artistName ?? (album.artistNames.first ?? "Unknown Artist"))
                .vinylTypography(.metadata)
                .foregroundStyle(VinylColor.secondaryText)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var reverseSleeveTrackListing: some View {
        if !tracks.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: VinylSpacing.xs) {
                    ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                        if showsDiscHeadings && (index == 0 || tracks[index - 1].discNumber != track.discNumber) {
                            discHeading(track.discNumber)
                        }
                        trackRow(track)
                    }
                }
            }
        } else if viewModel == nil || viewModel?.detailsState == .loading {
            trackListingStatus(text: "Loading track listing…", showsProgress: true)
        } else {
            trackListingStatus(text: "Track listing unavailable.", showsProgress: false)
        }
    }

    private func discHeading(_ discNumber: Int) -> some View {
        Text("Disc \(discNumber)")
            .vinylTypography(.eyebrow)
            .foregroundStyle(VinylColor.secondaryText)
            .padding(.top, VinylSpacing.sm)
    }

    private func trackRow(_ track: CachedTrack) -> some View {
        Button {
            selectTrack(track)
        } label: {
            HStack(spacing: VinylSpacing.sm) {
                Text("\(track.trackNumber)")
                    .vinylTypography(.metadata)
                    .foregroundStyle(VinylColor.secondaryText)
                    .frame(width: 18, alignment: .trailing)

                Text(track.title)
                    .vinylTypography(.trackTitle)
                    .foregroundStyle(VinylColor.primaryText)
                    .lineLimit(1)

                Spacer(minLength: VinylSpacing.sm)

                Text(formattedTrackDuration(track.durationMs))
                    .vinylTypography(.metadata)
                    .foregroundStyle(VinylColor.secondaryText)
            }
            .padding(.vertical, VinylSpacing.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func trackListingStatus(text: String, showsProgress: Bool) -> some View {
        VStack(spacing: VinylSpacing.sm) {
            if showsProgress {
                ProgressView()
                    .tint(VinylColor.accent)
            }
            Text(text)
                .vinylTypography(.metadata)
                .foregroundStyle(VinylColor.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func formattedTrackDuration(_ durationMs: Int) -> String {
        let totalSeconds = durationMs / 1000
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    // MARK: - Title / artist / metadata

    private var titleAndArtist: some View {
        VStack(alignment: .leading, spacing: VinylSpacing.xs) {
            Text(viewModel?.title ?? album.title)
                .vinylTypography(.screenTitle)
                .foregroundStyle(VinylColor.primaryText)

            artistRow
        }
    }

    @ViewBuilder
    private var artistRow: some View {
        let name = viewModel?.artistName ?? (album.artistNames.first ?? "Unknown Artist")

        if let artist = viewModel?.artist {
            NavigationLink(value: artist) {
                Text(name)
                    .vinylTypography(.body)
                    .foregroundStyle(VinylColor.accent)
                    .frame(minHeight: VinylMetrics.minimumInteractiveTarget, alignment: .leading)
            }
            .buttonStyle(.plain)
        } else {
            Text(name)
                .vinylTypography(.body)
                .foregroundStyle(VinylColor.secondaryText)
        }
    }

    @ViewBuilder
    private var metadataLine: some View {
        if let text = viewModel?.metadataLineText {
            Text(text)
                .vinylTypography(.metadata)
                .foregroundStyle(VinylColor.secondaryText)
        }
    }

    // MARK: - Actions (visual placeholders — wired up in later tickets)

    private var primaryActionsRow: some View {
        HStack(spacing: VinylSpacing.md) {
            Button {
                playAlbum()
            } label: {
                Text("Play Album")
                    .vinylTypography(.filter)
                    .foregroundStyle(VinylColor.background)
                    .frame(maxWidth: .infinity, minHeight: VinylMetrics.minimumInteractiveTarget)
                    .background(VinylColor.accent)
                    .clipShape(RoundedRectangle(cornerRadius: VinylRadius.medium, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(playbackManager.isStarting || isAlreadyCurrentAlbum)

            Button {
                // Favoriting intentionally not implemented in this ticket.
            } label: {
                Image(systemName: "heart")
                    .font(.system(size: VinylIconSize.navigation, weight: .semibold))
                    .foregroundStyle(VinylColor.accent)
                    .frame(width: VinylMetrics.minimumInteractiveTarget, height: VinylMetrics.minimumInteractiveTarget)
                    .background(VinylColor.surfaceOverlay)
                    .overlay(
                        RoundedRectangle(cornerRadius: VinylRadius.medium, style: .continuous)
                            .strokeBorder(VinylColor.subtleBorder, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: VinylRadius.medium, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Favorite"))
        }
    }

    private var secondaryActionsRow: some View {
        HStack(spacing: VinylSpacing.md) {
            secondaryButton(title: "Flip", action: flip)
            secondaryButton(title: "Liner Notes") {
                // Intentionally not implemented in this ticket.
            }
        }
    }

    private func secondaryButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .vinylTypography(.filter)
                .foregroundStyle(VinylColor.primaryText)
                .frame(maxWidth: .infinity, minHeight: VinylMetrics.minimumInteractiveTarget)
                .background(VinylColor.surfaceOverlay)
                .overlay(
                    RoundedRectangle(cornerRadius: VinylRadius.medium, style: .continuous)
                        .strokeBorder(VinylColor.subtleBorder, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: VinylRadius.medium, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Personal Moods

    private var personalMoodsSection: some View {
        VStack(alignment: .leading, spacing: VinylSpacing.md) {
            HStack {
                VinylSectionLabel(title: "Personal Moods")
                Spacer()
                Button {
                    // Tag editing intentionally not implemented in this ticket.
                } label: {
                    Text("Edit Tags")
                        .vinylTypography(.filter)
                        .foregroundStyle(VinylColor.accent)
                        .frame(minHeight: VinylMetrics.minimumInteractiveTarget)
                }
                .buttonStyle(.plain)
            }

            Text("No mood tags yet.")
                .vinylTypography(.body)
                .foregroundStyle(VinylColor.secondaryText)
        }
    }
}

/// Deterministic random source for `paperTexture` above — a fixed seed
/// means the same sequence every time, so the texture never changes
/// between renders.
private struct VinylSeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}
