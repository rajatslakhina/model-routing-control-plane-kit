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
        health.record(.transientFailure(retryAfter: nil), for: a, at: start)
        health.record(.transientFailure(retryAfter: nil), for: a, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .available)
        health.record(.transientFailure(retryAfter: nil), for: a, at: start)
        // Equal jitter with unit 0: half of the 2 s ceiling.
        XCTAssertEqual(health.availability(of: a, at: start), .coolingDown(until: start.addingTimeInterval(1)))
        XCTAssertEqual(health.availability(of: a, at: start.addingTimeInterval(1)), .probeAvailable)
    }

    func testCooldownIsNeverBelowHalfTheCeilingNorAboveTheCeiling() {
        for unit in [0.0, 0.25, 0.999_999, 1.0, -3, 7, Double.nan, Double.infinity] {
            var health = book([unit])
            for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, at: start) }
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
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, at: start) }
        let later = start.addingTimeInterval(2)
        XCTAssertTrue(health.beginAttempt(on: a, at: later))
        XCTAssertEqual(health.availability(of: a, at: later), .probeInFlight)
        XCTAssertFalse(health.beginAttempt(on: a, at: later))

        health.record(.transientFailure(retryAfter: nil), for: a, at: later)
        // Fourth failure: exponent 1, ceiling 4 s, unit 1.0 → 4 s.
        XCTAssertEqual(health.availability(of: a, at: later), .coolingDown(until: later.addingTimeInterval(4)))
    }

    func testSuccessfulProbeClosesTheBreaker() {
        var health = book()
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, at: start) }
        let later = start.addingTimeInterval(10)
        XCTAssertTrue(health.beginAttempt(on: a, at: later))
        health.record(.success, for: a, at: later)
        XCTAssertEqual(health.availability(of: a, at: later), .available)
        health.record(.transientFailure(retryAfter: nil), for: a, at: later)
        XCTAssertEqual(health.availability(of: a, at: later), .available, "the failure count restarted from zero")
    }

    func testAbandonedProbeReleasesTheProbeSlot() {
        var health = book()
        for _ in 0..<3 { health.record(.transientFailure(retryAfter: nil), for: a, at: start) }
        let later = start.addingTimeInterval(10)
        XCTAssertTrue(health.beginAttempt(on: a, at: later))
        health.record(.abandoned, for: a, at: later)
        XCTAssertEqual(health.availability(of: a, at: later), .probeAvailable)
    }

    func testRetryAfterOpensImmediatelyAndIsCapped() {
        var health = book()
        health.record(.transientFailure(retryAfter: 30), for: a, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .coolingDown(until: start.addingTimeInterval(30)))

        var capped = book()
        capped.record(.transientFailure(retryAfter: 1_000_000), for: a, at: start)
        XCTAssertEqual(capped.availability(of: a, at: start), .coolingDown(until: start.addingTimeInterval(600)))

        for bogus in [Double.nan, Double.infinity, -5, 0] {
            var ignored = book()
            ignored.record(.transientFailure(retryAfter: bogus), for: a, at: start)
            XCTAssertEqual(ignored.availability(of: a, at: start), .available, "Retry-After \(bogus)")
        }
    }

    func testRetiringAModelDisablesEveryBindingThatUsesIt() {
        var health = book()
        let twin = binding("twin", model: "m1", parameters: ["speed": "fast"])
        let other = binding("other", model: "m2")
        health.record(.modelUnavailable, for: a, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .modelRetired)
        XCTAssertEqual(health.availability(of: twin, at: start), .modelRetired)
        XCTAssertEqual(health.availability(of: other, at: start), .available)
        XCTAssertEqual(health.retiredModels, ["m1"])
    }

    func testPlainRejectionsNeverQuarantineButConfirmedOnesDo() {
        var health = book()
        for _ in 0..<50 { health.record(.rejected, for: a, at: start) }
        XCTAssertEqual(health.availability(of: a, at: start), .available)

        health.record(.rejectionConfirmedByFallback, for: a, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .available)
        health.record(.rejectionConfirmedByFallback, for: a, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .quarantined)
        XCTAssertTrue(health.availability(of: a, at: start).isPermanent)
    }

    func testASuccessBetweenConfirmedRejectionsResetsTheEvidence() {
        var health = book()
        health.record(.rejectionConfirmedByFallback, for: a, at: start)
        health.record(.success, for: a, at: start)
        health.record(.rejectionConfirmedByFallback, for: a, at: start)
        XCTAssertEqual(health.availability(of: a, at: start), .available)
    }

    func testRetainForgetsDroppedBindingsButNotRetiredModels() {
        var health = book()
        let b = binding("b", model: "m2")
        let c = binding("c", model: "m3")
        health.record(.rejectionConfirmedByFallback, for: b, at: start)
        health.record(.rejectionConfirmedByFallback, for: b, at: start)
        health.record(.modelUnavailable, for: c, at: start)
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

    func testThousandsOfFailuresKeepTheCooldownAtTheCap() {
        var health = book([1.0])
        var now = start
        for _ in 0..<5_000 {
            health.record(.transientFailure(retryAfter: nil), for: a, at: now)
            now = now.addingTimeInterval(1)
        }
        guard case .coolingDown(let until) = health.availability(of: a, at: now) else {
            return XCTFail("expected the breaker to be open")
        }
        XCTAssertLessThanOrEqual(until.timeIntervalSince(now), 120)
    }
}
