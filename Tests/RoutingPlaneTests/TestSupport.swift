import CryptoKit
import Foundation
import XCTest
@testable import RoutingPlane

/// A clock the test moves by hand.
final class ManualClock: RoutingClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }

    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// Replays a fixed sequence of jitter values.
struct SequenceRandom: RandomSource {
    private let values: [Double]
    private var index = 0

    init(_ values: [Double]) { self.values = values }

    mutating func nextUnit() -> Double {
        guard !values.isEmpty else { return 0.5 }
        let value = values[index]
        index = (index + 1) % values.count
        return value
    }
}

/// Suspends callers until released.
actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var waiting = 0

    func wait() async {
        if isOpen { return }
        waiting += 1
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        isOpen = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

/// Polls `condition` until it holds, yielding between checks. Fails the test instead of hanging.
func eventually(_ condition: @Sendable () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    for _ in 0..<20_000 {
        if await condition() { return }
        await Task.yield()
    }
    XCTFail("condition never became true", file: file, line: line)
}

actor StubFetcher: RoutingTableFetching {
    enum Response: Sendable {
        case envelope(SignedRoutingTable)
        case notModified
        case failure
    }

    private var responses: [Response]
    private let gate: Gate?
    private(set) var calls = 0
    private(set) var requestedVersions: [UInt64] = []

    init(_ responses: [Response] = [], gate: Gate? = nil) {
        self.responses = responses
        self.gate = gate
    }

    func enqueue(_ response: Response) { responses.append(response) }

    func fetchTable(newerThan version: UInt64) async throws -> SignedRoutingTable? {
        calls += 1
        requestedVersions.append(version)
        if let gate { await gate.wait() }
        let response = responses.isEmpty ? .notModified : responses.removeFirst()
        switch response {
        case .envelope(let envelope): return envelope
        case .notModified: return nil
        case .failure: throw URLError(.notConnectedToInternet)
        }
    }
}

actor MemoryPersistence: RoutingTablePersisting {
    private var stored: SignedRoutingTable?
    private(set) var saves = 0

    init(_ stored: SignedRoutingTable? = nil) { self.stored = stored }

    func load() async -> SignedRoutingTable? { stored }

    func save(_ envelope: SignedRoutingTable) async throws {
        saves += 1
        stored = envelope
    }
}

/// A model API whose behaviour is scripted per binding ID.
actor ScriptedUpstream {
    enum Behavior: Sendable {
        case ok
        case retired
        case rejected
        case transient(retryAfter: TimeInterval?)
        case unauthorized
        case gated(Gate)
        case gatedThenTransient(Gate)
        case gatedThenRetired(Gate)
    }

    private var behaviors: [String: Behavior]
    private(set) var calls: [BindingID] = []

    init(_ behaviors: [String: Behavior] = [:]) { self.behaviors = behaviors }

    func set(_ id: String, _ behavior: Behavior) { behaviors[id] = behavior }

    func call(_ binding: ModelBinding) async throws -> String {
        calls.append(binding.id)
        switch behaviors[binding.id.rawValue] ?? .ok {
        case .ok:
            return binding.id.rawValue
        case .retired:
            throw UpstreamError(statusCode: 404, errorType: "not_found_error")
        case .rejected:
            throw UpstreamError(statusCode: 400, errorType: "invalid_request_error")
        case .transient(let retryAfter):
            throw UpstreamError(statusCode: 529, errorType: "overloaded_error", retryAfter: retryAfter)
        case .unauthorized:
            throw UpstreamError(statusCode: 401, errorType: "authentication_error")
        case .gated(let gate):
            await gate.wait()
            return binding.id.rawValue
        case .gatedThenTransient(let gate):
            await gate.wait()
            throw UpstreamError(statusCode: 503, errorType: "api_error")
        case .gatedThenRetired(let gate):
            await gate.wait()
            throw UpstreamError(statusCode: 404, errorType: "not_found_error")
        }
    }
}

func binding(_ id: String, model: String? = nil, parameters: [String: String] = [:], rollout: Rollout? = nil) -> ModelBinding {
    ModelBinding(id: BindingID(id), model: model ?? "model-\(id)", parameters: parameters,
                 promptTemplateVersion: 1, maxOutputTokens: 512, rollout: rollout)
}

func table(version: UInt64, refreshAfterSeconds: Int = 3_600, _ routes: (String, [ModelBinding])...) -> RoutingTable {
    RoutingTable(version: version, refreshAfterSeconds: refreshAfterSeconds,
                 routes: routes.map { TierRoute(tier: CapabilityTier($0.0), candidates: $0.1) })
}

func appVersion(_ string: String, file: StaticString = #filePath, line: UInt = #line) throws -> AppVersion {
    try XCTUnwrap(AppVersion(string), file: file, line: line)
}

/// A signing key and a verifier that trusts it.
struct TestSigner {
    let keyID = "test-key"
    let privateKey = Curve25519.Signing.PrivateKey()

    func verifier() throws -> Ed25519TableVerifier {
        try Ed25519TableVerifier(trustedKeys: [keyID: privateKey.publicKey.rawRepresentation])
    }

    func sign(_ table: RoutingTable) throws -> SignedRoutingTable {
        try RoutingTableSigner.sign(table, keyID: keyID, with: privateKey)
    }
}

func makeRouter(
    bakedIn: RoutingTable,
    fetcher: StubFetcher = StubFetcher(),
    health: any HealthTracking = BindingHealthBook(random: SequenceRandom([0.5])),
    clock: ManualClock = ManualClock(),
    appVersion version: String = "1.4",
    installID: String = "demo-install-0002"
) throws -> ModelRouter {
    let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try TestSigner().verifier(), fetcher: fetcher, clock: clock)
    let context = ClientContext(appVersion: try appVersion(version), installID: installID)
    return ModelRouter(store: store, context: context, health: health, clock: clock)
}
