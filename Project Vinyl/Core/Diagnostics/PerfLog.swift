import Foundation

/// DEBUG-only wall-clock timing helper for diagnosing startup and
/// navigation latency (session restoration, SwiftData reads, landing page
/// preparation, artist menu presentation). Purely additive instrumentation
/// — it has no effect on behavior and compiles out entirely in RELEASE.
enum PerfLog {
    static func begin() -> DispatchTime { .now() }

    static func elapsedMilliseconds(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }
}
