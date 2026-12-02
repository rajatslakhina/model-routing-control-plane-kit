import XCTest
@testable import RoutingPlane

final class BindingHealthBookTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let a = binding("a", model: "m1")

    private func book(_ jitter: [Double] = [0.5], threshold: Int = 3) -> BindingHealthBook {
        BindingHealthBook(configuration: BreakerConfiguration(failureThreshold: threshold, baseCooldown: 2, maxCooldown: 120),
                          random: SequenceRandom(jitter))
    }

    func testBreakerStaysClosedBelowThresholdAndOpensAtIt() {
        var health = book([0.0])
        health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start)
        health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .available)
        health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start)
        // Equal jitter with unit 0: half of the 2 s ceiling.
        XCTAssertEqual(health.availability(of: a, at: start), .coolingDown(until: start.addingTimeInterval(1)))
        XCTAssertEqual(health.availability(of: a, at: start.addingTimeInterval(1)), .probeAvailable)
    }

    func testCooldownIsNeverBelowHalfTheCeilingNorAboveTheCeiling() {
        for unit in [0.0, 0.25, 0.999_999, 1.0, -3, 7, Double.nan, Double.infinity] {
            var health = book([unit])
            for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start) }
            guard case .coolingDown(let until) = health.availability(of: a, at: start) else {
                return XCTFail("expected the breaker to be open for jitter \(unit)")
            }
            let cooldown = until.timeIntervalSince(start)
            XCTAssertGreaterThanOrEqual(cooldown, 1, "jitter \(unit)")
            XCTAssertLessThanOrEqual(cooldown, 2, "jitter \(unit)")
        }
    }

    func testOnlyOneProbeAtATimeAndAFailedProbeReopensForLonger() {
        var health = book([1.0])
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start) }
        let later = start.addingTimeInterval(2)
        XCTAssertEqual(health.beginAttempt(on: a, at: later), .probe)
        XCTAssertEqual(health.availability(of: a, at: later), .probeInFlight)
        XCTAssertNil(health.beginAttempt(on: a, at: later))

        health.record(.transientFailure(retryAfter: nil), for: a, reservation: .probe, at: later)
        // Second opening: exponent 1, ceiling 4 s, unit 1.0 → 4 s.
        XCTAssertEqual(health.availability(of: a, at: later), .coolingDown(until: later.addingTimeInterval(4)))
    }

    func testSuccessfulProbeClosesTheBreaker() {
        var health = book()
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start) }
        let later = start.addingTimeInterval(10)
        XCTAssertEqual(health.beginAttempt(on: a, at: later), .probe)
        health.record(.success, for: a, reservation: .probe, at: later)
        XCTAssertEqual(health.availability(of: a, at: later), .available)
        health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: later)
        XCTAssertEqual(health.availability(of: a, at: later), .available, "the failure count restarted from zero")
    }

    func testAbandonedProbeReleasesTheProbeSlot() {
        var health = book()
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start) }
        let later = start.addingTimeInterval(10)
        XCTAssertEqual(health.beginAttempt(on: a, at: later), .probe)
        health.record(.abandoned, for: a, reservation: .probe, at: later)
        XCTAssertEqual(health.availability(of: a, at: later), .probeAvailable)
    }

    func testRetryAfterOpensImmediatelyAndIsCapped() {
        var health = book()
        health.record(.transientFailure(retryAfter: 30), for: a, reservation: .normal, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .coolingDown(until: start.addingTimeInterval(30)))

        var capped = book()
        capped.record(.transientFailure(retryAfter: 1_000_000), for: a, reservation: .normal, at: start)
        XCTAssertEqual(capped.availability(of: a, at: start), .coolingDown(until: start.addingTimeInterval(600)))

        for bogus in [Double.nan, Double.infinity, -5, 0] {
            var ignored = book()
            ignored.record(.transientFailure(retryAfter: bogus), for: a, reservation: .normal, at: start)
            XCTAssertEqual(ignored.availability(of: a, at: start), .available, "Retry-After \(bogus)")
        }
    }

    func testRetiringAModelDisablesEveryBindingThatUsesIt() {
        var health = book()
        let twin = binding("twin", model: "m1", parameters: ["speed": "fast"])
        let other = binding("other", model: "m2")
        health.record(.modelUnavailable, for: a, reservation: .normal, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .modelRetired)
        XCTAssertEqual(health.availability(of: twin, at: start), .modelRetired)
        XCTAssertEqual(health.availability(of: other, at: start), .available)
        XCTAssertEqual(health.retiredModels, ["m1"])
    }

    func testPlainRejectionsNeverQuarantineButConfirmedOnesDo() {
        var health = book()
        for _ in 0..<50 { health.record(.rejected, for: a, reservation: .normal, at: start) }
        XCTAssertEqual(health.availability(of: a, at: start), .available)

        health.record(.rejectionConfirmedByFallback, for: a, reservation: .normal, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .available)
        health.record(.rejectionConfirmedByFallback, for: a, reservation: .normal, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .quarantined)
        XCTAssertTrue(health.availability(of: a, at: start).isPermanent)
    }

    func testASuccessBetweenConfirmedRejectionsResetsTheEvidence() {
        var health = book()
        health.record(.rejectionConfirmedByFallback, for: a, reservation: .normal, at: start)
        health.record(.success, for: a, reservation: .normal, at: start)
        health.record(.rejectionConfirmedByFallback, for: a, reservation: .normal, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .available)
    }

    func testRetainForgetsDroppedBindingsButNotRetiredModels() {
        var health = book()
        let b = binding("b", model: "m2")
        let c = binding("c", model: "m3")
        health.record(.rejectionConfirmedByFallback, for: b, reservation: .normal, at: start)
        health.record(.rejectionConfirmedByFallback, for: b, reservation: .normal, at: start)
        health.record(.modelUnavailable, for: c, reservation: .normal, at: start)
        health.retain(only: [a.id])
        XCTAssertEqual(health.availability(of: b, at: start), .available, "quarantine of a dropped binding is forgotten")
        XCTAssertEqual(health.availability(of: c, at: start), .modelRetired, "retirement is a fact about the model")
    }

    func testConfigurationClampsNonsenseInsteadOfTrapping() {
        let config = BreakerConfiguration(failureThreshold: -5, baseCooldown: .nan, maxCooldown: -1,
                                          maxRetryAfter: .infinity, quarantineThreshold: 0)
        XCTAssertEqual(config.failureThreshold, 1)
        XCTAssertEqual(config.baseCooldown, 2)
        XCTAssertEqual(config.maxCooldown, 2)
        XCTAssertEqual(config.maxRetryAfter, 600)
        XCTAssertEqual(config.quarantineThreshold, 1)
    }

    func testThousandsOfFailedProbesKeepTheCooldownAtTheCap() {
        var health = book([1.0])
        var now = start
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: now) }
        for _ in 0..<5_000 {
            now = now.addingTimeInterval(121)  // past the longest possible cool-down
            guard let reservation = health.beginAttempt(on: a, at: now) else { return XCTFail("expected a probe") }
            XCTAssertEqual(reservation, .probe)
            health.record(.transientFailure(retryAfter: nil), for: a, reservation: reservation, at: now)
        }
        guard case .coolingDown(let until) = health.availability(of: a, at: now) else {
            return XCTFail("expected the breaker to be open")
        }
        XCTAssertEqual(until.timeIntervalSince(now), 120)
    }

    func testLateResultsFromAttemptsThatStartedBeforeTheBreakerOpenedDoNotTouchTheProbe() {
        var health = book([0.5])
        // A long request starts while the breaker is closed...
        XCTAssertEqual(health.beginAttempt(on: a, at: start), .normal)
        // ...three other requests fail and open the breaker for 1.5 s (ceiling 2 s, jitter 0.5).
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start) }
        let openUntil = start.addingTimeInterval(1.5)
        // A late failure from the same burst counts, but doesn't extend the cool-down.
        health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start.addingTimeInterval(0.5))
        XCTAssertEqual(health.availability(of: a, at: start), .coolingDown(until: openUntil))

        let later = start.addingTimeInterval(10)
        XCTAssertEqual(health.beginAttempt(on: a, at: later), .probe)
        // The long request now ends in every non-success way. None of them may free the probe slot.
        health.record(.abandoned, for: a, reservation: .normal, at: later)
        health.record(.rejected, for: a, reservation: .normal, at: later)
        health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: later)
        XCTAssertEqual(health.availability(of: a, at: later), .probeInFlight)
        XCTAssertNil(health.beginAttempt(on: a, at: later), "a second concurrent probe must not be granted")

        health.record(.success, for: a, reservation: .probe, at: later)
        XCTAssertEqual(health.availability(of: a, at: later), .available)
    }

    func testAFailedProbeNeverShortensARetryAfterRecordedWhileItWasOut() {
        var health = book([0.5])
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start) }
        let probeStart = start.addingTimeInterval(2)
        XCTAssertEqual(health.beginAttempt(on: a, at: probeStart), .probe)
        // A late request from before the opening comes back with Retry-After: 60.
        let late = start.addingTimeInterval(2.1)
        health.record(.transientFailure(retryAfter: 60), for: a, reservation: .normal, at: late)
        // The probe then fails without a header; its own cool-down (≈ 3 s) must not override the server's 60 s.
        let probeEnd = start.addingTimeInterval(3)
        health.record(.transientFailure(retryAfter: nil), for: a, reservation: .probe, at: probeEnd)
        XCTAssertEqual(health.availability(of: a, at: probeEnd), .coolingDown(until: late.addingTimeInterval(60)))
    }

    func testALateSuccessClosesTheBreakerButTheOutstandingProbeKeepsItsSlotAcrossCycles() {
        var health = book([0.5])
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start) }
        let t1 = start.addingTimeInterval(10)
        XCTAssertEqual(health.beginAttempt(on: a, at: t1), .probe)  // P1, a long streaming call

        // A late ordinary success closes the breaker...
        health.record(.success, for: a, reservation: .normal, at: t1)
        XCTAssertEqual(health.availability(of: a, at: t1), .available)
        // ...then a new burst reopens it, and the cool-down passes while P1 is still out.
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: t1) }
        let t2 = t1.addingTimeInterval(10)
        XCTAssertEqual(health.availability(of: a, at: t2), .probeInFlight, "P1 is still the outstanding probe")
        XCTAssertNil(health.beginAttempt(on: a, at: t2))

        // P1 finally fails: only now may the next probe start.
        health.record(.transientFailure(retryAfter: nil), for: a, reservation: .probe, at: t2)
        let t3 = t2.addingTimeInterval(10)
        XCTAssertEqual(health.beginAttempt(on: a, at: t3), .probe)
        XCTAssertNil(health.beginAttempt(on: a, at: t3), "still exactly one probe at a time")
    }

    func testALateSuccessDoesNotCutAServerRetryAfterShort() {
        var health = book([0.5])
        XCTAssertEqual(health.beginAttempt(on: a, at: start), .normal)  // a long streaming call starts
        health.record(.transientFailure(retryAfter: 60), for: a, reservation: .normal, at: start)  // another call gets a 429
        // One second later the streaming call, which began before the 429, succeeds.
        let late = start.addingTimeInterval(1)
        health.record(.success, for: a, reservation: .normal, at: late)
        XCTAssertEqual(health.availability(of: a, at: late), .coolingDown(until: start.addingTimeInterval(60)),
                       "the breaker closed, but the server's 60 s still stands")
        XCTAssertNil(health.beginAttempt(on: a, at: start.addingTimeInterval(59)))
        XCTAssertEqual(health.beginAttempt(on: a, at: start.addingTimeInterval(60)), .normal, "closed again once the hold expires")
    }

    func testClockJumpingBackwardsCannotParkAnOpenBreakerOrAServerHold() {
        var breaker = book([0.5])
        for _ in 0..<3 { breaker.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start) }
        let anHourEarlier = start.addingTimeInterval(-3_600)
        XCTAssertEqual(breaker.availability(of: a, at: anHourEarlier), .probeAvailable,
                       "a 1.5 s cool-down now looks an hour away; that can only be a clock jump")

        var held = book([0.5])
        held.record(.transientFailure(retryAfter: 60), for: a, reservation: .normal, at: start)
        held.record(.success, for: a, reservation: .normal, at: start)  // breaker closed; only the server hold remains
        XCTAssertEqual(held.availability(of: a, at: anHourEarlier), .available)
        // A small jump still leaves the hold in force: 60 s + 30 s is within the 600 s Retry-After cap.
        let slightlyEarlier = start.addingTimeInterval(-30)
        XCTAssertEqual(held.availability(of: a, at: slightlyEarlier), .coolingDown(until: start.addingTimeInterval(60)))
    }

    func testAfterABackwardsClockJumpAFailedProbeReopensAndANewRetryAfterIsHonoured() {
        var health = book([1.0])
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start) }
        let jumped = start.addingTimeInterval(-3_600)
        XCTAssertEqual(health.beginAttempt(on: a, at: jumped), .probe)
        health.record(.transientFailure(retryAfter: nil), for: a, reservation: .probe, at: jumped)
        XCTAssertEqual(health.availability(of: a, at: jumped), .coolingDown(until: jumped.addingTimeInterval(4)))

        var held = book([1.0])
        // The breaker is open with a far deadline (from before the jump) when a new 429 arrives.
        held.record(.transientFailure(retryAfter: 300), for: a, reservation: .normal, at: start)
        held.record(.transientFailure(retryAfter: 30), for: a, reservation: .normal, at: jumped)
        XCTAssertEqual(held.availability(of: a, at: jumped), .coolingDown(until: jumped.addingTimeInterval(30)),
                       "the new Retry-After is measured from the corrected time, not folded into the old deadline")
        // A late success then closes the breaker, but the new hold must survive it.
        let later = jumped.addingTimeInterval(1)
        held.record(.success, for: a, reservation: .normal, at: later)
        XCTAssertEqual(held.availability(of: a, at: later), .coolingDown(until: jumped.addingTimeInterval(30)),
                       "a late success keeps the new hold")
    }

    func testASmallClockStepKeepsAHoldRecordedAtTheCap() {
        var health = book([0.5])
        health.record(.transientFailure(retryAfter: 10_000), for: a, reservation: .normal, at: start)  // clamped to 600 s
        let capped = start.addingTimeInterval(600)
        XCTAssertEqual(health.availability(of: a, at: start.addingTimeInterval(-1)), .coolingDown(until: capped),
                       "a one-second NTP step must not erase a hold at the cap")
        XCTAssertEqual(health.availability(of: a, at: start.addingTimeInterval(-59)), .coolingDown(until: capped))
        XCTAssertEqual(health.availability(of: a, at: start.addingTimeInterval(-120)), .probeAvailable,
                       "beyond the one-minute slack it is a clock jump, and the deadline counts as passed")
    }

    func testARetryAfterCapOfZeroIgnoresRetryAfter() {
        var health = BindingHealthBook(configuration: BreakerConfiguration(maxRetryAfter: 0), random: SequenceRandom([0.5]))
        health.record(.transientFailure(retryAfter: 30), for: a, reservation: .normal, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .available, "one failure below the threshold, Retry-After ignored")
    }

    func testLateFailuresDoNotLengthenTheNextCooldown() {
        var health = book([1.0])
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start) }
        // Three more requests from the same burst fail after the breaker opened.
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, reservation: .normal, at: start) }
        let later = start.addingTimeInterval(10)
        XCTAssertEqual(health.beginAttempt(on: a, at: later), .probe)
        health.record(.transientFailure(retryAfter: nil), for: a, reservation: .probe, at: later)
        // Second opening: ceiling 4 s (jitter 1.0 → 4 s), not the 32 s that six counted failures would give.
        XCTAssertEqual(health.availability(of: a, at: later), .coolingDown(until: later.addingTimeInterval(4)))
    }
}
