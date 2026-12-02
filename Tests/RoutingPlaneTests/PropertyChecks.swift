import Foundation
@testable import RoutingPlane

/// Checks for the properties the README promises. Each returns a list of violations (empty means the
/// property holds). `NegativeControlTests` feeds each one a deliberately broken implementation and
/// asserts it reports violations, so these checks cannot pass vacuously.
enum PropertyChecks {
    /// Published FNV-1a 64 test vectors (from the FNV reference test suite), plus cohort buckets
    /// computed independently in Python.
    static let fnvVectors: [(String, UInt64)] = [
        ("", 0xcbf2_9ce4_8422_2325),
        ("a", 0xaf63_dc4c_8601_ec8c),
        ("foobar", 0x8594_4171_f739_67e8),
    ]

    /// A rollout hash must give the same answer in every process. Comparing two calls in one process
    /// proves nothing (`Hasher` passes that too), so this compares against fixed known answers.
    static func stableHashViolations(_ hash: (String) -> UInt64) -> [String] {
        fnvVectors.compactMap { input, expected in
            let actual = hash(input)
            return actual == expected ? nil : "hash(\"\(input)\") = \(String(actual, radix: 16)), expected \(String(expected, radix: 16))"
        }
    }

    /// A verifier must accept the untampered envelope and reject every single-byte change to the payload,
    /// any change to the signature, and an unknown key ID.
    static func tamperingViolations(verifier: any RoutingTableVerifying, signed: SignedRoutingTable) -> [String] {
        var violations: [String] = []
        if (try? verifier.verify(signed)) == nil {
            violations.append("rejected the untampered envelope")
        }
        for index in signed.payload.indices {
            var payload = signed.payload
            payload[index] ^= 0x20
            let tampered = SignedRoutingTable(keyID: signed.keyID, payload: payload, signature: signed.signature)
            if (try? verifier.verify(tampered)) != nil {
                violations.append("accepted a payload with byte \(index) changed")
            }
        }
        if let first = signed.signature.indices.first {
            var signature = signed.signature
            signature[first] ^= 0x01
            let tampered = SignedRoutingTable(keyID: signed.keyID, payload: signed.payload, signature: signature)
            if (try? verifier.verify(tampered)) != nil {
                violations.append("accepted a changed signature")
            }
        }
        let unknownKey = SignedRoutingTable(keyID: signed.keyID + "-unknown", payload: signed.payload, signature: signed.signature)
        if (try? verifier.verify(unknownKey)) != nil {
            violations.append("accepted an unknown key id")
        }
        return violations
    }

    /// Once a model answers "not found", no binding that uses it may be attempted again in this process:
    /// not after a day passes, not after other bindings succeed, not after a new table lists it again.
    static func retirementStickinessViolations(makeTracker: () -> any HealthTracking) async -> [String] {
        var violations: [String] = []
        let retiredModel = "model-retired"
        let primary = binding("primary", model: retiredModel)
        let twin = binding("twin", model: retiredModel, parameters: ["speed": "fast"])
        let fallback = binding("fallback")
        let signer = TestSigner()
        let clock = ManualClock()
        let fetcher = StubFetcher()
        guard let version = AppVersion("1.0") else { return ["could not parse the app version"] }
        do {
            let v1 = table(version: 1, ("chat", [primary, twin, fallback]))
            let store = try RoutingTableStore(bakedIn: v1, verifier: try signer.verifier(), fetcher: fetcher, clock: clock)
            let router = ModelRouter(store: store, context: ClientContext(appVersion: version, installID: "i"),
                                     health: makeTracker(), clock: clock)
            let upstream = ScriptedUpstream(["primary": .retired, "twin": .retired])

            _ = try await router.execute("chat") { try await upstream.call($0) }
            let afterFirst = await upstream.calls
            if afterFirst != ["primary", "fallback"] {
                violations.append("first call tried \(afterFirst.map(\.rawValue)), expected primary then fallback")
            }

            // Ten more calls across a day and a table change that lists the retired model again.
            await fetcher.enqueue(.envelope(try signer.sign(table(version: 2, ("chat", [twin, primary, fallback])))))
            for round in 0..<10 {
                clock.advance(9_000)
                if round == 5 { _ = await router.refreshTable() }
                _ = try await router.execute("chat") { try await upstream.call($0) }
            }
            let retriedCalls = await upstream.calls.dropFirst(afterFirst.count).filter { $0 == "primary" || $0 == "twin" }
            if !retriedCalls.isEmpty {
                violations.append("attempted a binding of the retired model \(retriedCalls.count) more time(s)")
            }
        } catch {
            violations.append("scenario failed: \(error)")
        }
        return violations
    }
}
