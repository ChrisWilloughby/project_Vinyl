# Phase 04B.2e.1 — Investigation Report: Album Completion & Playback Lifecycle Feasibility

Research and architecture investigation only — no production code was modified for this ticket. Findings are grounded in the current codebase (`PlaybackManager`, `SpotifyAppRemoteManager`, `SpotifyService`, `SpotifyModels`, `PlaybackRequestTracking`, `MyApp`, `Info.plist`) plus Apple's UIKit/SwiftUI lifecycle documentation and current Spotify developer-community/documentation reporting on the Web API and App Remote SDK.

---

## 1. Natural album completion

### 1a. What Spotify does when the final track ends
Spotify Connect's behavior at end-of-context is **not formally documented** by Spotify for third-party integrators — there is no "Get Playback State" doc section titled "end of context behavior." What's established from the Web API response shape itself:

- `GET /me/player` (`SpotifyService.fetchCurrentPlaybackState`) returns `is_playing`, `progress_ms`, `item`, `context`, and — **not currently decoded by `SpotifyPlaybackState`** — `repeat_state`, `shuffle_state`, and an `actions.disallows` object (`skipping_next`, `skipping_prev`, `resuming`, `pausing`, etc.).
- Community reports (including a Spotify-staff community reply) confirm `actions.disallows` is **inconsistently populated** — it's an optional hint, not a reliable "end of queue" signal. It should never be treated as authoritative.
- Two outcomes are possible at the last track, controlled entirely by the **user's own Spotify app/account settings**, which Vinyl cannot read or change:
  - **Autoplay off, repeat off** (what Vinyl already requests via `setRepeatMode(.off)`/`setShuffle(false)` in `PlaybackManager.applyWebAPIPlaybackOptions`/`SpotifyAppRemoteManager.applyPlaybackOptions`): playback is expected to stop with `is_playing: false`, `context` still the album, `progress_ms` at/near the final track's duration. This exact behavior is **not device-verified** in this codebase yet.
  - **Autoplay on** (an app-level toggle Vinyl cannot control — see 1b): Spotify continues into a different, unrelated context (radio/recommendations). Critically, **Vinyl's existing `playbackSyncOutcome` (`PlaybackRequestTracking.swift:451`) already classifies this correctly** — a reported `context.uri` that no longer matches the confirmed album routes to `.markExternal`, which `NowPlayingView` already renders as "Playing Elsewhere." This path requires no new logic, only an optional UX refinement (see Ticket 3 below).

### 1b. Can Autoplay be disabled via Web API or App Remote SDK?
**No — confirmed unsupported.** This is a hard platform limitation, not a Vinyl gap:
- A Spotify Community moderator explicitly confirmed Smart Shuffle cannot be toggled via the Web API.
- Standard "Autoplay" (continue with similar songs after a context ends) is controlled only inside the official Spotify app's own settings (Home → Settings → Playback → Autoplay), account-wide, affecting all of that user's devices — there is no Web API field or App Remote SDK method to read or set it.
- A standing, unimplemented Spotify Developer Community feature request asks for exactly this capability for the App Remote SDK; it has not shipped.
- **Implication:** Vinyl cannot guarantee "album ends and nothing else plays" for users who have Autoplay enabled in their own Spotify account settings. This must be stated as a known, permanent constraint of the integration — not something a future ticket can fix.

### 1c. Can playback be constrained to the selected album context?
Partially, and only via what Vinyl already does:
- `startAlbumPlayback` (`SpotifyService.swift`) already sets `context_uri` + `offset.position: 0`, and `setShuffle(false)`/`setRepeatMode(.off)` are already applied on every `playAlbum`. This is the full extent of "constraining to context" the Web API/App Remote SDK expose — there is no "pin device to this context, reject any other playback source" primitive. Once Spotify Connect's active device accepts a command from *any* source (including the user opening the Spotify app directly and picking something else), that source wins. Vinyl can only detect drift after the fact (already does, via `playbackSyncOutcome`), never prevent it.

### 1d. Distinguishing natural completion from manual pause / external change / connection loss
This is the crux of the feature and needs **new, additive logic** — nothing in `PlaybackRequestTracking.swift` or `PlaybackManager` currently attempts it. Reasoning from what's locally knowable:

| Signal available today | Natural completion | Manual pause | External change | Connection loss |
|---|---|---|---|---|
| `isFinalTrackInAlbum` (already exists, `PlaybackRequestTracking.swift:118`) | true | could be any track | n/a | n/a |
| `context.uri` still == album | yes | yes | **no** (already handled by `playbackSyncOutcome`) | fetch simply fails/throws |
| `is_playing` | false | false | — | — |
| `progress_ms` vs. last track's `durationMs` | at/near duration | **anywhere** | — | — |

The only new discriminating signal is **last track + paused + reported position within a small tolerance of that track's own duration** (e.g. within the existing `syncTrackEndBufferSeconds` ballpark already used for sync-cadence timing, `PlaybackManager.swift:295`). A manual pause mid-last-track reports `is_playing: false` with `progress_ms` well short of the duration — distinguishable. A manual pause that happens to land in the last second or two of the final track is a genuine, accepted ambiguity (edge case, not resolvable without more Spotify-side signal than exists). Connection loss/transient fetch failure already degrades gracefully today (`performScheduledSync`'s catch blocks leave the last confirmed state untouched) and would simply delay completion detection until the next successful poll — no change needed there.

**Recommendation:** introduce a small pure function, analogous to `playbackSyncOutcome`, e.g. `albumCompletionOutcome(isFinalTrack:isPlaying:progressMs:trackDurationMs:tolerance:) -> Bool`, consumed only from `performScheduledSync`'s existing reconcile branch — no new polling, no new endpoint.

### 1e. Can completion be enforced while backgrounded/suspended?
**No**, and this should not be attempted. Vinyl declares no `UIBackgroundModes` in `Info.plist` (confirmed — none present), and per Apple's documented lifecycle (`ScenePhase.background`: "do as little as possible... expect an app that enters background to terminate"), a backgrounded Vinyl gets no reliable execution time to poll or react. This is already reflected in the existing design: `PlaybackManager.handleScenePhaseChange(.background)` calls `stopSyncLoop()` outright — synchronization (and therefore completion detection) is **only evaluated while Vinyl is foregrounded**, and picks up again via `restartSyncLoop(runImmediately: true)` on the next `.active` transition. Completion that happens while Vinyl is backgrounded will simply be detected the next time the user reopens Vinyl — this is consistent with the existing "no background polling or keepalive" principle (Phase 04B.2c) and should remain unchanged.

---

## 2. Completed album state

### Current gap
`AlbumPlaybackStatus`/`NowPlayingDisplayState` (`PlaybackManager.swift:146–180`) have no `.completed` case. `AlbumProgressDisplay` (`AlbumPlaybackTimeline.swift`) has no notion of 100%-and-stopped vs. 100%-and-still-playing-last-track. Today, a naturally completed album would just continue showing `.confirmed(info)` with `isPlaying == false` and whatever `progress_ms` Spotify last reported — visually indistinguishable from "paused partway through the last track."

### A real, pre-existing bug this surfaces
`PlaybackManager.playAlbum`'s replay guard (`PlaybackManager.swift:448–466`):
```swift
guard externalPlayback != nil || !isReplayOfConfirmedAlbum(...) else { return ... }
```
This guard exists to stop "Play Album" from restarting an album that's already mid-playback. But it does **not** distinguish "already playing, don't restart" from "finished, restart from track 1" — both have `externalPlayback == nil` and a matching `albumURI`. **As written today, tapping "Play Album" again on a just-completed album is silently swallowed as a no-op.** There is currently no way to replay a completed album at all except pausing/resuming (which just resumes at the end) or navigating away and back (which doesn't reset position either, since Spotify itself hasn't moved). This is the concrete reason section 2 needs a `.completed` status, not just cosmetic polish.

### Recommended design
1. Add `case completed(NowPlayingAlbumInfo)` to `AlbumPlaybackStatus`, set by the same reconciliation path that would detect natural completion (1d) — reusing `lastConfirmedInfo`'s already-retained artwork/title/artist (satisfies "retaining completed album artwork and metadata" for free, since `lastConfirmedInfo` already never clears on its own).
2. `AlbumProgressDisplay`/`VinylAlbumProgressView` need no math changes — `normalizedProgress` is already clamped to `1.0` at the final track's full duration (`albumPlaybackProgress`, `AlbumPlaybackTimeline.swift:113–115`); a completed album already renders a full bar. Only `NowPlayingView` needs a new `.completed` display branch (e.g. "Album Complete" label instead of "Paused on Spotify").
3. **Replay action**: add an explicit `replayAlbum()` entry point on `PlaybackManager`, distinct from `playAlbum`, that bypasses `isReplayOfConfirmedAlbum` specifically when `status` is `.completed` (never when merely paused mid-album — that distinction is exactly what the new state buys you). It reuses `lastRequestContext` already in hand, so it needs no re-fetch of tracks/artwork — just re-issues `startAlbumPlayback` with `offset.position: 0`, same as today's initial play.
4. Now Playing's "Play Album" button (or a new "Replay" button if preferred, TBD in planning) wires to `replayAlbum()` when `status == .completed`, and to the existing `playAlbum` otherwise.

---

## 3. Application lifecycle

### 3a. Continuing playback while backgrounded/locked
**Already true today, and requires no new code.** This is the single most important architectural fact for this section: **audio does not play inside Vinyl's process.** Vinyl is a Web API/App Remote *controller* — actual playback happens inside the separate Spotify app (or a Spotify Connect speaker/device) entirely independent of Vinyl's own process lifecycle. Backgrounding or locking the device stops *Vinyl's own* execution (per `ScenePhase.background`/`applicationDidEnterBackground` docs), but has no bearing on Spotify's own playback, which is exactly why Vinyl declares no `UIBackgroundModes` and why `SpotifyAppRemoteManager.handleScenePhaseChange(.background)` deliberately disconnects its control-plane connection (per the SDK's documented lifecycle guidance) without needing to pause anything. This should be **verified**, not assumed — see required tests below — but no implementation work is indicated.

### 3b. Pausing Spotify on explicit force-close
**Unsupported — do not attempt.** Force-quitting an app from the iOS App Switcher does not give the app any execution window: there is no reliable, documented delegate callback distinguishing "user swiped the app away" from any other termination path, and Apple's own guidance (`applicationWillTerminate(_:)`, `ScenePhase.background`'s "can precede termination... do any cleanup work immediately upon entering this state") only promises a chance to act **on the preceding backgrounding transition**, not on the force-quit event itself — and even that has an ~5-second budget historically reserved for local cleanup (closing files, releasing locks), not guaranteed for a network round-trip to Spotify's pause endpoint. Proposing a "pause on force-close" feature would require exactly the kind of background keepalive/undocumented-behavior reliance this ticket's constraints explicitly rule out. **Recommend explicitly deciding not to build this**, rather than leaving it open.

### 3c. Distinguishing normal backgrounding from termination
iOS gives no symmetric "the app was just force-killed" signal to detect on the *next* launch either — `ScenePhase` has only `.active`/`.inactive`/`.background`, no `.terminated`. The only locally-observable proxy: whether `PlaybackManager`'s in-memory state survived. A warm resume (background→active without the process dying) preserves `lastConfirmedInfo`/`currentRequestID`/`lastRequestContext` untouched — already handled correctly today (`handleScenePhaseChange(.active)` → `restartSyncLoop(runImmediately: true)`). A **cold launch** (after suspension-then-jetsam-kill, explicit force-quit, device reboot, or a plain app update) always re-runs `MyApp.init()` from scratch: `PlaybackManager.status == .idle`, `lastConfirmedInfo == nil`. This is a reliable enough signal in practice — Vinyl doesn't need to tell *which* kind of termination occurred, only that it's starting fresh.

### 3d. Reconciling actual Spotify state on reopen
**This is a genuine, currently-unfilled gap.** Today, `VinylRootRouter`/`MyApp` perform zero playback reconciliation on cold launch — `Now Playing` shows `.empty` until the user starts something new, even if Spotify is, in fact, still playing the same album Vinyl started an hour ago. Nothing fetches `GET /me/player` at startup. This is architecturally easy to close without violating any constraint:
- One-shot `fetchCurrentPlaybackState()` call, gated behind `authManager.state == .connected` (reuse `VinylRootRouter`'s existing `.task`), **not** a new poll loop.
- If Spotify reports a context whose URI resolves to a locally cached `CachedAlbum` (via `CollectionRepository.fetchAlbums(accountID:)` filtered by parsed album ID, or a small new single-album accessor) *and* its tracks are cached (`fetchTracks(accountID:albumID:)` already exists and returns full ordering), rebuild a `PlaybackRequestContext`/`NowPlayingAlbumInfo` and set `status = .confirmed(...)` — restoring full album-level progress, boundary markers, and controls with **zero additional Spotify API requests beyond the one state fetch**, honoring the "no additional Spotify API requests" constraint for steady-state (this is a one-time startup reconciliation, not recurring).
- If the reported context doesn't resolve to any cached album (playlist, another app's session, a track Vinyl never initiated), fall back to the existing `.external`/`.empty` states — no fabrication.

---

## 4. Supported / Partially Supported / Unsupported summary

| Capability | Status |
|---|---|
| Constrain playback to album context at start (shuffle/repeat off, context+offset) | **Supported** — already implemented |
| Detect drift to an external context (autoplay-driven or manual) | **Supported** — already implemented (`playbackSyncOutcome`) |
| Disable user's Autoplay/Smart Shuffle via API | **Unsupported** — no Spotify API exists for this, confirmed via community/official sources |
| Detect natural last-track completion (autoplay off) | **Partially supported** — derivable from existing fields, needs new pure logic, not yet implemented |
| Retain completed album artwork/metadata, show 100% timeline | **Supported with no math changes** — `lastConfirmedInfo` retention and progress clamping already do this; needs a `.completed` state + UI branch |
| Replay a completed album from track 1 | **Currently blocked by an existing guard** — needs the `.completed` distinction described in §2 |
| Continue Spotify playback while Vinyl is backgrounded/locked | **Supported already**, by architecture (Vinyl isn't the audio engine) — needs device verification, not code |
| Pause Spotify on Vinyl force-quit | **Unsupported** — no reliable execution window exists; recommend explicitly declining this |
| Reconcile Spotify state on cold launch | **Not yet implemented, but straightforward** — one-shot fetch + existing cache lookups |

---

## 5. Risks and unresolved questions

1. **End-of-album device behavior is undocumented by Spotify.** Whether `progress_ms`/`context` behave exactly as assumed (stop in place vs. reset to 0 vs. briefly report a stale track) when autoplay is off is inferred, not confirmed — needs physical-device testing before the completion heuristic's tolerance values are finalized.
2. **Devices vary.** Spotify Connect behavior at context-end may differ between the Spotify iOS app itself, a desktop client, and third-party Connect speakers — Vinyl can only observe whatever `GET /me/player` reports from whichever device is active, and that behavior is vendor-dependent for hardware speakers.
3. **Autoplay-on users will never see a clean "Album Complete" state** — Spotify will have already moved to different content by the time Vinyl's next poll lands. This should be set as explicit, accepted scope (the "Playing Elsewhere" fallback already covers it reasonably).
4. **A pause in the final 1–2 seconds of the last track is ambiguous** between "manual pause" and "natural completion" with the position-tolerance heuristic — low-stakes (worst case: briefly shows one wrong label), but worth documenting as a known limitation rather than over-engineering a fix.
5. **Cold-launch reconciliation's album lookup assumes the album is still in the local SwiftData cache** — if the user had, e.g., unfollowed/removed the artist since Spotify started playing it, reconciliation degrades to `.external`/`.empty`; acceptable, but worth a test case.

---

## 6. Required physical-device feasibility tests (before implementation)

1. Play an album with Autoplay **off** in the Spotify app settings; let it reach its last track; observe `GET /me/player`'s exact `is_playing`/`progress_ms`/`context` values once it ends, both immediately and a full sync interval later.
2. Repeat with Autoplay **on**; confirm `context.uri` actually changes (and to what kind of context) once the album ends.
3. Manually pause with ~1–2 seconds left in the final track; confirm it's distinguishable (or isn't) from true completion under the proposed tolerance.
4. Start an album, background Vinyl (lock the device), confirm via a second device/Spotify's own UI that audio keeps playing uninterrupted, then reopen Vinyl and confirm synchronization resumes correctly.
5. Force-quit Vinyl mid-playback from the App Switcher; confirm (a) Spotify audio is unaffected, (b) relaunching Vinyl cold-starts cleanly, (c) the proposed cold-launch reconciliation correctly rediscovers the still-playing album.
6. Tap "Play Album" again immediately after natural completion today (pre-fix), to confirm the no-op bug described in §2 actually reproduces as predicted.
7. Test cold-launch reconciliation against a context Vinyl didn't start (e.g. a playlist played directly in Spotify) to confirm it correctly falls back rather than misattributing.

---

## 7. Proposed incremental tickets

1. **04B.2e.2 — Natural completion detection (pure logic + tests).** Add `albumCompletionOutcome`-style pure function to `PlaybackRequestTracking.swift`, wire into `performScheduledSync`'s reconciliation branch only. No UI changes.
2. **04B.2e.3 — `.completed` status + Now Playing display + replay.** Add `AlbumPlaybackStatus.completed`, update `NowPlayingDisplayState`/`NowPlayingView`, add `PlaybackManager.replayAlbum()` bypassing the replay guard only from `.completed`. Fixes the existing no-op replay bug.
3. **04B.2e.4 — Cold-launch playback reconciliation.** One-shot `fetchCurrentPlaybackState()` + `CollectionRepository` lookup wired into `VinylRootRouter`/`MyApp` startup, gated on auth being connected.
4. **04B.2e.5 (optional, UX polish) — Distinguish "autoplay carried on" from generic "Playing Elsewhere."** Only after 1–3 are device-validated; detect that external playback began immediately after this album's completion and adjust copy accordingly. Lowest priority, cosmetic only.

Explicitly **not** proposed: any force-quit pause mechanism, any Autoplay/Smart Shuffle control, any background polling/keepalive — all confirmed unsupported or against this ticket's constraints.
