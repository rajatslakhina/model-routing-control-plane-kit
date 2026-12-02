import Foundation

/// Fetches the latest signed routing table from the routing service.
public protocol RoutingTableFetching: Sendable {
    /// Returns `nil` when the service has nothing newer than `version` (an HTTP 304, say).
    func fetchTable(newerThan version: UInt64) async throws -> SignedRoutingTable?
}

/// Keeps the last verified envelope across launches.
public protocol RoutingTablePersisting: Sendable {
    func load() async -> SignedRoutingTable?
    func save(_ envelope: SignedRoutingTable) async throws
}

/// Stores the envelope as JSON in one file, written atomically.
///
/// The envelope is re-verified on load, so a tampered file is ignored rather than trusted.
public struct FileTablePersistence: RoutingTablePersisting {
    public let fileURL: URL

    public init(fileURL: URL) { self.fileURL = fileURL }

    public func load() async -> SignedRoutingTable? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(SignedRoutingTable.self, from: data)
    }

    public func save(_ envelope: SignedRoutingTable) async throws {
        let data = try JSONEncoder().encode(envelope)
        try data.write(to: fileURL, options: .atomic)
    }
}

/// Where the table in use came from.
public enum TableSource: String, Sendable, Equatable {
    /// Compiled into the app binary: the cold-start, last-known-good copy.
    case bakedIn
    /// Loaded from disk at launch and re-verified.
    case cache
    /// Fetched and verified during this process's lifetime.
    case network
}

public struct TableSnapshot: Sendable, Equatable {
    public let table: RoutingTable
    public let source: TableSource
    /// `true` once the table is older than its refresh interval (or was never confirmed by the service).
    public let isStale: Bool
}

public enum RefreshRejection: Error, Equatable, Sendable {
    case verification(TableVerificationError)
    /// A validly signed but older table: a replayed or rolled-back response. The server rolls
    /// back by publishing the old content under a new, higher version.
    case versionNotNewer(offered: UInt64, current: UInt64)
}

public enum RefreshOutcome: Equatable, Sendable {
    case updated(version: UInt64)
    case notModified
    case rejected(RefreshRejection)
    case failed(String)
}

/// Owns the routing table the app uses: baked-in copy, disk cache and network refresh.
///
/// Guarantees:
/// - The table in use only ever moves to a strictly higher version. A stale table is kept rather
///   than replaced with an older one, and a newer baked-in table (a new app build) beats an older cache.
/// - Refreshes are single-flight: concurrent callers share one network request.
/// - ``snapshot()`` never waits for the network. A stale table is returned at once and a background
///   refresh starts (stale-while-revalidate), with backoff after failures so an outage isn't hammered.
public actor RoutingTableStore {
    private let verifier: any RoutingTableVerifying
    private let fetcher: any RoutingTableFetching
    private let persistence: (any RoutingTablePersisting)?
    private let clock: any RoutingClock

    private var table: RoutingTable
    private var source: TableSource = .bakedIn
    /// When the service last confirmed the table (an update or a not-modified answer). `nil` means never.
    private var lastConfirmedAt: Date?
    private var consecutiveFailures = 0
    private var nextAutomaticRefreshAt: Date?
    private var refreshTask: Task<RefreshOutcome, Never>?
    private var loadTask: Task<Void, Never>?

    /// The most recent refresh result, for diagnostics.
    public private(set) var lastRefreshOutcome: RefreshOutcome?
    /// How many ``refresh()`` calls joined a request already in flight instead of starting one.
    public private(set) var joinedRefreshes = 0

    /// Throws if the baked-in table fails validation (a build-time mistake you want to see in tests).
    public init(
        bakedIn: RoutingTable,
        verifier: any RoutingTableVerifying,
        fetcher: any RoutingTableFetching,
        persistence: (any RoutingTablePersisting)? = nil,
        clock: any RoutingClock = SystemClock()
    ) throws {
        try bakedIn.validate()
        self.table = bakedIn
        self.verifier = verifier
        self.fetcher = fetcher
        self.persistence = persistence
        self.clock = clock
    }

    /// The table to route with right now. Never waits for the network.
    public func snapshot() async -> TableSnapshot {
        await loadPersistedIfNeeded()
        let now = clock.now()
        let stale = isStale(at: now)
        if stale, refreshTask == nil, isAutomaticRefreshAllowed(at: now) {
            startRefresh()
        }
        return TableSnapshot(table: table, source: source, isStale: stale)
    }

    /// Asks the service for a newer table now, ignoring the failure backoff (for example, on foreground).
    /// Joins a refresh that is already in flight instead of starting a second one.
    @discardableResult
    public func refresh() async -> RefreshOutcome {
        await loadPersistedIfNeeded()
        if let inFlight = refreshTask {
            joinedRefreshes += 1
            return await inFlight.value
        }
        return await startRefresh().value
    }

    // MARK: - Internals

    /// Outside failure backoff, or the backoff deadline is further ahead than any backoff can be,
    /// which means the clock jumped backwards: don't let that hold revalidation back.
    private func isAutomaticRefreshAllowed(at now: Date) -> Bool {
        guard let next = nextAutomaticRefreshAt else { return true }
        return now >= next || next.timeIntervalSince(now) > Self.retryDelay(afterFailures: .max)
    }

    private func isStale(at now: Date) -> Bool {
        guard let confirmed = lastConfirmedAt else { return true }
        let age = now.timeIntervalSince(confirmed)
        // A clock that jumped backwards gives a negative age; treat it as stale rather than fresh forever.
        return age < 0 || age >= table.refreshInterval
    }

    private func loadPersistedIfNeeded() async {
        guard let persistence else { return }
        if let loadTask {
            await loadTask.value
            return
        }
        // The task inherits this actor's isolation, so `applyPersisted` runs on the actor.
        let task = Task {
            let envelope = await persistence.load()
            self.applyPersisted(envelope)
        }
        loadTask = task
        await task.value
    }

    private func applyPersisted(_ envelope: SignedRoutingTable?) {
        guard let envelope, let cached = try? verifier.verify(envelope) else { return }
        // A newer app build can ship a baked-in table that is newer than the cache; keep the higher version.
        guard cached.version > table.version else { return }
        table = cached
        source = .cache
        // The cache was not confirmed by the service in this process, so it stays stale until it is.
    }

    @discardableResult
    private func startRefresh() -> Task<RefreshOutcome, Never> {
        // The task body needs this actor, so it cannot run before `refreshTask` is assigned below.
        let task = Task { await performRefresh() }
        refreshTask = task
        return task
    }

    private func performRefresh() async -> RefreshOutcome {
        let outcome = await fetchAndApply()
        let now = clock.now()
        switch outcome {
        case .updated, .notModified:
            consecutiveFailures = 0
            nextAutomaticRefreshAt = nil
        case .rejected, .failed:
            consecutiveFailures = min(consecutiveFailures + 1, 16)
            nextAutomaticRefreshAt = now.addingTimeInterval(Self.retryDelay(afterFailures: consecutiveFailures))
        }
        lastRefreshOutcome = outcome
        refreshTask = nil
        return outcome
    }

    private func fetchAndApply() async -> RefreshOutcome {
        let baseVersion = table.version
        let envelope: SignedRoutingTable?
        do {
            envelope = try await fetcher.fetchTable(newerThan: baseVersion)
        } catch {
            return .failed(String(describing: error))
        }
        guard let envelope else {
            lastConfirmedAt = clock.now()
            return .notModified
        }
        let offered: RoutingTable
        do {
            offered = try verifier.verify(envelope)
        } catch {
            return .rejected(.verification(error))
        }
        // Compare against the table held *now*: the fetch suspended, and a cache load may have landed.
        if offered.version == table.version {
            lastConfirmedAt = clock.now()
            return .notModified
        }
        guard offered.version > table.version else {
            return .rejected(.versionNotNewer(offered: offered.version, current: table.version))
        }
        table = offered
        source = .network
        lastConfirmedAt = clock.now()
        // Only one refresh runs at a time, so saves cannot overtake each other.
        // A failed save costs a re-fetch on next launch, not correctness.
        try? await persistence?.save(envelope)
        return .updated(version: offered.version)
    }

    /// 5 s, 10 s, 20 s ... capped at 300 s. Inputs are clamped, so this never overflows.
    static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        let exponent = Double(min(max(failures - 1, 0), 10))
        return min(300, 5 * pow(2, exponent))
    }
}
