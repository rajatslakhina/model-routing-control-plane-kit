import Foundation

/// Why a candidate was left out of a plan.
public enum SkipReason: Sendable, Equatable {
    case appVersionBelowMinimum(AppVersion)
    case outsideRolloutCohort(bucket: Int, percent: Int)
    case modelRetired
    case quarantined
    case coolingDown(until: Date)
    case probeInFlight
}

public struct SkippedCandidate: Sendable, Equatable {
    public let binding: ModelBinding
    public let reason: SkipReason
}

/// The candidates the router will try for one request, in order, and why the others were left out.
public struct RoutePlan: Sendable, Equatable {
    public let tier: CapabilityTier
    public let tableVersion: UInt64
    public let tableSource: TableSource
    public let candidates: [ModelBinding]
    public let skipped: [SkippedCandidate]
    /// The session's pinned binding, if the pin was kept (it is moved to the front when usable).
    public let honoredPin: BindingID?
    /// A pin that was dropped because its binding left the table, fell out of rollout, or failed permanently.
    public let droppedPin: BindingID?
}

public struct Attempt: Sendable, Equatable {
    public let bindingID: BindingID
    public let model: String
    public let outcome: AttemptOutcome
}

public struct RoutedResult<Value: Sendable>: Sendable {
    public let value: Value
    public let binding: ModelBinding
    public let attempts: [Attempt]
    public let plan: RoutePlan
}

public enum RoutingError: Error, Equatable, Sendable {
    case unknownTier(CapabilityTier, tableVersion: UInt64)
    case noEligibleCandidate(CapabilityTier, skipped: [SkippedCandidate])
    /// Every attempted candidate rejected the request: almost certainly the request, not the models.
    case allCandidatesRejected(CapabilityTier, attempts: [Attempt])
    case exhausted(CapabilityTier, attempts: [Attempt])
}

/// Resolves a capability tier to a model binding and runs a request through the fallback chain.
///
/// Concurrency: the router is an actor, and each call awaits `operation` once per attempt. Other calls
/// run during that suspension, so nothing read before the `await` is trusted after it: the binding is
/// re-reserved with ``HealthTracking/beginAttempt(on:at:)`` immediately before each attempt, and the reservation
/// it returns is handed back with the outcome, so a stale attempt can never be mistaken for the half-open probe.
///
/// Session pinning (prompt-cache affinity): after a successful call the session is pinned to the binding
/// that served it. Later calls try the pinned binding first even if a newer table puts a different model
/// at the top, because switching models mid-conversation throws away the prompt cache. A transient failure
/// serves that one request from a fallback but keeps the pin. The pin is dropped only when its binding leaves
/// the table, falls out of the install's rollout, or fails permanently (model retired or quarantined).
///
/// Time: the router times breaker cool-downs and `Retry-After` holds with `clock`, which defaults to
/// ``MonotonicClock`` so that changes to the device's wall clock can't shorten or stretch them.
public actor ModelRouter {
    private let store: RoutingTableStore
    private let context: ClientContext
    private let classifier: any FailureClassifying
    /// Times breaker cool-downs and holds. Internal so tests can check the default.
    let clock: any RoutingClock
    private var health: any HealthTracking
    private var pins: SessionPins
    private var healthTableVersion: UInt64?
    /// The binding IDs of the newest table health state was pruned to (`nil` before the first plan).
    private var trackedBindingIDs: Set<BindingID>?
    /// For each binding the newest table lists, the table version from which it has been listed without a gap.
    /// Bounded by the table's size.
    private var listedSince: [BindingID: UInt64] = [:]

    public init(
        store: RoutingTableStore,
        context: ClientContext,
        classifier: any FailureClassifying = DefaultFailureClassifier(),
        health: any HealthTracking = BindingHealthBook(),
        clock: any RoutingClock = MonotonicClock(),
        pinCapacity: Int = 512
    ) {
        self.store = store
        self.context = context
        self.classifier = classifier
        self.health = health
        self.clock = clock
        self.pins = SessionPins(capacity: pinCapacity)
    }

    /// Works out which candidates a request for `tier` would try, without calling any model.
    ///
    /// Side effects are limited to bookkeeping: a session pin that is no longer valid is dropped (and reported
    /// in ``RoutePlan/droppedPin``), and breaker state for bindings missing from a new table version is pruned.
    public func plan(for tier: CapabilityTier, session: SessionID? = nil) async throws(RoutingError) -> RoutePlan {
        let snapshot = await store.snapshot()
        let table = snapshot.table
        // Prune only when moving forward: a plan() that resumes with an older snapshot after a newer one
        // must not wipe state for bindings that exist only in the newer table.
        if healthTableVersion.map({ table.version > $0 }) ?? true {
            health.retain(only: table.bindingIDs)
            let previous = trackedBindingIDs ?? []
            var updated: [BindingID: UInt64] = [:]
            for id in table.bindingIDs {
                updated[id] = previous.contains(id) ? (listedSince[id] ?? table.version) : table.version
            }
            listedSince = updated
            healthTableVersion = table.version
            trackedBindingIDs = table.bindingIDs
        }
        guard let route = table.route(for: tier) else {
            throw .unknownTier(tier, tableVersion: table.version)
        }

        let now = clock.now()
        var usable: [ModelBinding] = []
        var skipped: [SkippedCandidate] = []
        for binding in route.candidates {
            if let reason = rolloutSkipReason(for: binding) {
                skipped.append(SkippedCandidate(binding: binding, reason: reason))
                continue
            }
            if let reason = Self.skipReason(for: health.availability(of: binding, at: now)) {
                skipped.append(SkippedCandidate(binding: binding, reason: reason))
            } else {
                usable.append(binding)
            }
        }

        var honoredPin: BindingID?
        var droppedPin: BindingID?
        if let session, let pinnedID = pins.binding(for: session) {
            let pinned = route.candidates.first { $0.id == pinnedID }
            if let pinned, rolloutSkipReason(for: pinned) == nil,
               !health.availability(of: pinned, at: now).isPermanent {
                honoredPin = pinnedID
                if let index = usable.firstIndex(where: { $0.id == pinnedID }) {
                    let binding = usable.remove(at: index)
                    usable.insert(binding, at: 0)
                }
            } else {
                pins.remove(session)
                droppedPin = pinnedID
            }
        }

        return RoutePlan(
            tier: tier,
            tableVersion: table.version,
            tableSource: snapshot.source,
            candidates: usable,
            skipped: skipped,
            honoredPin: honoredPin,
            droppedPin: droppedPin
        )
    }

    /// Runs `operation` against the plan's candidates in order until one succeeds.
    ///
    /// - Throws: ``RoutingError`` when no candidate succeeds, or the original error when the classifier
    ///   calls it `fatal` or `cancelled` (the remaining candidates are not tried).
    public func execute<Value: Sendable>(
        _ tier: CapabilityTier,
        session: SessionID? = nil,
        operation: @Sendable (ModelBinding) async throws -> Value
    ) async throws -> RoutedResult<Value> {
        let plan = try await self.plan(for: tier, session: session)
        var attempts: [Attempt] = []
        var rejectedBy: [ModelBinding] = []

        for binding in plan.candidates {
            try Task.checkCancellation()
            // Earlier attempts suspended; another call may have tripped or probed this binding since planning.
            guard let reservation = health.beginAttempt(on: binding, at: clock.now()) else { continue }
            let reservedUnder = listedSince[binding.id]
            do {
                let value = try await operation(binding)
                let now = clock.now()
                recordOutcome(.success, for: binding, reservation: reservation, reservedUnder: reservedUnder,
                              plannedUnder: plan.tableVersion, at: now)
                for rejecting in rejectedBy {
                    recordOutcome(.rejectionConfirmedByFallback, for: rejecting, reservation: .normal, reservedUnder: nil,
                                  plannedUnder: plan.tableVersion, at: now)
                }
                attempts.append(Attempt(bindingID: binding.id, model: binding.model, outcome: .success))
                if let session { pinAfterSuccess(session: session, servedBy: binding, plan: plan) }
                return RoutedResult(value: value, binding: binding, attempts: attempts, plan: plan)
            } catch {
                let now = clock.now()
                let outcome: AttemptOutcome
                switch classifier.classify(error) {
                case .cancelled, .fatal:
                    recordOutcome(.abandoned, for: binding, reservation: reservation, reservedUnder: reservedUnder,
                                  plannedUnder: plan.tableVersion, at: now)
                    throw error
                case .modelUnavailable:
                    outcome = .modelUnavailable
                case .requestRejected:
                    outcome = .rejected
                    rejectedBy.append(binding)
                case .transient(let retryAfter):
                    outcome = .transientFailure(retryAfter: retryAfter)
                }
                recordOutcome(outcome, for: binding, reservation: reservation, reservedUnder: reservedUnder,
                              plannedUnder: plan.tableVersion, at: now)
                attempts.append(Attempt(bindingID: binding.id, model: binding.model, outcome: outcome))
            }
        }

        if attempts.isEmpty {
            throw RoutingError.noEligibleCandidate(tier, skipped: plan.skipped)
        }
        if attempts.allSatisfy({ $0.outcome == .rejected }) {
            throw RoutingError.allCandidatesRejected(tier, attempts: attempts)
        }
        throw RoutingError.exhausted(tier, attempts: attempts)
    }

    /// Forces a table refresh (for example, when the app comes to the foreground).
    @discardableResult
    public func refreshTable() async -> RefreshOutcome {
        await store.refresh()
    }

    /// Forgets a session's pin (call when the conversation ends).
    public func endSession(_ session: SessionID) {
        pins.remove(session)
    }

    // MARK: - Internals

    /// Records an outcome only if it is evidence about the binding as the newest table lists it.
    ///
    /// A request planned under an older table can finish after a newer table dropped one of its bindings (and
    /// perhaps a later table listed it again). Its outcome is then stale: recording it would bring back breaker
    /// or quarantine evidence for a binding whose state was deliberately forgotten. So an outcome counts only if
    /// the request was planned while the binding has been continuously listed in every table the router planned
    /// against (`listedSince` is updated only in `plan()`, alongside the prune). Two exceptions:
    /// `modelUnavailable` is always recorded, because retirement is a fact about the model; and a stale probe
    /// still frees its probe slot, but only if it reserved that slot during the binding's current listing.
    /// A probe reserved before the binding was dropped and listed again holds no slot in the fresh state, and
    /// the slot there may belong to a newer probe. `reservedUnder` is `listedSince` when the reservation was
    /// taken; versions only move forward, so equal values mean the same listing. Any entry that leaves for an
    /// unlisted binding is pruned straight away. Tests: the two `testALateOutcome…` tests,
    /// `testAStaleRetirementIsStillRecordedAfterARelist`, `testAStaleProbeReservedDuringTheCurrentListingStillFreesItsSlot`
    /// and `testAStaleProbeDoesNotFreeTheProbeSlotOfABindingRelistedSinceItWasReserved`.
    private func recordOutcome(
        _ outcome: AttemptOutcome,
        for binding: ModelBinding,
        reservation: AttemptReservation,
        reservedUnder: UInt64?,
        plannedUnder planVersion: UInt64,
        at now: Date
    ) {
        let isCurrent = listedSince[binding.id].map { planVersion >= $0 } ?? false
        let sameListing = listedSince[binding.id] == reservedUnder
        let effective: AttemptReservation = (reservation == .probe && sameListing) ? .probe : .normal
        if isCurrent || outcome == .modelUnavailable {
            health.record(outcome, for: binding, reservation: effective, at: now)
        } else if effective == .probe {
            health.record(.abandoned, for: binding, reservation: .probe, at: now)
        }
        if !isCurrent, let tracked = trackedBindingIDs, !tracked.contains(binding.id) {
            health.retain(only: tracked)
        }
    }

    /// `nil` when the binding can take a request now.
    private static func skipReason(for availability: BindingAvailability) -> SkipReason? {
        switch availability {
        case .available, .probeAvailable: return nil
        case .coolingDown(let until): return .coolingDown(until: until)
        case .probeInFlight: return .probeInFlight
        case .quarantined: return .quarantined
        case .modelRetired: return .modelRetired
        }
    }

    private func rolloutSkipReason(for binding: ModelBinding) -> SkipReason? {
        guard let rollout = binding.rollout else { return nil }
        if let minimum = rollout.minimumAppVersion, context.appVersion < minimum {
            return .appVersionBelowMinimum(minimum)
        }
        let bucket = context.cohortBucket(salt: rollout.salt)
        return bucket < rollout.percent ? nil : .outsideRolloutCohort(bucket: bucket, percent: rollout.percent)
    }

    /// Pins a new session, or re-pins one whose pinned binding is gone for good. A session whose pinned
    /// binding only failed transiently keeps its pin, so the next request goes back to the warm cache.
    private func pinAfterSuccess(session: SessionID, servedBy binding: ModelBinding, plan: RoutePlan) {
        if let current = pins.binding(for: session), current != binding.id, plan.honoredPin == current,
           let pinned = (plan.candidates + plan.skipped.map(\.binding)).first(where: { $0.id == current }),
           !health.availability(of: pinned, at: clock.now()).isPermanent {
            pins.touch(session)
            return
        }
        pins.set(binding.id, for: session)
    }

    /// Number of sessions currently pinned (bounded by `pinCapacity`).
    var pinCount: Int { pins.count }
}

/// A bounded, least-recently-used map from session to pinned binding.
struct SessionPins: Sendable {
    let capacity: Int
    private var pins: [SessionID: BindingID] = [:]
    /// Least recently used first. Capacity is small (hundreds), so linear removal is fine.
    private var order: [SessionID] = []

    init(capacity: Int) { self.capacity = max(1, capacity) }

    var count: Int { pins.count }

    func binding(for session: SessionID) -> BindingID? { pins[session] }

    mutating func set(_ binding: BindingID, for session: SessionID) {
        pins[session] = binding
        touch(session)
        while order.count > capacity, let oldest = order.first {
            order.removeFirst()
            pins[oldest] = nil
        }
    }

    mutating func touch(_ session: SessionID) {
        guard pins[session] != nil else { return }
        order.removeAll { $0 == session }
        order.append(session)
    }

    mutating func remove(_ session: SessionID) {
        pins[session] = nil
        order.removeAll { $0 == session }
    }
}
