import Foundation

/// Who gets a binding: a minimum app version and a deterministic percentage of installs.
public struct Rollout: Hashable, Sendable, Codable {
    /// Installs older than this never see the binding (for example, a model that needs a newer prompt format).
    public let minimumAppVersion: AppVersion?
    /// Share of installs, 0...100, that are eligible. 0 turns the binding off; 100 turns it on for everyone.
    public let percent: Int
    /// Changing the salt reshuffles which installs fall inside the percentage.
    public let salt: String

    public init(minimumAppVersion: AppVersion? = nil, percent: Int, salt: String) {
        self.minimumAppVersion = minimumAppVersion
        self.percent = percent
        self.salt = salt
    }
}

/// One way to serve a tier: a model, its request parameters and the prompt-template version.
public struct ModelBinding: Hashable, Sendable, Codable {
    public let id: BindingID
    public let model: String
    /// Extra request parameters, such as `["speed": "fast"]`.
    public let parameters: [String: String]
    public let promptTemplateVersion: Int
    public let maxOutputTokens: Int
    public let rollout: Rollout?

    public init(
        id: BindingID,
        model: String,
        parameters: [String: String] = [:],
        promptTemplateVersion: Int,
        maxOutputTokens: Int,
        rollout: Rollout? = nil
    ) {
        self.id = id
        self.model = model
        self.parameters = parameters
        self.promptTemplateVersion = promptTemplateVersion
        self.maxOutputTokens = maxOutputTokens
        self.rollout = rollout
    }
}

/// The ordered fallback chain for one tier. The first usable candidate wins.
public struct TierRoute: Hashable, Sendable, Codable {
    public let tier: CapabilityTier
    public let candidates: [ModelBinding]

    public init(tier: CapabilityTier, candidates: [ModelBinding]) {
        self.tier = tier
        self.candidates = candidates
    }
}

/// A versioned mapping from capability tiers to model bindings.
///
/// The server publishes it signed (see ``SignedRoutingTable``); the app also compiles one in
/// as its cold-start, last-known-good copy.
public struct RoutingTable: Hashable, Sendable, Codable {
    /// Hard limits that bound the memory and work a single table can cause on a device.
    public enum Limits {
        public static let maxPayloadBytes = 256 * 1024
        public static let maxTiers = 64
        public static let maxCandidatesPerTier = 8
        public static let maxParametersPerBinding = 16
        public static let minRefreshSeconds = 60
        public static let maxRefreshSeconds = 86_400
    }

    /// The only schema this client understands. A table with any other schema is rejected,
    /// and the client keeps the table it has.
    public static let supportedSchema = 1

    public let schema: Int
    /// Strictly increasing. The store never accepts a version at or below the one it holds.
    public let version: UInt64
    /// How long the client may use this table before revalidating it.
    public let refreshAfterSeconds: Int
    public let routes: [TierRoute]

    public init(schema: Int = RoutingTable.supportedSchema, version: UInt64, refreshAfterSeconds: Int, routes: [TierRoute]) {
        self.schema = schema
        self.version = version
        self.refreshAfterSeconds = refreshAfterSeconds
        self.routes = routes
    }

    /// The table's refresh interval, clamped to `Limits.minRefreshSeconds...Limits.maxRefreshSeconds`
    /// so a bad value can neither hammer the server nor freeze the client.
    public var refreshInterval: TimeInterval {
        TimeInterval(min(max(refreshAfterSeconds, Limits.minRefreshSeconds), Limits.maxRefreshSeconds))
    }

    public func route(for tier: CapabilityTier) -> TierRoute? {
        routes.first { $0.tier == tier }
    }

    /// Every binding ID in the table.
    public var bindingIDs: Set<BindingID> {
        Set(routes.flatMap { $0.candidates.map(\.id) })
    }

    /// Checks the structural rules a client relies on. Throws on the first violation.
    public func validate() throws {
        guard schema == RoutingTable.supportedSchema else {
            throw RoutingTableError.unsupportedSchema(schema)
        }
        guard version >= 1 else { throw RoutingTableError.invalid("version must be at least 1") }
        guard !routes.isEmpty else { throw RoutingTableError.invalid("table has no tiers") }
        guard routes.count <= Limits.maxTiers else { throw RoutingTableError.invalid("more than \(Limits.maxTiers) tiers") }

        var seenTiers = Set<CapabilityTier>()
        var seenBindings = Set<BindingID>()
        for route in routes {
            guard !route.tier.rawValue.isEmpty else { throw RoutingTableError.invalid("empty tier name") }
            guard seenTiers.insert(route.tier).inserted else {
                throw RoutingTableError.invalid("duplicate tier \(route.tier)")
            }
            guard !route.candidates.isEmpty else {
                throw RoutingTableError.invalid("tier \(route.tier) has no candidates")
            }
            guard route.candidates.count <= Limits.maxCandidatesPerTier else {
                throw RoutingTableError.invalid("tier \(route.tier) has more than \(Limits.maxCandidatesPerTier) candidates")
            }
            for binding in route.candidates {
                guard !binding.id.rawValue.isEmpty, !binding.model.isEmpty else {
                    throw RoutingTableError.invalid("binding with an empty id or model in tier \(route.tier)")
                }
                guard seenBindings.insert(binding.id).inserted else {
                    throw RoutingTableError.invalid("duplicate binding id \(binding.id)")
                }
                guard binding.maxOutputTokens > 0, binding.promptTemplateVersion >= 0 else {
                    throw RoutingTableError.invalid("binding \(binding.id) has a non-positive token limit or a negative template version")
                }
                guard binding.parameters.count <= Limits.maxParametersPerBinding else {
                    throw RoutingTableError.invalid("binding \(binding.id) has too many parameters")
                }
                if let rollout = binding.rollout, !(0...100).contains(rollout.percent) {
                    throw RoutingTableError.invalid("binding \(binding.id) has rollout percent \(rollout.percent)")
                }
            }
        }
    }
}

public enum RoutingTableError: Error, Equatable, Sendable {
    case unsupportedSchema(Int)
    case invalid(String)
}
