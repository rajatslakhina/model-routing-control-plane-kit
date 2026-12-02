import XCTest
@testable import RoutingPlane

/// Each property check is run against a deliberately broken implementation and must report violations.
/// If one of these tests fails, the matching property test elsewhere is vacuous.
final class NegativeControlTests: XCTestCase {
    func testStableHashCheckCatchesTheProcessSeededHasher() {
        let seeded: (String) -> UInt64 = { UInt64(bitPattern: Int64($0.hashValue)) }
        XCTAssertFalse(PropertyChecks.stableHashViolations(seeded).isEmpty)
    }

    func testStableHashCheckCatchesAWrongFNVPrime() {
        let wrongPrime: (String) -> UInt64 = { string in
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in string.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b5 }
            return hash
        }
        XCTAssertFalse(PropertyChecks.stableHashViolations(wrongPrime).isEmpty)
    }

    func testTamperingCheckCatchesAVerifierThatSkipsTheSignature() throws {
        let signer = TestSigner()
        let signed = try signer.sign(table(version: 3, ("chat", [binding("a")])))
        let violations = PropertyChecks.tamperingViolations(verifier: SignatureSkippingVerifier(), signed: signed)
        XCTAssertTrue(violations.contains("accepted a changed signature"))
        XCTAssertTrue(violations.contains("accepted an unknown key id"))
    }

    func testRetirementCheckPassesForTheRealHealthBook() async {
        let violations = await PropertyChecks.retirementStickinessViolations {
            BindingHealthBook(random: SequenceRandom([0.5]))
        }
        XCTAssertEqual(violations, [])
    }

    func testRetirementCheckCatchesATrackerThatTreats404AsTransient() async {
        let violations = await PropertyChecks.retirementStickinessViolations { ForgetfulTracker() }
        XCTAssertFalse(violations.isEmpty)
    }
}

/// Broken on purpose: decodes the payload without checking the key or the signature.
private struct SignatureSkippingVerifier: RoutingTableVerifying {
    func verify(_ envelope: SignedRoutingTable) throws(TableVerificationError) -> RoutingTable {
        do {
            return try JSONDecoder().decode(RoutingTable.self, from: envelope.payload)
        } catch {
            throw .malformedPayload
        }
    }
}

/// Broken on purpose: forgets that a model was retired by treating "not found" as a transient failure.
private struct ForgetfulTracker: HealthTracking {
    private var inner = BindingHealthBook(random: SequenceRandom([0.5]))

    func availability(of binding: ModelBinding, at now: Date) -> BindingAvailability {
        inner.availability(of: binding, at: now)
    }

    mutating func beginAttempt(on binding: ModelBinding, at now: Date) -> AttemptReservation? {
        inner.beginAttempt(on: binding, at: now)
    }

    mutating func record(_ outcome: AttemptOutcome, for binding: ModelBinding, reservation: AttemptReservation, at now: Date) {
        inner.record(outcome == .modelUnavailable ? .transientFailure(retryAfter: nil) : outcome,
                     for: binding, reservation: reservation, at: now)
    }

    mutating func retain(only bindingIDs: Set<BindingID>) {
        inner.retain(only: bindingIDs)
    }
}
