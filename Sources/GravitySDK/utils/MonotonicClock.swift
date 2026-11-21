import Foundation

/// Seconds on a clock that keeps running while the device sleeps and never jumps with the wall
/// clock (`CLOCK_MONOTONIC` on Darwin; `systemUptime` stops during sleep).
internal enum MonotonicClock {
    static func now() -> TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }
}
