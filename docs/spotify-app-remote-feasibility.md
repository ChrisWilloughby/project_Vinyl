# Spotify App Remote SDK — Feasibility Investigation

**Status:** Research only — no production code changed.
**Context:** Phase 04B.1 built `PlaybackManager` on top of the Spotify Web API (`PUT /me/player/play`), which requires an already-active Spotify Connect device. Physical-device testing confirmed that's a hard blocker: users who haven't manually opened Spotify first can't start playback. This is unacceptable for Vinyl's intended "just press Play" experience. This document investigates whether Spotify's official iOS **App Remote SDK** can close that gap.

Findings below are grounded in the `spotify/ios-sdk` GitHub repo's `README.md`, `docs/auth.md`, `Package.swift`, `CHANGELOG.md`, and the actual Objective-C headers (`SPTAppRemote.h`, `SPTAppRemotePlayerAPI.h`, `SPTAppRemotePlayerState.h`, `SPTAppRemoteTrack.h`, `SPTAppRemoteConnectionParams.h`) pulled directly from the repo — not summarized secondhand. Two `developer.spotify.com` pages were also fetched but their AI-summarized output disagreed with the repo on one point (SPM support); where that happened, the primary-source repo files are treated as authoritative and the discrepancy is called out.

---

## 1. SDK installation & SwiftUI compatibility

| Item | Status | Source |
|---|---|---|
| Swift Package Manager support | **Documented, confirmed** — repo root has a real `Package.swift` (`binaryTarget` wrapping `SpotifyiOS.xcframework`, `swift-tools-version:5.5`, `.iOS(.v12)`, zero dependencies) | Primary source (fetched file) |
| Manual XCFramework drag-in | Also supported, as an alternative to SPM | README tutorial |
| Minimum deployment target | iOS 12+, `arm64` device / `arm64`+`x86_64` simulator | README "Requirements", `Package.swift` |
| Bridging header / `-ObjC` flag | **Not needed when added via SPM** — it's a binary framework target, so `import SpotifyiOS` works directly in Swift. (One fetched doc page claimed a bridging header + `-ObjC` flag are required; that's the manual-drag-in path, not the SPM path — contradiction resolved in favor of the repo's own `Package.swift`.) | Inferred from package structure — **recommend confirming with a throwaway `import SpotifyiOS` build once added**, since this is standard SPM/ObjC-framework behavior but not spelled out explicitly for this package |
| SwiftUI compatibility | **No SwiftUI example exists in the SDK's own docs** — every tutorial is UIKit `AppDelegate`/`SceneDelegate`. All hooks (`application(_:open:options:)`, `sceneDidBecomeActive`, etc.) are plain `UIApplication`/`UIScene` delegate methods, which map cleanly to SwiftUI's `.onOpenURL { }` and `@Environment(\.scenePhase)` — but this mapping is **our own adaptation, not an SDK-documented pattern**, since Vinyl is a pure `@main struct MyApp: App` app with no `AppDelegate`/`SceneDelegate` today. | Needs device validation of the mapping, not just the headers |

## 2. Dashboard / configuration changes required

- **Redirect URI**: App Remote's callback mechanism is a plain OS-level `openURL` hand-off from the Spotify app back to ours (not routed through `ASWebAuthenticationSession`, which is what our existing PKCE login uses). This means it's architecturally independent of the existing login flow, even if it reuses the same scheme. **Recommendation**: register a **second, distinct redirect URI** (e.g. `com.projectvinyl.app://spotify-app-remote-callback`) in the Spotify Dashboard, alongside the existing `com.projectvinyl.app://callback`, and add it to `CFBundleURLTypes` in Info.plist. Not strictly required by the docs (same scheme would likely work, since the two flows use different interception mechanisms), but it keeps the two token flows unambiguous and avoids any need to disambiguate query parameters later.
- **`LSApplicationQueriesSchemes`**: must add `"spotify"` so `canOpenURL`-based installed-check works (current Info.plist has no `LSApplicationQueriesSchemes` key at all today). There's also a documented escape hatch (`SPTSpotifySchemeNotRegisteredAuthorizationOption`) for apps that have hit iOS's 50-scheme cap, not relevant here.
- **`app-remote-control` scope**: **no manual scope-list change needed** — per the README, "the framework will automatically request the `app-remote-control` scope and show the auth view if user hasn't agreed to it yet" as part of `authorizeAndPlayURI`. This is a separate, self-contained auth handshake from our hand-rolled PKCE flow in `SpotifyAuthManager`.
- **Dashboard app settings (Bundle ID / platform registration)**: one fetched (summarized, not primary-source) doc page stated the Dashboard needs the iOS Bundle ID entered against the registered Client ID. This could not be verified directly (the Dashboard itself requires an authenticated session that can't be fetched). **Flag: confirm directly in the Dashboard before/at PoC time** — plausible and low-risk to check, just unverified here.
- **Spotify Premium**: required for on-demand URI playback via App Remote (explicit in both the README FAQ and the getting-started doc). Free-tier accounts will get a playback failure — Vinyl needs to handle that distinctly from "no active device."

## 3. Proposed architecture — coexists with, does not replace, existing code

- **Transport split, not a transport swap.** App Remote talks to the Spotify app over local IPC — it never touches `api.spotify.com`, so it **never interacts with `SpotifyRateLimitCoordinator`** at all. The existing `SpotifyAPIClient`/`SpotifyService`/`SpotifyRateLimitCoordinator` stack keeps doing exactly what it does today (collection sync, album/track metadata, `CollectionRepository`, `AlbumSleeveViewModel`) — completely untouched.
- **New, additive component**: a `SpotifyAppRemoteManager` (or extend `PlaybackManager` internally) wrapping `SPTAppRemote`, owned at the same app level as today's `PlaybackManager` (injected via `.environment()` from `MyApp`, same pattern as `authManager`/`tabSelection`). `AlbumSleeveView`'s Play Album button would call into this instead of (or before falling back to) the Web-API-based path.
- **`SpotifyAuthManager` (PKCE) is untouched.** It keeps managing the Web API access/refresh token exactly as now. App Remote manages its *own* access token internally via `authorizeAndPlayURI`/`SPTSessionManager` — this is a separate, parallel credential, not a replacement. (There's an *optional*, undocumented-by-example optimization — feeding our existing PKCE token with `app-remote-control` added to its scope list directly into `appRemote.connectionParameters.accessToken` and skipping `authorizeAndPlayURI`'s own auth UI — but this isn't shown anywhere in the SDK's examples and would need explicit device testing before relying on it. Start without it.)
- **Verification source**: App Remote has its own `SPTAppRemotePlayerState` (via `subscribeToPlayerState`), exposing `track.URI`, `track.album`, `track.artist`, `contextURI`, `paused`. This is lower-latency and rate-limit-free compared to the existing `fetchCurrentPlaybackState()` Web API call, and is the natural verification path for the new flow (compare `playerState.track.URI` against the album's first cached `CachedTrack` URI, and/or `contextURI` against the requested album URI).

## 4. Mapping to the required experience

| Requirement | Finding |
|---|---|
| Press Play Album | Call `appRemote.authorizeAndPlayURI(albumURI, completionHandler:)` if not yet connected, else `appRemote.playerAPI?.play(albumURI, callback:)` if already connected. **Documented**: `authorizeAndPlayURI`'s own doc comment says "If the Spotify app is not running you will need to use authorizeAndPlayURI: to wake it up" — this is the literal documented cold-start/wake mechanism. |
| Spotify activation if inactive | Same call handles both "not installed" (`completionHandler(false)`) and "installed but not running" (wakes it) cases. **Documented.** |
| Starts the selected album, correct track order | Both `authorizeAndPlayURI` and `playerAPI.play(_:)` accept a generic "entity identifier"/URI string — the header docs use track-URI examples only, never an explicit album-URI example. Standard Spotify Connect context semantics strongly imply `spotify:album:{id}` plays the album from track 1 in stored order, matching the ticket's requirement exactly (no offset parameter exists on this call, which is actually convenient — track 1 is the default start point for a context). **Needs device validation**: this specific URI-type/ordering assumption is inferred, not shown verbatim in the docs. |
| Shuffle off / repeat off | `SPTAppRemotePlayerAPI` exposes `setShuffle:callback:` and `setRepeatMode:callback:` directly (confirmed in the header, despite the README's own feature bullet list omitting repeat mode). **Documented** (via header, not README prose). |
| Automatic return to Vinyl | Documented for the **authorization handshake** itself ("the Spotify client will use the redirect URI you have registered... to switch back to your app"). Whether *every subsequent play command* (not just the first-ever auth) causes a visible-but-brief app switch and auto-return, versus fully invisible background IPC control, is **the single biggest open question** — not explicitly guaranteed either way in the docs. **Needs device validation.** |
| No manual interaction after initial authorization | Documented: "show the auth view if user hasn't agreed to it yet" implies the one-time consent is the *only* manual step, ever, across the lifetime of the authorization. **Documented**, but the one-time consent tap itself is explicitly accepted by the ticket's own wording. |
| Cold start when Spotify terminated | `authorizeAndPlayURI` is explicitly documented as the wake-from-not-running path. Whether a *fully terminated* (not just backgrounded) Spotify process behaves identically to a backgrounded one in terms of returning control to Vinyl (vs. requiring a visible full launch) is **unverified — needs device validation**, since terminated-process cold start is inherently slower/more visible than IPC-waking an already-backgrounded process. |
| App lifecycle / reconnection | Documented pattern: `disconnect()` on resign-active, `connect()` on become-active (prevents Spotify from idling an unnecessary background stream). Maps to SwiftUI's `scenePhase` — but SwiftUI's 3-state `scenePhase` is coarser than UIKit's delegate callbacks, and the exact transitions during the Spotify hand-off (which itself may flicker our scene through `.inactive`/`.background`/`.active`) need on-device confirmation to avoid spurious disconnects. |
| Preserve album context/track order | No direct SDK-level assertion of "index in context" exists on `SPTAppRemoteTrack` — but Vinyl already has the full ordered track list cached locally (`CachedTrack`), so verification can compare `playerState.track.URI` against our own first cached track for that album. This is a Vinyl-side design choice, not an SDK capability gap. |
| Coexistence with Web API + rate-limit protection | **Documented by architecture**: App Remote is a separate local-IPC transport; it never calls `api.spotify.com`, so `SpotifyRateLimitCoordinator` is unaffected either direction. |

## 5. Clearly unresolved / needs physical-device validation

1. Whether `spotify:album:{id}` is accepted identically to track URIs by `authorizeAndPlayURI`/`playerAPI.play` (very likely, not explicitly documented with an album example).
2. Whether repeat play commands after the first-ever authorization cause any visible app switch at all, or are fully invisible IPC.
3. Cold-start-from-terminated behavior specifically (vs. merely-backgrounded).
4. Exact `scenePhase` transition timing around the Spotify hand-off, to tune connect/disconnect without churn.
5. Whether the Dashboard needs an explicit Bundle ID / iOS platform registration beyond redirect URI allowlisting (plausible, unverified).
6. Whether `-ObjC`/bridging-header concerns from manual integration carry over at all when using SPM (should not, per `Package.swift`, but worth one real build to confirm).
7. Free vs. Premium account failure mode in practice (expected: a distinct, catchable error — needs a real Premium vs. Free account pair to observe).

## 6. Smallest viable physical-device PoC

A single throwaway screen, isolated from the real `PlaybackManager`/`AlbumSleeveView`, to de-risk items 1–4 above before touching production code:

1. Add `SpotifyiOS` via SPM (`https://github.com/spotify/ios-sdk`) to a scratch target or directly to the app behind a `#if DEBUG` developer-menu entry.
2. Register a second redirect URI (`com.projectvinyl.app://spotify-app-remote-callback`) in both Info.plist and the Spotify Dashboard; add `LSApplicationQueriesSchemes: ["spotify"]`.
3. One `@Observable` test manager: `SPTConfiguration` + `SPTAppRemote`, `.onOpenURL` at the `WindowGroup` level forwarding to `appRemote.authorizationParametersFromURL(url)`, `scenePhase`-driven connect/disconnect.
4. One button: call `authorizeAndPlayURI("spotify:album:<a real album ID from the existing collection>", completionHandler:)`.
5. On `appRemoteDidEstablishConnection`, subscribe to player state and log `track.URI`, `track.album`, `contextURI`, `paused` to confirm album + track-1 + non-shuffled order.
6. Manually test: Spotify backgrounded, Spotify force-quit, Spotify not installed, Free account, repeated rapid taps.

Only after this PoC confirms items 1–4 should the real `PlaybackManager`/`AlbumSleeveView` be touched — that's a follow-up ticket, not part of this investigation.
