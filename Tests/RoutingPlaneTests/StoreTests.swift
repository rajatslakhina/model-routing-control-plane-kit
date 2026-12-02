import XCTest
@testable import RoutingPlane

final class RoutingTableStoreTests: XCTestCase {
    private let bakedIn = table(version: 1, refreshAfterSeconds: 600, ("chat", [binding("a")]))

    func testColdStartServesBakedInTableWithoutWaitingForTheNetwork() async throws {
        let gate = Gate()
        let fetcher = StubFetcher(gate: gate)
        let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try TestSigner().verifier(), fetcher: fetcher, clock: ManualClock())

        // The fetch is blocked on the gate, yet snapshot() returns.
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.table.version, 1)
        XCTAssertEqual(snapshot.source, .bakedIn)
        XCTAssertTrue(snapshot.isStale)
        await eventually { await fetcher.calls == 1 }
        await gate.release()
    }

    func testNewerSignedTableReplacesBakedInAndIsPersisted() async throws {
        let signer = TestSigner()
        let persistence = MemoryPersistence()
        let fetcher = StubFetcher([.envelope(try signer.sign(table(version: 2, ("chat", [binding("b")]))))])
        let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try signer.verifier(), fetcher: fetcher,
                                          persistence: persistence, clock: ManualClock())

        let outcome = await store.refresh()
        XCTAssertEqual(outcome, .updated(version: 2))
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.table.version, 2)
        XCTAssertEqual(snapshot.source, .network)
        XCTAssertFalse(snapshot.isStale)
        let saves = await persistence.saves
        XCTAssertEqual(saves, 1)
        let requested = await fetcher.requestedVersions
        XCTAssertEqual(requested.first, 1)
    }

    func testReplayedOlderTableIsRejectedAndNotPersisted() async throws {
        let signer = TestSigner()
        let persistence = MemoryPersistence()
        let fetcher = StubFetcher([
            .envelope(try signer.sign(table(version: 5, ("chat", [binding("b")])))),
            .envelope(try signer.sign(table(version: 3, ("chat", [binding("old")])))),
        ])
        let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try signer.verifier(), fetcher: fetcher,
                                          persistence: persistence, clock: ManualClock())

        let first = await store.refresh()
        XCTAssertEqual(first, .updated(version: 5))
        let replay = await store.refresh()
        XCTAssertEqual(replay, .rejected(.versionNotNewer(offered: 3, current: 5)))
        let version = await store.snapshot().table.version
        XCTAssertEqual(version, 5)
        let saves = await persistence.saves
        XCTAssertEqual(saves, 1)
    }

    func testSameVersionCountsAsNotModifiedAndConfirmsFreshness() async throws {
        let signer = TestSigner()
        let clock = ManualClock()
        let fetcher = StubFetcher([.envelope(try signer.sign(bakedIn))])
        let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try signer.verifier(), fetcher: fetcher, clock: clock)
        let outcome = await store.refresh()
        XCTAssertEqual(outcome, .notModified)
        let stale = await store.snapshot().isStale
        XCTAssertFalse(stale)
    }

    func testTamperedTableIsRejectedAndTheCurrentTableKept() async throws {
        let signer = TestSigner()
        let good = try signer.sign(table(version: 2, ("chat", [binding("b")])))
        var payload = good.payload
        let last = try XCTUnwrap(payload.indices.last)
        payload[last] ^= 0x01
        let fetcher = StubFetcher([.envelope(SignedRoutingTable(keyID: good.keyID, payload: payload, signature: good.signature))])
        let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try signer.verifier(), fetcher: fetcher, clock: ManualClock())

        let outcome = await store.refresh()
        XCTAssertEqual(outcome, .rejected(.verification(.badSignature)))
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.table, bakedIn)
    }

    func testConcurrentRefreshesShareOneNetworkRequest() async throws {
        let signer = TestSigner()
        let gate = Gate()
        let fetcher = StubFetcher([.envelope(try signer.sign(table(version: 2, ("chat", [binding("b")]))))], gate: gate)
        let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try signer.verifier(), fetcher: fetcher, clock: ManualClock())

        let outcomes = try await withThrowingTaskGroup(of: RefreshOutcome.self) { group in
            for _ in 0..<8 { group.addTask { await store.refresh() } }
            // Wait until one request is held at the gate and the other seven callers have joined it.
            await eventually { await gate.waiting == 1 }
            await eventually { await store.joinedRefreshes == 7 }
            await gate.release()
            var results: [RefreshOutcome] = []
            for try await outcome in group { results.append(outcome) }
            return results
        }
        XCTAssertEqual(outcomes.count, 8)
        XCTAssertTrue(outcomes.allSatisfy { $0 == .updated(version: 2) })
        let calls = await fetcher.calls
        XCTAssertEqual(calls, 1)
    }

    func testStaleTableTriggersOneBackgroundRefreshAndFreshTableNone() async throws {
        let clock = ManualClock()
        let fetcher = StubFetcher()
        let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try TestSigner().verifier(), fetcher: fetcher, clock: clock)

        _ = await store.refresh()  // not modified: confirms the table
        let afterConfirm = await fetcher.calls
        for _ in 0..<5 { _ = await store.snapshot() }
        let whileFresh = await fetcher.calls
        XCTAssertEqual(whileFresh, afterConfirm, "a fresh table must not trigger fetches")

        // Hold the background fetch so it is still in flight while more stale snapshots arrive.
        let gate = Gate()
        let gatedFetcher = StubFetcher(gate: gate)
        let gatedStore = try RoutingTableStore(bakedIn: bakedIn, verifier: try TestSigner().verifier(), fetcher: gatedFetcher, clock: clock)
        for _ in 0..<5 {
            let snapshot = await gatedStore.snapshot()
            XCTAssertTrue(snapshot.isStale)
        }
        await eventually { await gate.waiting == 1 }
        let gatedCalls = await gatedFetcher.calls
        XCTAssertEqual(gatedCalls, 1, "five stale snapshots share one background refresh")
        await gate.release()

        clock.advance(600)  // exactly the refresh interval: the first store's table is now stale
        let snapshot = await store.snapshot()
        XCTAssertTrue(snapshot.isStale)
        await eventually { await fetcher.calls == afterConfirm + 1 }
    }

    func testFailedRefreshBacksOffAutomaticRetries() async throws {
        let clock = ManualClock()
        let fetcher = StubFetcher([.failure, .failure])
        let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try TestSigner().verifier(), fetcher: fetcher, clock: clock)

        let first = await store.refresh()
        guard case .failed = first else { return XCTFail("expected a transport failure, got \(first)") }
        for _ in 0..<10 { _ = await store.snapshot() }
        let duringBackoff = await fetcher.calls
        XCTAssertEqual(duringBackoff, 1, "stale snapshots must not retry inside the 5 s backoff")

        clock.advance(5)
        _ = await store.snapshot()
        await eventually { await fetcher.calls == 2 }
    }

    func testClockJumpingBackwardsDuringBackoffDoesNotHoldRevalidationBack() async throws {
        let clock = ManualClock()
        let fetcher = StubFetcher([.failure])
        let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try TestSigner().verifier(), fetcher: fetcher, clock: clock)
        let first = await store.refresh()
        guard case .failed = first else { return XCTFail("expected a transport failure, got \(first)") }

        clock.advance(-3_600)  // the backoff deadline is now an hour ahead, far beyond the 300 s maximum
        let snapshot = await store.snapshot()
        XCTAssertTrue(snapshot.isStale)
        await eventually { await fetcher.calls == 2 }
    }

    func testMonotonicClockNeverGoesBackwardsAndTracksElapsedTime() async throws {
        let clock = MonotonicClock()
        var previous = clock.now()
        for _ in 0..<1_000 {
            let next = clock.now()
            XCTAssertGreaterThanOrEqual(next, previous)
            previous = next
        }
        let before = clock.now()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertGreaterThanOrEqual(clock.now().timeIntervalSince(before), 0.04)
    }

    func testRetryDelayGrowsAndIsCapped() {
        XCTAssertEqual(RoutingTableStore.retryDelay(afterFailures: 0), 5)
        XCTAssertEqual(RoutingTableStore.retryDelay(afterFailures: 1), 5)
        XCTAssertEqual(RoutingTableStore.retryDelay(afterFailures: 2), 10)
        XCTAssertEqual(RoutingTableStore.retryDelay(afterFailures: 7), 300)
        XCTAssertEqual(RoutingTableStore.retryDelay(afterFailures: Int.max), 300)
    }

    func testClockMovingBackwardsMakesTheTableStale() async throws {
        let clock = ManualClock()
        let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try TestSigner().verifier(), fetcher: StubFetcher(), clock: clock)
        _ = await store.refresh()
        clock.advance(-3_600)
        let stale = await store.snapshot().isStale
        XCTAssertTrue(stale)
    }

    func testPersistedTableIsReverifiedAndUsedWhenNewer() async throws {
        let signer = TestSigner()
        let cached = try signer.sign(table(version: 4, ("chat", [binding("cached")])))
        let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try signer.verifier(), fetcher: StubFetcher(),
                                          persistence: MemoryPersistence(cached), clock: ManualClock())
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.table.version, 4)
        XCTAssertEqual(snapshot.source, .cache)
        XCTAssertTrue(snapshot.isStale, "a cache from a previous launch is not confirmed until the service answers")
    }

    func testTamperedPersistedTableIsIgnored() async throws {
        let signer = TestSigner()
        let cached = try signer.sign(table(version: 4, ("chat", [binding("cached")])))
        let forged = SignedRoutingTable(keyID: cached.keyID, payload: cached.payload + Data(" ".utf8), signature: cached.signature)
        let store = try RoutingTableStore(bakedIn: bakedIn, verifier: try signer.verifier(), fetcher: StubFetcher(),
                                          persistence: MemoryPersistence(forged), clock: ManualClock())
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.source, .bakedIn)
    }

    func testNewerBakedInTableBeatsAnOlderCache() async throws {
        let signer = TestSigner()
        let olderCache = try signer.sign(table(version: 4, ("chat", [binding("cached")])))
        let newBuild = table(version: 7, ("chat", [binding("shipped")]))
        let store = try RoutingTableStore(bakedIn: newBuild, verifier: try signer.verifier(), fetcher: StubFetcher(),
                                          persistence: MemoryPersistence(olderCache), clock: ManualClock())
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.table.version, 7)
        XCTAssertEqual(snapshot.source, .bakedIn)
    }

    func testFilePersistenceRoundTripsAndToleratesAMissingFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("routing-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let persistence = FileTablePersistence(fileURL: url)
        let missing = await persistence.load()
        XCTAssertNil(missing)
        let envelope = try TestSigner().sign(table(version: 2, ("chat", [binding("a")])))
        try await persistence.save(envelope)
        let loaded = await persistence.load()
        XCTAssertEqual(loaded, envelope)
    }

    func testInvalidBakedInTableFailsAtConstruction() throws {
        XCTAssertThrowsError(try RoutingTableStore(bakedIn: table(version: 1, ("chat", [])), verifier: try TestSigner().verifier(),
                                                   fetcher: StubFetcher()))
    }
}
