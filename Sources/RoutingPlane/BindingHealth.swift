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
    /// Reserves the binding for one attempt. Returns `false` if it may not be used now.
    /// When it returns `true` for a probe, it marks the probe in flight.
    mutating func beginAttempt(on binding: ModelBinding, at now: Date) -> Bool
    mutating func record(_ outcome: AttemptOutcome, for binding: ModelBinding, at now: Date)
    /// Forgets per-binding state for bindings that are no longer in the routing table.
    mutating func retain(only bindingIDs: Set<BindingID>)
}

/// Circuit breakers per binding, plus a process-wide set of retired models.
///
/// - A transient failure counts toward the breaker. At `failureThreshold` consecutive failures it opens
///   for an exponentially growing cool-down with equal jitter (half fixed, half random), so a fleet of
///   phones doesn't retry in lockstep. A `Retry-After` opens it immediately for at least that long.
/// - After the cool-down exactly one request probes. Success closes the breaker; failure reopens it longer.
/// - `modelUnavailable` retires the *model*, so every binding using it is skipped.
/// - A plain rejection changes nothing. A rejection that a later candidate then served is evidence against
///   the binding; `quarantineThreshold` of them, with no success in between, quarantine it.
public struct BindingHealthBook: HealthTracking {
    struct Entry: Sendable, Equatable {
        var consecutiveFailures = 0
        var openUntil: Date?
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
        if let until = entry.openUntil {
            if now < until { return .coolingDown(until: until) }
            return entry.probeInFlight ? .probeInFlight : .probeAvailable
        }
        return .available
    }

    public mutating func beginAttempt(on binding: ModelBinding, at now: Date) -> Bool {
        switch availability(of: binding, at: now) {
        case .available:
            return true
        case .probeAvailable:
            entries[binding.id, default: Entry()].probeInFlight = true
            return true
        case .coolingDown, .probeInFlight, .quarantined, .modelRetired:
            return false
        }
    }

    public mutating func record(_ outcome: AttemptOutcome, for binding: ModelBinding, at now: Date) {
        var entry = entries[binding.id] ?? Entry()
        switch outcome {
        case .success:
            entry = Entry()
        case .transientFailure(let retryAfter):
            let wasProbing = entry.openUntil != nil
            entry.probeInFlight = false
            entry.consecutiveFailures = min(entry.consecutiveFailures + 1, 1_000)
            var cooldown: TimeInterval = 0
            if wasProbing || entry.consecutiveFailures >= configuration.failureThreshold {
                cooldown = nextCooldown(consecutiveFailures: entry.consecutiveFailures)
            }
            if let retryAfter, retryAfter.isFinite, retryAfter > 0 {
                cooldown = max(cooldown, min(retryAfter, configuration.maxRetryAfter))
            }
            if cooldown > 0 { entry.openUntil = now.addingTimeInterval(cooldown) }
        case .modelUnavailable:
            entry.probeInFlight = false
            if retiredModels.count < Self.maxRetiredModels { retiredModels.insert(binding.model) }
        case .rejected, .abandoned:
            entry.probeInFlight = false
        case .rejectionConfirmedByFallback:
            entry.confirmedRejections = min(entry.confirmedRejections + 1, 1_000)
        }
        entries[binding.id] = entry
    }

    public mutating func retain(only bindingIDs: Set<BindingID>) {
        entries = entries.filter { bindingIDs.contains($0.key) }
    }

    /// Equal jitter: half the ceiling is fixed, half is random, so the delay is never near zero.
    private mutating func nextCooldown(consecutiveFailures: Int) -> TimeInterval {
        let exponent = Double(min(max(consecutiveFailures - configuration.failureThreshold, 0), 20))
        let ceiling = min(configuration.maxCooldown, configuration.baseCooldown * pow(2, exponent))
        let unit = random.nextUnit()
        let jitter = unit.isFinite ? min(max(unit, 0), 1) : 0.5
        return ceiling / 2 + ceiling / 2 * jitter
    }
}
