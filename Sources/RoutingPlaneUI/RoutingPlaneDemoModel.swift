import Foundation
import Observation
import RoutingPlane

/// One line in a demo log.
public struct DemoLine: Identifiable, Sendable, Equatable {
    public enum Tone: Sendable, Equatable { case success, failure, skipped, info }

    public let id: Int
    public let tone: Tone
    public let title: String
    public let detail: String
}

/// Drives the three demo screens. Every scenario builds its own store, router and simulated services,
/// so the screens are independent and give the same result on every run.
@MainActor
@Observable
public final class RoutingPlaneDemoModel {
    public enum Screen: String, CaseIterable, Sendable {
        case replay, table, pinning
    }

    public private(set) var hardcodedLines: [DemoLine] = []
    public private(set) var routedLines: [DemoLine] = []
    public private(set) var replaySummary = ""
    public private(set) var tableLines: [DemoLine] = []
    public private(set) var pinningLines: [DemoLine] = []
    /// Scenarios currently running. Tracked per screen so switching tabs mid-run never blocks another screen.
    public private(set) var runningScreens: Set<Screen> = []

    public func isRunning(_ screen: Screen) -> Bool { runningScreens.contains(screen) }

    /// Starts a screen's scenario in a task the model owns, so a SwiftUI `.task` being cancelled by a tab
    /// switch can't cut a run short. `onlyIfEmpty` skips screens that already have results.
    public func start(_ screen: Screen, onlyIfEmpty: Bool = false) {
        guard !runningScreens.contains(screen) else { return }
        if onlyIfEmpty, !lines(for: screen).isEmpty { return }
        Task {
            switch screen {
            case .replay: await runReplay()
            case .table: await runTableScenario()
            case .pinning: await runPinningScenario()
            }
        }
    }

    private func lines(for screen: Screen) -> [DemoLine] {
        switch screen {
        case .replay: return routedLines
        case .table: return tableLines
        case .pinning: return pinningLines
        }
    }

    private let bakedIn: RoutingTable
    private let context: ClientContext
    private var nextLineID = 0

    /// The 30 Nov conditions the replay simulates.
    static let retiredModel = "claude-sonnet-4-5"
    static let fastModeModel = "claude-opus-4-8"

    public init(bakedIn: RoutingTable, context: ClientContext) {
        self.bakedIn = bakedIn
        self.context = context
    }

    // MARK: - Replay

    /// Replays the 30 Nov changes against the shipped binary: once with model IDs compiled in, once through the router.
    public func runReplay() async {
        guard !runningScreens.contains(.replay) else { return }
        runningScreens.insert(.replay)
        defer { runningScreens.remove(.replay) }
        hardcodedLines = []
        routedLines = []
        replaySummary = ""

        let upstream = DemoUpstream(
            retiredModels: [Self.retiredModel],
            rejectedParameters: [Self.fastModeModel: ["speed": "fast"]]
        )

        // 1. The binary that hard-codes model IDs and parameters.
        let hardcoded: [(String, ModelBinding)] = [
            ("chat.fast", ModelBinding(id: "hardcoded-chat", model: Self.retiredModel, promptTemplateVersion: 2, maxOutputTokens: 1_024)),
            ("reasoning.deep", ModelBinding(id: "hardcoded-deep", model: Self.fastModeModel, parameters: ["speed": "fast"],
                                            promptTemplateVersion: 2, maxOutputTokens: 8_192)),
        ]
        var hardcodedServed = 0
        for (feature, binding) in hardcoded {
            do {
                _ = try await upstream.send(binding)
                hardcodedServed += 1
                hardcodedLines.append(line(.success, feature, "\(Self.describe(binding)) → 200"))
            } catch {
                hardcodedLines.append(line(.failure, feature, "\(Self.describe(binding)) → \(Self.statusCode(of: error))"))
            }
        }

        // 2. The same binary routing through the control plane, still on its baked-in table.
        let service = DemoRoutingService()
        guard let router = makeRouter(service: service) else {
            routedLines.append(line(.failure, "Setup failed", "Could not build the router"))
            return
        }
        var routedServed = 0
        var routedTotal = 0
        for tier in [CapabilityTier("chat.fast"), CapabilityTier("reasoning.deep")] {
            var trails: [String] = []
            var servedBy: Set<String> = []
            var tierServed = 0
            var fellBack = false
            for round in 1...3 {
                routedTotal += 1
                do {
                    let result = try await router.execute(tier) { binding in try await upstream.send(binding) }
                    routedServed += 1
                    tierServed += 1
                    servedBy.insert(result.binding.model)
                    fellBack = fellBack || result.attempts.count > 1 || !result.plan.skipped.isEmpty
                    let skipped = result.plan.skipped.map { "skip \($0.binding.id) (\(Self.shortDescribe($0.reason)))" }
                    let tried = result.attempts.map { "\($0.bindingID) \(Self.shortDescribe($0.outcome))" }
                    trails.append("#\(round) " + (skipped + tried).joined(separator: " → "))
                } catch {
                    trails.append("#\(round) \(Self.describe(error))")
                }
            }
            let tone: DemoLine.Tone = tierServed < 3 ? .failure : (fellBack ? .skipped : .success)
            let models = servedBy.sorted().joined(separator: ", ")
            routedLines.append(line(tone, "\(tier) → \(models.isEmpty ? "none" : models) · \(tierServed)/3 served", trails.joined(separator: "\n")))
        }
        replaySummary = "Hard-coded: \(hardcodedServed)/\(hardcoded.count) served · Control plane: \(routedServed)/\(routedTotal) served"
    }

    // MARK: - Signed table

    /// Accepts a newer signed table, then rejects a tampered one and a replayed older one.
    public func runTableScenario() async {
        guard !runningScreens.contains(.table) else { return }
        runningScreens.insert(.table)
        defer { runningScreens.remove(.table) }
        tableLines = []

        let service = DemoRoutingService()
        guard let router = makeRouter(service: service) else {
            tableLines.append(line(.failure, "Setup failed", "Could not build the router"))
            return
        }
        await appendPlans(router: router, heading: "Cold start")
        // Planning on a never-confirmed table starts a background refresh. Settle it before publishing v2,
        // so the next refresh is a fresh request rather than a join of that one.
        _ = await router.refreshTable()

        do {
            try await service.publish(DemoServerTables.v2)
            let outcome = await router.refreshTable()
            tableLines.append(line(Self.tone(of: outcome), "Service publishes v2", Self.describe(outcome)))
            await appendPlans(router: router, heading: "After v2")

            try await service.publishTampered(DemoServerTables.v3)
            let tampered = await router.refreshTable()
            tableLines.append(line(Self.tone(of: tampered), "v3 with one byte changed in transit", Self.describe(tampered)))

            try await service.publish(bakedIn)
            let replayed = await router.refreshTable()
            tableLines.append(line(Self.tone(of: replayed), "Validly signed v\(bakedIn.version) replayed", Self.describe(replayed)))
            await appendPlans(router: router, heading: "Still on")
        } catch {
            tableLines.append(line(.failure, "Signing failed", Self.describe(error)))
        }
    }

    // MARK: - Pinning

    /// Shows that a conversation stays on its model when a new table changes the primary, and moves only
    /// when its model leaves the table.
    public func runPinningScenario() async {
        guard !runningScreens.contains(.pinning) else { return }
        runningScreens.insert(.pinning)
        defer { runningScreens.remove(.pinning) }
        pinningLines = []

        let service = DemoRoutingService()
        let upstream = DemoUpstream()
        guard let router = makeRouter(service: service) else {
            pinningLines.append(line(.failure, "Setup failed", "Could not build the router"))
            return
        }
        let sessionA = SessionID("conversation-A")
        let sessionB = SessionID("conversation-B")
        do {
            try await service.publish(DemoServerTables.v2)
            pinningLines.append(line(.info, "Table v2", Self.describe(await router.refreshTable())))
            await send(router, upstream, session: sessionA, label: "A, first message")

            try await service.publish(DemoServerTables.v3)
            pinningLines.append(line(.info, "Table v3: claude-haiku-5-5 becomes the primary", Self.describe(await router.refreshTable())))
            await send(router, upstream, session: sessionA, label: "A, next message")
            await send(router, upstream, session: sessionB, label: "B, new conversation")

            try await service.publish(DemoServerTables.v4)
            pinningLines.append(line(.info, "Table v4: claude-sonnet-5-5 removed", Self.describe(await router.refreshTable())))
            await send(router, upstream, session: sessionA, label: "A, next message")
        } catch {
            pinningLines.append(line(.failure, "Signing failed", Self.describe(error)))
        }
    }

    // MARK: - Helpers

    private func makeRouter(service: DemoRoutingService) -> ModelRouter? {
        guard let verifier = try? Ed25519TableVerifier(trustedKeys: [service.keyID: service.publicKey]),
              let store = try? RoutingTableStore(bakedIn: bakedIn, verifier: verifier, fetcher: service) else {
            return nil
        }
        return ModelRouter(store: store, context: context)
    }

    private func appendPlans(router: ModelRouter, heading: String) async {
        for tier in [CapabilityTier("chat.fast"), CapabilityTier("reasoning.deep")] {
            do {
                let plan = try await router.plan(for: tier)
                let order = plan.candidates.map(\.id.rawValue).joined(separator: " → ")
                let skipped = plan.skipped.map { "\($0.binding.id): \(Self.describe($0.reason))" }
                let detail = ([order.isEmpty ? "no usable candidate" : order] + skipped).joined(separator: "\n")
                tableLines.append(line(.info, "\(heading) · v\(plan.tableVersion) (\(Self.describe(plan.tableSource))) · \(tier)", detail))
            } catch {
                tableLines.append(line(.failure, "\(heading) · \(tier)", Self.describe(error)))
            }
        }
    }

    private func send(_ router: ModelRouter, _ upstream: DemoUpstream, session: SessionID, label: String) async {
        do {
            let result = try await router.execute("chat.fast", session: session) { binding in try await upstream.send(binding) }
            var notes: [String] = []
            if let pin = result.plan.honoredPin { notes.append("pin kept: \(pin)") }
            if let dropped = result.plan.droppedPin { notes.append("pin dropped: \(dropped)") }
            if notes.isEmpty { notes.append("new pin: \(result.binding.id)") }
            pinningLines.append(line(result.plan.droppedPin == nil ? .success : .skipped, "\(label) → \(result.binding.model)", notes.joined(separator: " · ")))
        } catch {
            pinningLines.append(line(.failure, label, Self.describe(error)))
        }
    }

    private func line(_ tone: DemoLine.Tone, _ title: String, _ detail: String) -> DemoLine {
        nextLineID += 1
        return DemoLine(id: nextLineID, tone: tone, title: title, detail: detail)
    }

    static func tone(of outcome: RefreshOutcome) -> DemoLine.Tone {
        switch outcome {
        case .updated: return .success
        case .notModified: return .info
        case .rejected: return .skipped
        case .failed: return .failure
        }
    }

    static func describe(_ source: TableSource) -> String {
        switch source {
        case .bakedIn: return "baked-in"
        case .cache: return "disk cache"
        case .network: return "network"
        }
    }

    static func describe(_ binding: ModelBinding) -> String {
        let parameters = binding.parameters.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        return parameters.isEmpty ? binding.model : "\(binding.model) {\(parameters.joined(separator: ", "))}"
    }

    static func describe(_ outcome: AttemptOutcome) -> String {
        switch outcome {
        case .success: return "200"
        case .transientFailure: return "transient failure"
        case .modelUnavailable: return "404, model retired"
        case .rejected: return "400, rejected"
        case .rejectionConfirmedByFallback: return "rejection confirmed"
        case .abandoned: return "abandoned"
        }
    }

    /// Compact forms for the replay trail, so the whole outcome fits on one phone screen.
    static func shortDescribe(_ outcome: AttemptOutcome) -> String {
        switch outcome {
        case .success: return "200"
        case .modelUnavailable: return "404"
        case .rejected: return "400"
        default: return describe(outcome)
        }
    }

    static func shortDescribe(_ reason: SkipReason) -> String {
        switch reason {
        case .modelRetired: return "retired"
        default: return describe(reason)
        }
    }

    static func describe(_ reason: SkipReason) -> String {
        switch reason {
        case .appVersionBelowMinimum(let minimum): return "needs app \(minimum)"
        case .outsideRolloutCohort(let bucket, let percent): return "bucket \(bucket) outside \(percent)% rollout"
        case .modelRetired: return "model retired"
        case .quarantined: return "quarantined"
        case .coolingDown: return "cooling down"
        case .probeInFlight: return "probe in flight"
        }
    }

    static func describe(_ outcome: RefreshOutcome) -> String {
        switch outcome {
        case .updated(let version): return "accepted v\(version), signature verified"
        case .notModified: return "not modified"
        case .rejected(.verification(let error)): return "rejected: \(error)"
        case .rejected(.versionNotNewer(let offered, let current)): return "rejected: v\(offered) is not newer than v\(current)"
        case .failed(let message): return "failed: \(message)"
        }
    }

    static func statusCode(of error: any Error) -> String {
        (error as? UpstreamError).map { String($0.statusCode) } ?? describe(error)
    }

    static func describe(_ error: any Error) -> String {
        if let upstream = error as? UpstreamError {
            return "\(upstream.statusCode) \(upstream.errorType ?? "error")"
        }
        if let routing = error as? RoutingError {
            switch routing {
            case .unknownTier(let tier, let version): return "tier \(tier) not in table v\(version)"
            case .noEligibleCandidate: return "no eligible candidate"
            case .allCandidatesRejected: return "every candidate rejected the request"
            case .exhausted(_, let attempts): return "all \(attempts.count) attempts failed"
            }
        }
        return String(describing: error)
    }
}
