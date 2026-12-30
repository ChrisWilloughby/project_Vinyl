# Phase 04B.2e.1b — Investigation Report: End-of-Album Reconciliation

Physical-device testing (Phase 04B.2e.1a's diagnostics) surfaced behavior that contradicts the assumptions in the Phase 04B.2e.1 investigation report. This ticket traces the actual code paths involved, corrects those assumptions, and extends the DEBUG diagnostics so the next physical-device session can confirm or refute the hypotheses below. No production behavior was changed.

---

## 1. Empty playback responses — traced, not assumed

**Verified (by direct code trace, `SpotifyAPIClient.send`, lines 216–218):**

```swift
switch httpResponse.statusCode {
case 200..<300:
    return httpResponse.statusCode == 204 ? nil : data
```

`getOptional`'s `nil` — and therefore `SpotifyService.fetchCurrentPlaybackState()`'s `nil`, and therefore `performScheduledSync`'s `guard let state else { ... }` branch — is produced **exclusively by HTTP 204**. Every other condition takes a different, already-distinct path:

| Condition | Code path | Reaches `guard let state else`? |
|---|---|---|
| HTTP 204 | `send` returns `nil` | **Yes — the only way in** |
| HTTP 200, `context`/`item` null or absent | `send` returns `data`; `JSONDecoder` decodes successfully with those fields `nil` (Swift's `Decodable` doesn't distinguish "key absent" from "value null" — both become `nil` via the synthesized `decodeIfPresent`, which is expected, unavoidable behavior, not a bug) | No — reaches the `.sample` branch with a non-nil `state` whose `context`/`item` happen to be `nil` |
| Unsupported playback item type (podcast episode, ad, `"unknown"`) | Decodes fine structurally (`id`/`name`/`duration_ms` are generic enough); semantically the track won't match the cached album listing | No — reaches `.sample`; `currently_playing_type` wasn't even decoded before this ticket (see §4) |
| Decoding failure (malformed/unexpected JSON shape) | `SpotifyAPIClient.decode` throws `.decodingFailed` | No — caught by `performScheduledSync`'s generic `catch` |
| 401 (after one retry), 403, 404 (non-device), 429, network error | Each throws its own typed `SpotifyAPIError` | No — caught by `catch SpotifyAPIError.rateLimitCooldown` or the generic `catch` |

**Conclusion for Test A and Test B:** since the transcript showed `"Scheduled sync: no playback state reported"` / `"ALBUM-COMPLETION-SYNC — empty playback response"` — and *not* the rate-limit log line or the generic failure log line — the empty responses in both tests were, by elimination, genuine **HTTP 204s**, not a decoding failure, not an auth/network/rate-limit failure. This is a traced conclusion, not a guess.

**What a 204 does and doesn't mean (per Spotify's own documented semantics for this endpoint): "no active player session for this account right now" — not "paused" and not "is_playing: false with the session otherwise intact."** The Phase 04B.2e.1 report's assumption — that natural completion would look like `is_playing: false`, `context` still the album, `progress_ms` near the final track's duration — is **contradicted by Test A**: the actual observed behavior is a full 204, with no `is_playing`/`context`/`progress_ms` to even inspect. Any future completion heuristic keyed on "is_playing false + position near duration" would **never fire** for this device/account configuration, because that intermediate state apparently isn't what gets reported (or is too transient to be caught by a 10–30s poll).

**Per the ticket's explicit instruction, "do not assume an empty response proves playback has stopped"** — Test B is the concrete reason why: the user audibly confirmed Spotify was still playing (different) music, yet `/me/player` kept returning 204. This means a 204 is **not a reliable, standalone signal that nothing is playing** — it may just mean the Web API's notion of "active device" has, for some reason, stopped reflecting a session that is, in fact, still producing audio. **This is a verified, reproducible symptom; its root cause is not verified** (see §5, unresolved questions) — candidates include an account/session-level Spotify Connect quirk during an autoplay-driven context handoff, a propagation delay in Spotify's own device-tracking, or something specific to whichever playback surface (Spotify app foregrounded/backgrounded vs. a Connect receiver) produced the audio in that test. None of these can be distinguished further without additional live Spotify API calls, which this ticket's constraints rule out.

---

## 2. External playback detection — traced

**`playbackSyncOutcome` (`PlaybackRequestTracking.swift`) relies exclusively on `context.uri`:**

```swift
func playbackSyncOutcome(currentAlbumURI: String, reportedContextURI: String?, reportedTrackTitle: String?, isPlaying: Bool) -> PlaybackSyncOutcome {
    if let reportedContextURI, normalizedSpotifyURI(reportedContextURI) == normalizedSpotifyURI(currentAlbumURI) {
        return .reconcileWithinAlbum
    }
    guard isPlaying else { return .ignore }
    return .markExternal(contextURI: reportedContextURI, trackTitle: reportedTrackTitle, isPlaying: true)
}
```

It never inspects the reported track's own ID or album identity — and, **verified**, it couldn't have: before this ticket, `SpotifyPlaybackItem` didn't decode the track's embedded `album` object at all (only `id`/`name`/`duration_ms`). The Web API scheduled-sync path has **no visibility into "what album does the currently-playing track belong to"** — only "what context was this session started from." (The App Remote SDK path is different and already *does* capture this, via `SPTAppRemotePlayerState.track.album.uri` in `SpotifyAppRemoteManager.handlePlayerState` — but that path is unrelated to scheduled Web API sync and isn't used for ongoing reconciliation.)

**Critically, `playbackSyncOutcome` is never reached at all once polls start returning 204** — `performScheduledSync`'s `guard let state else { ...; return }` returns before the function is ever called. This is the **verified, complete root cause of Test B's reported symptom**: it is not that `playbackSyncOutcome` misclassified the new album/artist as still-within-album — it's that the function was **never invoked again** once 204s began, so nothing ever told `PlaybackManager` that Spotify had moved on. `lastConfirmedInfo` (and therefore the artwork/title Now Playing displays) simply froze at whatever it last was.

**Can stale album metadata incorrectly remain associated with a new playback position? Verified: yes, by construction.** `lastConfirmedInfo` is `private(set)` and only ever updated by `applyReconciledState`/`confirmWebAPIPlayback`/`executeControl`'s reconciliation — all of which require a non-204 response. There is no timeout, no "assume stale after N empty responses" mechanism, and no explicit confirmation that a mismatched/absent context when `isPlaying == false` means anything — `playbackSyncOutcome`'s `.ignore` case (not playing, context absent/mismatched) deliberately leaves the prior state untouched, which is correct for a transient pause but provides no distinction from an album that will never report again.

---

## 3. Timeline "restart" behavior — hypothesis, clearly labeled

**What's verified by code trace:** `playbackPositionAnchor`'s `timestamp` (`lastKnownPlaybackTimestamp`) only advances when `status` becomes freshly `.confirmed` — which, per §1/§2, stops happening once 204s begin. `VinylAlbumProgressView`'s local per-second projection (`projectedPlaybackPositionMs`) continues to run forward from that **frozen** anchor using live wall-clock time, but it is **clamped** to the last known `trackDurationMs` (`AlbumPlaybackTimeline.swift`'s `min(projectedMs, Double(trackDurationMs))`). Taken alone, this predicts the UI should *freeze at 100%*, not visually restart — which doesn't match the reported observation.

**Hypothesis (not verified from a captured log in this ticket — flagged explicitly as unconfirmed):** Spotify Connect is known, anecdotally, to briefly report an intermediate, ambiguous state right at a context/track boundary — e.g. `progress_ms` resetting toward 0 while `is_playing` is still `true` and `context`/`item` haven't yet rolled over to the new content. If a scheduled-sync poll happened to land during that exact window, it would receive a **non-204, structurally valid** `state` whose `context.uri` still matched the confirmed album (because Spotify hadn't yet switched), with `progress_ms` near 0. `playbackSyncOutcome` would classify this as `.reconcileWithinAlbum` (context matches — it has no other check), and `applyReconciledState`/`reconciledNowPlayingInfo` would apply it at face value — **there is no monotonicity or sanity check anywhere in this path that would reject a reported position that regresses relative to the previously confirmed one for what appears to be the same context.** That absence *is* a verified gap (confirmed by reading `reconciledNowPlayingInfo` and `applyReconciledState` in full — neither compares old vs. new position), even though whether it actually fired during the observed test is a hypothesis, not a confirmed fact.

**Distinguishing verified vs. hypothesis for §3, explicitly:**
- **Verified:** the local timeline, left alone, clamps rather than restarts.
- **Verified:** nothing in the reconciliation path would reject or even flag a regressed position for a context-matching report.
- **Hypothesis:** a transient Spotify-reported position reset at the context boundary is what actually produced the observed "restart" — plausible and consistent with every verified fact above, but not confirmed by a captured diagnostic sample in this ticket. The new diagnostics in §4 (specifically `ALBUM-RECONCILIATION`'s `previousPositionMs`/`resultingPositionMs`) are designed to catch this directly if it recurs.

---

## 4. DEBUG diagnostics added (this ticket)

**`SpotifyModels.swift`** — purely additive decoding, zero new requests (these fields are already present in the same `/me/player` response body, just previously discarded):
- `SpotifyPlaybackItem.album: SpotifyPlaybackItemAlbum?` (new nested type, `id`/`name`) — the track's *own* album, distinct from the playback *context*.
- `SpotifyPlaybackItem.artists: [SpotifySimplifiedArtist]?`.
- `SpotifyPlaybackState.currentlyPlayingType: String?` (`currently_playing_type` — `"track"`/`"episode"`/`"ad"`/`"unknown"`).

No production code reads any of these three new fields — confirmed no other call site references them; they exist solely for the diagnostic logger below.

**`PlaybackManager.swift`:**
- `AlbumCompletionDiagnosticSnapshot` extended with `httpStatus`, `trackTitle`, `reportedAlbumID`, `reportedAlbumTitle`, `reportedArtist`, `currentlyPlayingType` — every field the ticket asked for, read from `service.lastHTTPStatusCode` (an existing, already-populated property — no new request) and the newly-decoded model fields above.
- Every `logAlbumCompletionDiagnostics` call site now threads through `httpStatus`, explicitly labeling the rate-limit case as "no request sent" (since the client's cooldown gate short-circuits before dispatch, so `lastHTTPStatusCode` there would be stale from an earlier request, not this event — logged accurately rather than misleadingly).
- New `logAlbumReconciliationDecision(_:previousPositionMs:resultingPositionMs:)`, called once per scheduled-sync tick immediately after `playbackSyncOutcome` resolves, logging which of `.reconcileWithinAlbum` / `.markExternal` / `.ignore` fired, a one-line plain-English reason, and the confirmed playback position immediately before and after — this is what will catch §3's hypothesis directly if a position regression recurs.
- All of this is `#if DEBUG`-gated (types, stored properties, every call site) and compiles out entirely in RELEASE, matching this codebase's existing instrumentation convention (`PerfLog`, `CollectionRepository`).
- **No tokens or account credentials are logged** — only playback-state fields (track/album IDs and titles, artist name, position, HTTP status) already visible to this account's own authorized session; this mirrors `SpotifyAPIClient`'s own existing redaction discipline (`sanitizedURLString`) elsewhere in the codebase.

---

## 5. Unresolved questions

1. **Why did Test B keep returning 204 while audio was audibly still playing?** Not determined — candidate explanations (a Connect-device-tracking quirk during the autoplay handoff, API propagation lag, or something specific to the exact playback surface) are plausible but unverified, and can't be narrowed further without additional live API calls this ticket's constraints exclude.
2. **Is the §3 "position reset at the boundary" hypothesis correct?** The new `ALBUM-RECONCILIATION` diagnostic should confirm or refute this on the next test pass — watch specifically for a `reconcileWithinAlbum` decision whose `resultingPositionMs` is *lower* than its `previousPositionMs`.
3. **Does a 204 ever eventually resolve back to a real state on its own** (i.e., is it transient/self-correcting after some delay), or does it persist until the user takes some action in the Spotify app directly? Phase 04B.2e.1a's existing cadence-respecting poll loop will keep trying at its normal interval; worth watching how long the 204 streak lasts in a future test.
4. **Does `currently_playing_type` ever report something other than `"track"`** during these transitions? Now decoded and logged — unconfirmed either way from this ticket's available transcripts.

---

## 6. Recommended corrective direction (for a future ticket — not implemented here)

- Any future natural-completion heuristic **must not assume a live `is_playing: false` sample is available to key off at all** — it needs to treat **"last known sample was final-track-playing, immediately followed by a 204"** as a first-class completion signal in its own right, not an edge case layered on top of a position/duration check.
- A 204 should likely be treated as **ambiguous-but-leaning-stopped** rather than authoritative either way, given Test B — any heuristic should probably still keep polling at the existing adaptive cadence through a streak of 204s (no new polling behavior needed — this falls out naturally from the existing loop) before concluding anything, rather than acting on the first 204 alone.
- Reconciliation should gain a monotonicity guard: a reported position for a context-matching track that regresses significantly from the last confirmed position for what's nominally "the same ongoing session" is itself a signal worth distinguishing (a genuine restart/repeat vs. a boundary artifact) rather than applied silently at face value.
- None of the above is implemented in this ticket, per its constraints (no completion heuristic, no production playback behavior changes).

---

## Verification

- All 136 existing tests pass unchanged (no production logic was touched — only additive, `#if DEBUG`-gated diagnostics and additive, unused-by-production-code model decoding).
- `Project Vinyl` builds successfully for the physical iPhone (`Chris_iPhone (2)`).
