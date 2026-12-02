import CryptoKit
import XCTest
@testable import RoutingPlane

final class AppVersionTests: XCTestCase {
    func testTrailingZerosAreIgnoredForEqualityAndOrdering() throws {
        XCTAssertEqual(try appVersion("1.4"), try appVersion("1.4.0"))
        XCTAssertFalse(try appVersion("1.4") < appVersion("1.4.0"))
        XCTAssertLessThan(try appVersion("1.4"), try appVersion("1.4.1"))
        XCTAssertLessThan(try appVersion("1.9"), try appVersion("1.10"))
        XCTAssertLessThan(try appVersion("0"), try appVersion("0.0.1"))
    }

    func testNumericInitializerMatchesParsingAndClampsNegatives() throws {
        XCTAssertEqual(AppVersion(1, 4), try appVersion("1.4.0"))
        XCTAssertEqual(AppVersion(2, 0, 1).description, "2.0.1")
        XCTAssertEqual(AppVersion(-3, -1, -9), try appVersion("0"))
    }

    func testMalformedVersionsAreRejectedRatherThanTrapping() {
        for bad in ["", ".", "1.", "1..2", "-1", "1.a", "1.2.3.4.5", " 1", "1.٣", "99999999999999999999999"] {
            XCTAssertNil(AppVersion(bad), "expected nil for '\(bad)'")
        }
    }

    func testCodableRoundTripUsesTheDottedString() throws {
        let data = try JSONEncoder().encode([try appVersion("2.0.1")])
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "[\"2.0.1\"]")
        XCTAssertEqual(try JSONDecoder().decode([AppVersion].self, from: data), [try appVersion("2.0.1")])
        XCTAssertThrowsError(try JSONDecoder().decode([AppVersion].self, from: Data("[\"x\"]".utf8)))
    }
}

final class CohortTests: XCTestCase {
    func testStableHashMatchesPublishedFNVVectors() {
        XCTAssertEqual(PropertyChecks.stableHashViolations(StableHash.fnv1a64), [])
    }

    func testCohortBucketsMatchIndependentlyComputedValues() throws {
        // Computed with a separate Python FNV-1a implementation over "<salt>:<installID>".
        let install2 = ClientContext(appVersion: try appVersion("1.4"), installID: "demo-install-0002")
        let install1 = ClientContext(appVersion: try appVersion("1.4"), installID: "demo-install-0001")
        XCTAssertEqual(install2.cohortBucket(salt: "canary-v2"), 68)
        XCTAssertEqual(install1.cohortBucket(salt: "canary-v2"), 1)
        XCTAssertEqual(install1.cohortBucket(salt: "ga-v2"), 57)
    }

    func testBucketsStayInRangeForManyInstalls() throws {
        let version = try appVersion("1")
        for index in 0..<2_000 {
            let bucket = ClientContext(appVersion: version, installID: "install-\(index)").cohortBucket(salt: "s")
            XCTAssertTrue((0..<100).contains(bucket))
        }
    }
}

final class RoutingTableTests: XCTestCase {
    func testValidTablePasses() throws {
        XCTAssertNoThrow(try table(version: 1, ("chat", [binding("a"), binding("b")])).validate())
    }

    func testStructuralViolationsAreRejected() {
        let cases: [(String, RoutingTable)] = [
            ("version 0", table(version: 0, ("chat", [binding("a")]))),
            ("no tiers", RoutingTable(version: 1, refreshAfterSeconds: 60, routes: [])),
            ("empty tier", table(version: 1, ("chat", []))),
            ("duplicate tier", table(version: 1, ("chat", [binding("a")]), ("chat", [binding("b")]))),
            ("duplicate binding across tiers", table(version: 1, ("chat", [binding("a")]), ("deep", [binding("a")]))),
            ("too many candidates", table(version: 1, ("chat", (0..<9).map { binding("b\($0)") }))),
            ("percent above 100", table(version: 1, ("chat", [binding("a", rollout: Rollout(percent: 101, salt: "s"))]))),
            ("negative percent", table(version: 1, ("chat", [binding("a", rollout: Rollout(percent: -1, salt: "s"))]))),
            ("empty model", table(version: 1, ("chat", [ModelBinding(id: "a", model: "", promptTemplateVersion: 1, maxOutputTokens: 1)]))),
            ("zero tokens", table(version: 1, ("chat", [ModelBinding(id: "a", model: "m", promptTemplateVersion: 1, maxOutputTokens: 0)]))),
        ]
        for (name, candidate) in cases {
            XCTAssertThrowsError(try candidate.validate(), name)
        }
        let future = RoutingTable(schema: 2, version: 1, refreshAfterSeconds: 60, routes: [TierRoute(tier: "chat", candidates: [binding("a")])])
        XCTAssertThrowsError(try future.validate()) { XCTAssertEqual($0 as? RoutingTableError, .unsupportedSchema(2)) }
    }

    func testRefreshIntervalIsClampedAtBothEnds() {
        XCTAssertEqual(table(version: 1, refreshAfterSeconds: -5, ("c", [binding("a")])).refreshInterval, 60)
        XCTAssertEqual(table(version: 1, refreshAfterSeconds: Int.max, ("c", [binding("a")])).refreshInterval, 86_400)
        XCTAssertEqual(table(version: 1, refreshAfterSeconds: 900, ("c", [binding("a")])).refreshInterval, 900)
    }
}

final class VerifierTests: XCTestCase {
    func testVerifierAcceptsSignedTableAndRejectsEveryTamperingVariant() throws {
        let signer = TestSigner()
        let signed = try signer.sign(table(version: 3, ("chat", [binding("a"), binding("b")])))
        XCTAssertEqual(PropertyChecks.tamperingViolations(verifier: try signer.verifier(), signed: signed), [])
    }

    func testVerifiedTableEqualsTheSignedOne() throws {
        let signer = TestSigner()
        let original = table(version: 3, ("chat", [binding("a", parameters: ["speed": "fast"])]))
        XCTAssertEqual(try signer.verifier().verify(try signer.sign(original)), original)
    }

    func testOtherKeysSignatureIsBadSignature() throws {
        let trusted = TestSigner()
        let attacker = TestSigner()
        let forged = try attacker.sign(table(version: 9, ("chat", [binding("evil")])))
        XCTAssertThrowsError(try trusted.verifier().verify(forged)) {
            XCTAssertEqual($0 as? TableVerificationError, .badSignature)
        }
    }

    func testKeyRotationAcceptsAnyTrustedKey() throws {
        let old = TestSigner()
        let new = Curve25519.Signing.PrivateKey()
        let verifier = try Ed25519TableVerifier(trustedKeys: [
            old.keyID: old.privateKey.publicKey.rawRepresentation,
            "next": new.publicKey.rawRepresentation,
        ])
        let byNew = try RoutingTableSigner.sign(table(version: 2, ("chat", [binding("a")])), keyID: "next", with: new)
        XCTAssertEqual(try verifier.verify(byNew).version, 2)
        XCTAssertEqual(try verifier.verify(try old.sign(table(version: 1, ("chat", [binding("a")])))).version, 1)
    }

    func testOversizedPayloadIsRejectedBeforeVerification() throws {
        let signer = TestSigner()
        let huge = Data(repeating: 0x20, count: RoutingTable.Limits.maxPayloadBytes + 1)
        let envelope = SignedRoutingTable(keyID: signer.keyID, payload: huge, signature: try signer.privateKey.signature(for: huge))
        XCTAssertThrowsError(try signer.verifier().verify(envelope)) {
            XCTAssertEqual($0 as? TableVerificationError, .payloadTooLarge(bytes: huge.count))
        }
    }

    func testSignedButMalformedOrInvalidPayloadIsRejected() throws {
        let signer = TestSigner()
        let garbage = Data("not json".utf8)
        let malformed = SignedRoutingTable(keyID: signer.keyID, payload: garbage, signature: try signer.privateKey.signature(for: garbage))
        XCTAssertThrowsError(try signer.verifier().verify(malformed)) {
            XCTAssertEqual($0 as? TableVerificationError, .malformedPayload)
        }
        let invalid = try signer.sign(table(version: 1, ("chat", [])))
        XCTAssertThrowsError(try signer.verifier().verify(invalid)) {
            XCTAssertEqual($0 as? TableVerificationError, .invalidTable(.invalid("tier chat has no candidates")))
        }
    }

    func testFutureSchemaWithADifferentShapeIsReportedAsUnsupportedSchema() throws {
        let signer = TestSigner()
        let future = Data(#"{"schema":2,"tiers":{"chat.fast":"claude-next"}}"#.utf8)
        let envelope = SignedRoutingTable(keyID: signer.keyID, payload: future, signature: try signer.privateKey.signature(for: future))
        XCTAssertThrowsError(try signer.verifier().verify(envelope)) {
            XCTAssertEqual($0 as? TableVerificationError, .invalidTable(.unsupportedSchema(2)))
        }
    }

    func testInvalidTrustedKeyFailsAtConstruction() {
        XCTAssertThrowsError(try Ed25519TableVerifier(trustedKeys: ["k": Data([1, 2, 3])]))
    }
}
