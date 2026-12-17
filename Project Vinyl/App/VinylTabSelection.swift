import Observation

/// The app shell's current bottom-tab selection, lifted out of
/// `VinylAppShell` and shared via `.environment()` so that screens nested
/// deep inside one tab's own navigation stack (e.g. the Album Sleeve, inside
/// Collection) can switch the active tab themselves — e.g. jumping to Now
/// Playing after starting playback — without disturbing that tab's own
/// preserved navigation state.
@MainActor
@Observable
final class VinylTabSelection {
    var selection: String = "collection"
}
