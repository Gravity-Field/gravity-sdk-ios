import Foundation

/// Plausibility of wall-clock times, shared by the event queue and the WRIMP store.
internal enum WallClock {
    /// 2026-01-01T00:00Z. A device without a clock battery starts near 1970 until it syncs: a wall
    /// time before this is no time to stamp, clamp or compare creation times with (N7, N8, N9).
    static let minPlausible = Date(timeIntervalSince1970: 1_767_225_600)

    /// Whether `time` was read from a clock that was set.
    static func isPlausible(_ time: Date) -> Bool { time >= minPlausible }

    /// The stored time `stamp` made sense of at `time`, or nil when it needs no change. Nothing
    /// changes while the clock is not set: its `time` is no time to stamp or clamp with. Once it
    /// is, a missing stamp, one in the future or one from before the clock was set becomes `time`.
    static func restamped(_ stamp: Date?, at time: Date) -> Date? {
        guard isPlausible(time) else { return nil }
        guard let stamp, stamp <= time, isPlausible(stamp) else { return time }
        return nil
    }
}
