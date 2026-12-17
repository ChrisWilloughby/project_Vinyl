# Phase 04B.1e — App Remote Connection Continuity Investigation

**Status:** Read-only investigation — no code changed, no dependencies added, no timeouts changed.

Physical-device testing after Phase 04B.1d continued to reveal playback confirmation and connection continuity problems:

- Pressing Play Album opens Spotify, starts music, and returns to Vinyl.
- Music plays successfully, but Vinyl does not reliably navigate to Now Playing.
- Pressing Play Album again produces "Couldn't Start Playback — Couldn't confirm playback started. Please try again."
- Switching albums repeatedly opens Spotify and returns to Vinyl, even while Spotify is already playing.
- The isolated App Remote proof of concept (Phase 04B.1b) previously demonstrated successful subsequent album playback.

---

## 1. Connection ownership — verified, not the cause

- Exactly one `SpotifyAppRemoteManager` (and therefore exactly one `SPTAppRemote`, constructed once in its `init()`) exists for the life of the running app. `MyApp.swift` creates it once in `init()` (`let appRemoteManager = SpotifyAppRemoteManager()`), stores it in `@State`, passes the *same* instance into `PlaybackManager(authManager:appRemoteManager:)`, and injects it via `.environment(appRemoteManager)`. `@State` on the root `@main App` struct survives for the process lifetime — SwiftUI does not recreate it on re-evaluation.
- `NowPlayingView.swift:16` and `SpotifyAppRemoteDiagnosticsView.swift:13` both read the manager via `@Environment(SpotifyAppRemoteManager.self)` — they consume the injected instance, they don't construct one. `AlbumSleeveView`'s own `.task` only constructs a throwaway `SpotifyService`/`AlbumSleeveViewModel` for metadata, never touching playback managers.
- The only *other* `SpotifyAppRemoteManager()` constructions are inside `#Preview` blocks (`VinylAppShell.swift:81`, `NowPlayingView.swift:93`, `SpotifyAppRemoteDiagnosticsView.swift:174`) — Xcode Canvas-only, never part of a running app process.
- **Conclusion: single-instance ownership is correct. This is not a contributing cause.** In-app `NavigationStack` push/pop (Collection → Album Sleeve) never touches `scenePhase` either — that's a pure view-hierarchy change, not an OS-level lifecycle event, so "normal navigation" does not itself trigger any connect/disconnect call.

## 2 & 4. Why repeated Spotify handoffs happen (confirmed code defects)

### Root cause A — `SpotifyAppRemoteManager.swift:311-313`, unconditional disconnect on every backgrounding

```swift
case .background:
    guard appRemote.isConnected else { return }
    appRemote.disconnect()
```

This fires on *every* `scenePhase → .background` transition, not just "the user is done with Vinyl." iOS produces this transition for all sorts of transient events unrelated to abandoning the Spotify session — Control Center, the app switcher, screen lock, a phone call, even a brief glance at another app — none of which should matter, because **Spotify's own audio playback is independent of our App Remote IPC channel**: disconnecting App Remote does not pause music, it only tears down *our control connection*. This single line is the most direct explanation for "switching albums repeatedly opens Spotify, even while Spotify is already playing": after any such blip, the next `playAlbum` call finds `appRemote.isConnected == false` and takes the `authorizeAndPlayURI` branch (`SpotifyAppRemoteManager.swift:153` / line 171) again — a full, visible app-switch — even though nothing about the user's intent changed.

This is also directly at odds with the ticket's stated expected behavior ("Spotify activation should be reserved for situations where a direct connection cannot be established and activation is genuinely necessary") — disconnecting proactively on every background blip manufactures exactly the situation this line is trying to avoid.

### Root cause B — `SpotifyAppRemoteManager.swift:153` vs. `:309-310`, a connect-vs-reconnect race

```swift
// handleScenePhaseChange(.active):
case .active:
    guard appRemote.connectionParameters.accessToken != nil else { return }
    attemptConnect()               // async — fires on return-to-foreground

// playAlbum(uri:):
if self.appRemote.isConnected {   // synchronous snapshot, no awareness of attemptConnect() above
    ...direct play...
} else {
    ...authorizeAndPlayURI...     // full visible handoff
}
```

Since the access token *does* survive in memory (it lives on the single, long-lived `SPTAppRemote.connectionParameters`, never cleared on disconnect — "credentials survive the handoff" is confirmed true), `.active` kicks off a silent reconnect using the stored token whenever one is needed. But `playAlbum`'s branch decision is a plain instant-in-time check of `appRemote.isConnected` with **no way to wait for an already-in-flight `attemptConnect()` to finish**. A user re-opening Vinyl and immediately tapping a different album (very plausible, since they're just returning from the OS app-switcher) will almost always win that race against an async IPC handshake, landing in the `authorizeAndPlayURI` branch again even though a reconnect was already under way and would likely have succeeded within a second.

Combined, A and B mean: every backgrounding blip forces a disconnect (A), and even the ensuing legitimate reconnect attempt is routinely preempted by a fast subsequent tap (B) — so "subsequent playback uses the existing connection" essentially never holds in practice outside of a narrow timing window. **This is the full, confirmed explanation for the repeated-handoff behavior**, independent of anything related to confirmation/timeout.

### Methodology caveat on PoC comparison

No git commits exist for any 04B.1 phase (`git log` ends at `1feff2c`, "complete artist-first browsing and Spotify rate-limit protection" — everything since is uncommitted working-tree state from this session). The "production vs. PoC" comparison is reconstructed from this conversation's own record of what 04B.1b produced, not from `git diff` between commits. From that record: the PoC (`playAlbum(uri:)` as a synchronous fire-and-forget call, no `scenePhase` wiring at all) never disconnected on backgrounding and never raced a reconnect — `handleScenePhaseChange` and the whole connect/disconnect lifecycle were introduced in 04B.1c specifically to satisfy "connection and disconnection lifecycle handling," and that's exactly where this regression was introduced.

## 3. Why playback confirmation fails (one confirmed defect, one well-supported hypothesis)

**Exact code producing the reported error**: `PlaybackManager.swift:119-120`

```swift
case .confirmationTimedOut:
    status = .error(message: "Couldn't confirm playback started. Please try again.")
```

driven by `SpotifyAppRemoteManager.swift:206-214` (`startActivationTimeout`, 20s, constant at `SpotifyAppRemoteManager.swift:95`) firing `finishActivation(.confirmationTimedOut)` because no player-state update ever matched `pendingActivationURI` (`SpotifyAppRemoteManager.swift:359`, exact-string equality against `playerState.contextURI.absoluteString`).

**Verification method** (`handlePlayerState`, `SpotifyAppRemoteManager.swift:331-362`): exact-string equality between the requested `spotify:album:{id}` and `playerState.contextURI.absoluteString` — zero tolerance for any formatting variance, and no secondary signal. `playerState.track.uri`/`track.name`/`track.artist.name` are captured in the snapshot but never used as a fallback check.

**Well-supported hypothesis (needs device logs to confirm, not a provable static defect)**: `authorizeAndPlayURI` bundles two things Spotify doesn't guarantee are synchronized — "hand the App Remote connection back" and "start playing this URI." `appRemoteDidEstablishConnection` (`SpotifyAppRemoteManager.swift:368-398`) immediately calls `getPlayerState` (added in 04B.1d specifically to avoid missing an already-started track) *and* `applyPlaybackOptions()` (shuffle/repeat) in the same breath the connection becomes ready. If Spotify's "start the new context" instruction hasn't completed yet at that exact moment, this fetch — and possibly an interstitial state push triggered by the shuffle/repeat commands themselves — can legitimately return the *previous* context, which fails the match check. The subscription (`playerStateDidChange`) should eventually push the real update once Spotify catches up, and with the 04B.1d fix `pendingActivationURI` is deliberately preserved across a timeout so a late-arriving match is still recognized by `SpotifyAppRemoteManager` itself (`playbackStatus` correctly flips to `.confirmed`) — but see §5 for where that correction gets lost. The 04B.1b PoC never hit this visibly because it had no deadline at all; it just waited.

**Shuffle/repeat interference**: `applyPlaybackOptions()` (`SpotifyAppRemoteManager.swift:193-204`) swallows its own errors (logged only, never surfacing as `.activationFailed`) — so it cannot directly *produce* the reported error message. It can, however, plausibly contribute an extra stale/interstitial player-state event into the race described above, since it fires concurrently with the initial `getPlayerState` call rather than after confirmation.

**Discarded valid events**: confirmed as a structural property of the exact-match check (any event not matching `pendingActivationURI` is ignored for confirmation purposes, though still applied to `playbackStatus` for display) — whether this is *actually* happening with genuinely-matching-but-differently-formatted URIs requires device logs; whether it's happening with genuinely-different (stale) contexts per the hypothesis above is the more likely story.

**Cached track URIs as secondary verification**: yes, viable and currently unused — `CollectionRepository.fetchTracks(accountID:albumID:)` already returns the complete, correctly-ordered `CachedTrack` list for any album; the first track's `trackURI` could cross-check `playerState.track.uri` independent of `contextURI`. Not implemented; flagged as a promising low-risk follow-up, not something to add now.

## 5. Why audible playback doesn't reliably produce navigation — confirmed defect

This is the most concrete, fully-locatable finding, and it exists *regardless* of whether the timeout race above occurs. Trace:

1. `SpotifyAppRemoteManager.handlePlayerState` (`:347`) unconditionally sets `playbackStatus = .confirmed(snapshot)` on *any* player-state event, matching or not — this part works, including for a late arrival after a timeout (04B.1d's whole point).
2. `PlaybackManager`'s `observeAppRemoteManager`/`reconcileWithAppRemoteState` (`PlaybackManager.swift:136-162`) correctly bridges this into `status = .confirmed(...)` whenever the context matches `trackingAlbumURI` — including late, post-timeout arrivals. This mechanism works as designed.
3. **But `AlbumSleeveView.swift:72-83`** only reacts to `playbackManager.status` changes while its own local `isAwaitingOwnPlaybackResult` flag is `true`, and that flag is permanently set to `false` the *first* time *any* terminal-looking status arrives — including `.error` from a timeout (`AlbumSleeveView.swift:78-79`). It is never re-armed. So the sequence "timeout fires → `status = .error` → user sees the alert → *moments later* the real confirmation arrives and `status` correctly flips to `.confirmed`" is completely invisible to `AlbumSleeveView`: its guard at line 73 already returns early, so the navigate-to-Now-Playing branch at lines 75-77 never runs again for that request. `NowPlayingView` itself would still show the correct info if the user manually switched tabs (it reads `appRemoteManager.playbackStatus` live), but the automatic navigation — the actual user-visible symptom — is dropped at this exact point.

**This is the confirmed root cause of "Vinyl does not reliably navigate to Now Playing" despite audible playback.**

## Smallest targeted corrections (recommended, not applied)

1. `SpotifyAppRemoteManager.swift:311-313` — don't disconnect unconditionally on every `.background`. At minimum, stop treating a bare backgrounding as a reason to tear down a connection that has no bearing on whether Spotify keeps playing; a connection should probably only be released on a more deliberate signal (e.g. scene actually terminating), not routine backgrounding.
2. `SpotifyAppRemoteManager.swift:153` (`playAlbum`) — have the "not connected" branch check `connectionStatus == .connecting` (a reconnect already in flight) and await its outcome before falling back to `authorizeAndPlayURI`, instead of only checking the instantaneous `isConnected`.
3. `AlbumSleeveView.swift:72-83` — re-arm `isAwaitingOwnPlaybackResult` for a specific request rather than permanently retiring it on the first terminal status, so a late `.confirmed` correction still navigates.
4. `SpotifyAppRemoteManager.swift:359` — add the cached first-track-URI as a secondary/fallback match signal alongside `contextURI`, to reduce false-negative mismatches without weakening verification.

## Genuine SDK/iOS limitations (not fixable by our code alone)

- No documented guarantee of ordering between "App Remote connection ready" and "requested URI has actually started" inside `authorizeAndPlayURI` — the race in §3 is inherent to the API's design, only mitigable, not eliminable, from our side.
- `scenePhase` exposes only three coarse states; it cannot distinguish "briefly glanced elsewhere" from "truly left the app," which is precisely why a blanket background-disconnect policy (as currently written) is the wrong tool for Vinyl's "keep playing while I do something else" UX.
- The SDK exposes no "is a connect already pending" query or request-queueing primitive — any coordination between a reconnect and a fresh user action has to be built entirely in our own code (as attempted via `connectionStatus`), and currently isn't load-bearing in `playAlbum`'s branch decision.
