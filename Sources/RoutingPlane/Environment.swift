import Foundation

/// A source of the current time, injected so tests can control it. `SystemClock` is wall-clock time;
/// `MonotonicClock` never moves backwards.
public protocol RoutingClock: Sendable {
    func now() -> Date
}

public struct SystemClock: RoutingClock {
    public init() {}
    public func now() -> Date { Date() }
}

/// Time that never moves backwards, for breaker cool-downs and `Retry-After` holds.
///
/// The user or NTP can change the wall clock at any moment; `ContinuousClock` can't be changed and keeps
/// counting while the device sleeps. The dates it returns are anchored to the wall clock once, when the process
/// first uses this type, so they read as roughly real times (in a `SkipReason.coolingDown(until:)`, say) but
/// are only compared and subtracted inside the process, never persisted.
public struct MonotonicClock: RoutingClock {
    private static let origin = (instant: ContinuousClock.now, date: Date())

    public init() {}

    public func now() -> Date {
        let elapsed = ContinuousClock.now - Self.origin.instant
        let (seconds, attoseconds) = elapsed.components
        return Self.origin.date.addingTimeInterval(Double(seconds) + Double(attoseconds) / 1e18)
    }
}

/// A source of uniformly distributed values in `0..<1`, injected so jitter is testable.
public protocol RandomSource: Sendable {
    mutating func nextUnit() -> Double
}

public struct SystemRandomSource: RandomSource {
    public init() {}
    public mutating func nextUnit() -> Double { Double.random(in: 0..<1) }
}

/// A hash that is identical on every device, process and OS version.
///
/// Swift's `Hasher` is randomly seeded per process, so it must never decide rollout cohorts:
/// an install would change cohort on every launch.
public enum StableHash {
    /// 64-bit FNV-1a over the string's UTF-8 bytes.
    public static func fnv1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}

/// The app's identity as rollout rules see it.
public struct ClientContext: Sendable, Equatable {
    public let appVersion: AppVersion
    /// A random, app-generated identifier for this install. Never a user or device identifier.
    public let installID: String

    public init(appVersion: AppVersion, installID: String) {
        self.appVersion = appVersion
        self.installID = installID
    }

    /// This install's bucket, 0...99, for a rollout salt. Same inputs, same bucket, on any device.
    public func cohortBucket(salt: String) -> Int {
        // The remainder is below 100, so the conversion to Int cannot trap.
        Int(StableHash.fnv1a64("\(salt):\(installID)") % 100)
    }
}
