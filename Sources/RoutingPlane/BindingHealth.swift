import Foundation

/// Whether a binding may take a request right now.
public enum BindingAvailability: Sendable, Equatable {
    case available
    /// The cool-down has passed; the next request is the single probe that decides whether to close the breaker.
    case probeAvailable
    case coolingDown(until: Date)
    /// Another request is already probing this binding.
    case probeInFlight
    /// Rejected requests that a later candidate then served; the binding itself is at fault.
    case quarantined
    /// The model behind this binding is gone.
    case modelRetired

    /// `true` for states that last until the routing table drops the binding (or the process ends).
    public var isPermanent: Bool { self == .quarantined || self == .modelRetired }
}

/// What ``HealthTracking/beginAttempt(on:at:)`` granted. The router hands it back with the outcome, so the
/// tracker can tell the half-open probe apart from an ordinary attempt that started before the breaker opened.
public enum AttemptReservation: Sendable, Equatable {
    /// An ordinary attempt on a closed breaker.
    case normal
    /// The single attempt allowed after a cool-down. Only its outcome closes or reopens the breaker.
    case probe
}

/// What happened when the router used a binding.
public enum AttemptOutcome: Sendable, Equatable {
    case success
    case transientFailure(retryAfter: TimeInterval?)
    case modelUnavailable
    case rejected
    /// Recorded after the fact: this binding rejected a request that a later candidate served.
    case rejectionConfirmedByFallback
    /// The attempt ended without a verdict (cancelled, or a fatal error unrelated to the binding).
    case abandoned
}

public struct BreakerConfiguration: Sendable, Equatable {
    /// Consecutive transient failures that open the breaker.
    public let failureThreshold: Int
    public let baseCooldown: TimeInterval
    public let maxCooldown: TimeInterval
    /// The longest `Retry-After` the client will honour, so one bad header can't park a binding for days.
    public let maxRetryAfter: TimeInterval
    /// Confirmed rejections that quarantine a binding.
    public let quarantineThreshold: Int

    /// Out-of-range values are clamped rather than trapping.
    public init(
        failureThreshold: Int = 3,
        baseCooldown: TimeInterval = 2,
        maxCooldown: TimeInterval = 120,
        maxRetryAfter: TimeInterval = 600,
        quarantineThreshold: Int = 2
    ) {
        self.failureThreshold = max(1, failureThreshold)
        self.baseCooldown = baseCooldown.isFinite ? max(0.1, baseCooldown) : 2
        self.maxCooldown = maxCooldown.isFinite ? max(self.baseCooldown, maxCooldown) : 120
        self.maxRetryAfter = maxRetryAfter.isFinite ? max(0, maxRetryAfter) : 600
        self.quarantineThreshold = max(1, quarantineThreshold)
    }
}

/// The router's memory of how each binding has behaved. Injectable so a different breaker policy
/// can be swapped in (and so tests can check the router against a deliberately broken one).
public protocol HealthTracking: Sendable {
    func availability(of binding: ModelBinding, at now: Date) -> BindingAvailability
    /// Reserves the binding for one attempt, or returns `nil` if it may not be used now.
    /// Returning `.probe` marks the probe in flight until its outcome is recorded.
    mutating func beginAttempt(on binding: ModelBinding, at now: Date) -> AttemptReservation?
    /// Records an attempt's outcome. `reservation` is what `beginAttempt` returned for that attempt
    /// (`.normal` for `rejectionConfirmedByFallback`, which is recorded after the fact).
    mutating func record(_ outcome: AttemptOutcome, for binding: ModelBinding, reservation: AttemptReservation, at now: Date)
    /// Forgets per-binding state for bindings that are no longer in the routing table.
    mutating func retain(only bindingIDs: Set<BindingID>)
}

/// Circuit breakers per binding, plus a process-wide set of retired models.
///
/// - A transient failure counts toward the breaker. At `failureThreshold` consecutive failures it opens.
///   Each failed probe reopens it with the cool-down ceiling doubled, and the cool-down uses equal jitter
///   (half fixed, half random), so a fleet of phones doesn't retry in lockstep. A `Retry-After` opens it
///   immediately for at least that long, and also sets a server hold that neither a late success nor a later
///   probe failure ends; only its expiry does. Under an injected wall clock, a backwards jump that puts the
///   deadline more than a minute beyond the longest one the book can record makes it ignored until the next
///   recorded outcome clears it (see `pending(_:at:)`).
/// - After the cool-down exactly one request probes. Only the probe's own outcome clears the probe slot or
///   reopens the breaker for longer. A late result from an attempt that started before the breaker opened
///   never frees the probe slot and never raises the backoff ceiling. A `Retry-After` it carries is still
///   honoured, and a later probe failure never shortens that window. A late success closes the breaker,
///   because it is evidence, but the outstanding probe keeps its slot until its own outcome is recorded.
/// - `modelUnavailable` retires the *model*, so every binding using it is skipped.
/// - A plain rejection changes nothing. A rejection that a later candidate then served is evidence against
///   the binding; `quarantineThreshold` of them, with no success in between, quarantine it.
public struct BindingHealthBook: HealthTracking {
    struct Entry: Sendable, Equatable {
        var consecutiveFailures = 0
        /// How many times the breaker has opened (first opening plus each failed probe) since the last success.
        /// Only this drives the cool-down length, so late results from a burst can't lengthen it.
        var openings = 0
        var openUntil: Date?
        /// The latest `Retry-After` deadline. Survives a late success, which closes the breaker but must not
        /// send traffic back before the server allowed it.
        var serverHoldUntil: Date?
        var probeInFlight = false
        var confirmedRejections = 0
    }

    /// Retired models are bounded by what tables can name; this cap is a backstop, not a policy.
    static let maxRetiredModels = 1_024

    public let configuration: BreakerConfiguration
    private var random: any RandomSource
    private var entries: [BindingID: Entry] = [:]
    public private(set) var retiredModels: Set<String> = []

    public init(configuration: BreakerConfiguration = BreakerConfiguration(), random: any RandomSource = SystemRandomSource()) {
        self.configuration = configuration
        self.random = random
    }

    public func availability(of binding: ModelBinding, at now: Date) -> BindingAvailability {
        if retiredModels.contains(binding.model) { return .modelRetired }
        let entry = entries[binding.id] ?? Entry()
        if entry.confirmedRejections >= configuration.quarantineThreshold { return .quarantined }
        let openUntil = pending(entry.openUntil, at: now)
        if let hold = pending(entry.serverHoldUntil, at: now) {
            return .coolingDown(until: max(openUntil ?? hold, hold))
        }
        if entry.openUntil != nil {
            if let until = openUntil { return .coolingDown(until: until) }
            return entry.probeInFlight ? .probeInFlight : .probeAvailable
        }
        return .available
    }

    public mutating func beginAttempt(on binding: ModelBinding, at now: Date) -> AttemptReservation? {
        switch availability(of: binding, at: now) {
        case .available:
            return .normal
        case .probeAvailable:
            entries[binding.id, default: Entry()].probeInFlight = true
            return .probe
        case .coolingDown, .probeInFlight, .quarantined, .modelRetired:
            return nil
        }
    }

    public mutating func record(
        _ outcome: AttemptOutcome,
        for binding: ModelBinding,
        reservation: AttemptReservation,
        at now: Date
    ) {
        var entry = entries[binding.id] ?? Entry()
        // Normalise deadlines a backwards clock jump pushed beyond any cap, so new deadlines aren't folded into them.
        if let open = entry.openUntil, open > now, pending(open, at: now) == nil { entry.openUntil = now }
        if entry.serverHoldUntil != nil, pending(entry.serverHoldUntil, at: now) == nil { entry.serverHoldUntil = nil }
        let isProbe = reservation == .probe
        if isProbe { entry.probeInFlight = false }
        switch outcome {
        case .success:
            // A success closes the breaker. If it is a late ordinary result while a probe is still out, that probe
            // keeps its slot: otherwise it could return in a later cycle and clear the next probe's slot.
            // A server's Retry-After also outlives a late success: only time ends it.
            let outstandingProbe = entry.probeInFlight
            let hold = pending(entry.serverHoldUntil, at: now)
            entry = Entry()
            entry.probeInFlight = outstandingProbe
            entry.serverHoldUntil = hold
        case .transientFailure(let retryAfter):
            entry.consecutiveFailures = min(entry.consecutiveFailures + 1, 1_000)
            if isProbe || (entry.openUntil == nil && entry.consecutiveFailures >= configuration.failureThreshold) {
                entry.openings = min(entry.openings + 1, 1_000)
                let reopenAt = now.addingTimeInterval(nextCooldown(openings: entry.openings))
                // Never shorten a window the server asked for (a Retry-After recorded while the probe was out).
                entry.openUntil = max(entry.openUntil ?? reopenAt, reopenAt)
            }
            // A cap of 0 means "ignore Retry-After"; it must not turn into an instant half-open breaker.
            if let retryAfter, retryAfter.isFinite, min(retryAfter, configuration.maxRetryAfter) > 0 {
                let serverSays = now.addingTimeInterval(min(retryAfter, configuration.maxRetryAfter))
                entry.openUntil = max(entry.openUntil ?? serverSays, serverSays)
                entry.serverHoldUntil = max(entry.serverHoldUntil ?? serverSays, serverSays)
            }
        case .modelUnavailable:
            if retiredModels.count < Self.maxRetiredModels { retiredModels.insert(binding.model) }
        case .rejected, .abandoned:
            break
        case .rejectionConfirmedByFallback:
            entry.confirmedRejections = min(entry.confirmedRejections + 1, 1_000)
        }
        entries[binding.id] = entry
    }

    /// A deadline that is still in the future, or `nil` once it has passed.
    ///
    /// A fallback for callers who drive the book with a wall clock (``ModelRouter`` uses ``MonotonicClock`` by
    /// default, which can't jump). No deadline is ever recorded further ahead than `max(maxCooldown,
    /// maxRetryAfter)`. While one lies more than `clockSlack` beyond that, the wall clock must have jumped
    /// backwards, so it is ignored rather than parking the binding. The next outcome recorded for the binding
    /// clears it. If none is recorded before the clock catches up, the stale deadline applies again for at most
    /// that bound plus `clockSlack`. The slack keeps a small clock step (NTP) from erasing a hold recorded right at the cap.
    private func pending(_ deadline: Date?, at now: Date) -> Date? {
        guard let deadline, now < deadline else { return nil }
        let bound = max(configuration.maxCooldown, configuration.maxRetryAfter) + Self.clockSlack
        return deadline.timeIntervalSince(now) > bound ? nil : deadline
    }

    /// How far a backwards clock step may go before a recorded deadline is treated as a jump artefact.
    static let clockSlack: TimeInterval = 60

    public mutating func retain(only bindingIDs: Set<BindingID>) {
        entries = entries.filter { bindingIDs.contains($0.key) }
    }

    /// Equal jitter: half the ceiling is fixed, half is random, so the delay is never near zero.
    /// The ceiling is `baseCooldown × 2^(openings − 1)`, capped at `maxCooldown`.
    private mutating func nextCooldown(openings: Int) -> TimeInterval {
        let exponent = Double(min(max(openings - 1, 0), 20))
        let ceiling = min(configuration.maxCooldown, configuration.baseCooldown * pow(2, exponent))
        let unit = random.nextUnit()
        let jitter = unit.isFinite ? min(max(unit, 0), 1) : 0.5
        return ceiling / 2 + ceiling / 2 * jitter
    }
}
