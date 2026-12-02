import CryptoKit
import Foundation
import RoutingPlane

/// A simulated model API for the demo. Deterministic: the same binding always gets the same answer.
///
/// The error shapes (404 `not_found_error`, 400 `invalid_request_error`) mirror what the library's
/// ``DefaultFailureClassifier`` expects. They are a simulation, not captured API responses.
actor DemoUpstream {
    private let retiredModels: Set<String>
    /// Model → parameters it no longer accepts.
    private let rejectedParameters: [String: [String: String]]

    init(retiredModels: Set<String> = [], rejectedParameters: [String: [String: String]] = [:]) {
        self.retiredModels = retiredModels
        self.rejectedParameters = rejectedParameters
    }

    func send(_ binding: ModelBinding) async throws -> String {
        try await Task.sleep(nanoseconds: 60_000_000)
        if retiredModels.contains(binding.model) {
            throw UpstreamError(statusCode: 404, errorType: "not_found_error", message: "model: \(binding.model)")
        }
        if let rejected = rejectedParameters[binding.model],
           rejected.contains(where: { binding.parameters[$0.key] == $0.value }) {
            throw UpstreamError(statusCode: 400, errorType: "invalid_request_error", message: "parameter not supported by \(binding.model)")
        }
        return "200 OK"
    }
}

/// A simulated routing service: signs tables with its own private key and serves whatever was published last.
actor DemoRoutingService: RoutingTableFetching {
    nonisolated let keyID = "demo-key-1"
    nonisolated let publicKey: Data
    private let privateKey: Curve25519.Signing.PrivateKey
    private var published: SignedRoutingTable?

    init() {
        let key = Curve25519.Signing.PrivateKey()
        privateKey = key
        publicKey = key.publicKey.rawRepresentation
    }

    func publish(_ table: RoutingTable) throws {
        published = try RoutingTableSigner.sign(table, keyID: keyID, with: privateKey)
    }

    /// Signs `table`, then changes one byte of the payload in transit.
    func publishTampered(_ table: RoutingTable) throws {
        let envelope = try RoutingTableSigner.sign(table, keyID: keyID, with: privateKey)
        var payload = envelope.payload
        guard !payload.isEmpty else { return }
        let last = payload.index(before: payload.endIndex)
        payload[last] ^= 0x01
        published = SignedRoutingTable(keyID: envelope.keyID, payload: payload, signature: envelope.signature)
    }

    func fetchTable(newerThan version: UInt64) async throws -> SignedRoutingTable? {
        published
    }
}

/// The tables the simulated routing service publishes after the app shipped.
public enum DemoServerTables {
    /// v2: the fix for the 30 Nov changes. Sonnet 4.5 is gone, Opus loses `speed: fast`, plus a 10% canary
    /// and a binding that needs app 1.6.
    public static let v2 = RoutingTable(version: 2, refreshAfterSeconds: 3_600, routes: [
        TierRoute(tier: "chat.fast", candidates: [
            ModelBinding(id: "fast-sonnet55-canary", model: "claude-sonnet-5-5", promptTemplateVersion: 4, maxOutputTokens: 1_024,
                         rollout: Rollout(percent: 10, salt: "canary-v2")),
            ModelBinding(id: "fast-sonnet55", model: "claude-sonnet-5-5", promptTemplateVersion: 3, maxOutputTokens: 1_024),
            ModelBinding(id: "fast-haiku45", model: "claude-haiku-4-5", promptTemplateVersion: 2, maxOutputTokens: 1_024),
        ]),
        TierRoute(tier: "reasoning.deep", candidates: [
            ModelBinding(id: "deep-opus48-tpl5", model: "claude-opus-4-8", promptTemplateVersion: 5, maxOutputTokens: 8_192,
                         rollout: Rollout(minimumAppVersion: AppVersion("1.6"), percent: 100, salt: "tpl5")),
            ModelBinding(id: "deep-opus48", model: "claude-opus-4-8", promptTemplateVersion: 3, maxOutputTokens: 8_192),
        ]),
    ])

    /// v3: a new primary for `chat.fast`. Sonnet 5.5 stays listed, so sessions pinned to it keep it.
    public static let v3 = RoutingTable(version: 3, refreshAfterSeconds: 3_600, routes: [
        TierRoute(tier: "chat.fast", candidates: [
            ModelBinding(id: "fast-haiku55", model: "claude-haiku-5-5", promptTemplateVersion: 3, maxOutputTokens: 1_024),
            ModelBinding(id: "fast-sonnet55", model: "claude-sonnet-5-5", promptTemplateVersion: 3, maxOutputTokens: 1_024),
            ModelBinding(id: "fast-haiku45", model: "claude-haiku-4-5", promptTemplateVersion: 2, maxOutputTokens: 1_024),
        ]),
        TierRoute(tier: "reasoning.deep", candidates: [
            ModelBinding(id: "deep-opus48", model: "claude-opus-4-8", promptTemplateVersion: 3, maxOutputTokens: 8_192),
        ]),
    ])

    /// v4: Sonnet 5.5 removed from `chat.fast`, so sessions pinned to it must move.
    public static let v4 = RoutingTable(version: 4, refreshAfterSeconds: 3_600, routes: [
        TierRoute(tier: "chat.fast", candidates: [
            ModelBinding(id: "fast-haiku55", model: "claude-haiku-5-5", promptTemplateVersion: 3, maxOutputTokens: 1_024),
            ModelBinding(id: "fast-haiku45", model: "claude-haiku-4-5", promptTemplateVersion: 2, maxOutputTokens: 1_024),
        ]),
        TierRoute(tier: "reasoning.deep", candidates: [
            ModelBinding(id: "deep-opus48", model: "claude-opus-4-8", promptTemplateVersion: 3, maxOutputTokens: 8_192),
        ]),
    ])
}
