import XCTest
@testable import RoutingPlane

final class ModelRouterTests: XCTestCase {
    // MARK: - The 30 Nov replay

    /// The table an app shipped before 30 Nov, replayed against the API after that date:
    /// Sonnet 4.5 answers 404 and Opus 4.8 rejects `speed: fast`.
    func testShippedTableSurvivesThe30NovRetirementAndFastModeRemoval() async throws {
        let sonnet45 = binding("fast-sonnet45", model: "claude-sonnet-4-5")
        let haiku45 = binding("fast-haiku45", model: "claude-haiku-4-5")
        let opusFast = binding("deep-opus48-fast", model: "claude-opus-4-8", parameters: ["speed": "fast"])
        let opus = binding("deep-opus48", model: "claude-opus-4-8")
        let shipped = table(version: 1, ("chat.fast", [sonnet45, haiku45]), ("reasoning.deep", [opusFast, opus]))
        let router = try makeRouter(bakedIn: shipped)
        let upstream = ScriptedUpstream(["fast-sonnet45": .retired, "deep-opus48-fast": .rejected])

        // Round 1: both primaries fail, both fallbacks serve.
        let chat1 = try await router.execute("chat.fast") { try await upstream.call($0) }
        XCTAssertEqual(chat1.binding, haiku45)
        XCTAssertEqual(chat1.attempts.map(\.outcome), [.modelUnavailable, .success])
        let deep1 = try await router.execute("reasoning.deep") { try await upstream.call($0) }
        XCTAssertEqual(deep1.binding, opus)
        XCTAssertEqual(deep1.attempts.map(\.outcome), [.rejected, .success])

        // Round 2: the retired model is skipped without a call; fast mode gets one more chance.
        let chat2 = try await router.execute("chat.fast") { try await upstream.call($0) }
        XCTAssertEqual(chat2.attempts.map(\.bindingID), ["fast-haiku45"])
        XCTAssertEqual(chat2.plan.skipped, [SkippedCandidate(binding: sonnet45, reason: .modelRetired)])
        let deep2 = try await router.execute("reasoning.deep") { try await upstream.call($0) }
        XCTAssertEqual(deep2.attempts.map(\.outcome), [.rejected, .success])

        // Round 3: two confirmed rejections quarantined the fast-mode binding.
        let deep3 = try await router.execute("reasoning.deep") { try await upstream.call($0) }
        XCTAssertEqual(deep3.attempts.map(\.bindingID), ["deep-opus48"])
        XCTAssertEqual(deep3.plan.skipped, [SkippedCandidate(binding: opusFast, reason: .quarantined)])

        let calls = await upstream.calls
        XCTAssertEqual(calls.filter { $0 == "fast-sonnet45" }.count, 1, "the retired model is called exactly once")
        XCTAssertEqual(calls.filter { $0 == "deep-opus48-fast" }.count, 2, "fast mode is called until the evidence threshold")
    }

    // MARK: - Failure handling

    func testWhenEveryCandidateRejectsTheRequestNoBindingIsBlamed() async throws {
        let router = try makeRouter(bakedIn: table(version: 1, ("chat", [binding("a"), binding("b")])))
        let upstream = ScriptedUpstream(["a": .rejected, "b": .rejected])
        for _ in 0..<5 {
            do {
                _ = try await router.execute("chat") { try await upstream.call($0) }
                XCTFail("expected a rejection")
            } catch let error as RoutingError {
                guard case .allCandidatesRejected(_, let attempts) = error else { return XCTFail("got \(error)") }
                XCTAssertEqual(attempts.count, 2)
            }
        }
        let plan = try await router.plan(for: "chat")
        XCTAssertEqual(plan.candidates.map(\.id), ["a", "b"], "a bad request must not quarantine good bindings")
    }

    func testFatalErrorStopsTheChainAndIsRethrown() async throws {
        let router = try makeRouter(bakedIn: table(version: 1, ("chat", [binding("a"), binding("b")])))
        let upstream = ScriptedUpstream(["a": .unauthorized])
        do {
            _ = try await router.execute("chat") { try await upstream.call($0) }
            XCTFail("expected the 401 to be rethrown")
        } catch let error as UpstreamError {
            XCTAssertEqual(error.statusCode, 401)
        }
        let calls = await upstream.calls
        XCTAssertEqual(calls, ["a"], "no other model can fix bad credentials")
    }

    func testCancellationIsRethrownWithoutTryingOthersOrBlamingTheBinding() async throws {
        // More cancellations than the breaker's failure threshold: if any were counted as failures, "a" would open.
        let router = try makeRouter(bakedIn: table(version: 1, ("chat", [binding("a"), binding("b")])))
        let tried = ScriptedUpstream()
        for _ in 0..<5 {
            do {
                _ = try await router.execute("chat") { (candidate: ModelBinding) -> String in
                    _ = try await tried.call(candidate)
                    throw CancellationError()
                }
                XCTFail("expected cancellation")
            } catch is CancellationError {}
        }
        let calls = await tried.calls
        XCTAssertEqual(calls, ["a", "a", "a", "a", "a"], "cancellation never falls through to the next candidate")
        let plan = try await router.plan(for: "chat")
        XCTAssertEqual(plan.candidates.map(\.id), ["a", "b"])
    }

    func testTransientFailuresFallBackAndOpenTheBreakerAtTheThreshold() async throws {
        let clock = ManualClock()
        let router = try makeRouter(bakedIn: table(version: 1, ("chat", [binding("a"), binding("b")])), clock: clock)
        let upstream = ScriptedUpstream(["a": .transient(retryAfter: nil)])
        for round in 0..<3 {
            let result = try await router.execute("chat") { try await upstream.call($0) }
            XCTAssertEqual(result.binding.id, "b")
            if round < 2 {
                // Below the threshold the breaker stays closed. A router that recorded these as probe outcomes
                // would open it after the first failure.
                let stillClosed = try await router.plan(for: "chat")
                XCTAssertEqual(stillClosed.candidates.map(\.id), ["a", "b"], "after failure \(round + 1)")
            }
        }
        let calls = await upstream.calls
        XCTAssertEqual(calls, ["a", "b", "a", "b", "a", "b"])
        let plan = try await router.plan(for: "chat")
        XCTAssertEqual(plan.candidates.map(\.id), ["b"])
        guard case .coolingDown = plan.skipped.first?.reason else {
            return XCTFail("expected a cooling down, got \(plan.skipped)")
        }
    }

    func testExhaustedWhenEveryCandidateFailsTransiently() async throws {
        let router = try makeRouter(bakedIn: table(version: 1, ("chat", [binding("a"), binding("b")])))
        let upstream = ScriptedUpstream(["a": .transient(retryAfter: nil), "b": .transient(retryAfter: 2)])
        do {
            _ = try await router.execute("chat") { try await upstream.call($0) }
            XCTFail("expected exhaustion")
        } catch let error as RoutingError {
            guard case .exhausted(_, let attempts) = error else { return XCTFail("got \(error)") }
            XCTAssertEqual(attempts.map(\.bindingID), ["a", "b"])
        }
    }

    func testUnknownTierAndNoEligibleCandidateAreDistinctErrors() async throws {
        let off = Rollout(percent: 0, salt: "s")
        let router = try makeRouter(bakedIn: table(version: 1, ("chat", [binding("a", rollout: off)])))
        do {
            _ = try await router.execute("missing") { $0.id.rawValue }
            XCTFail("expected unknownTier")
        } catch let error as RoutingError {
            XCTAssertEqual(error, .unknownTier("missing", tableVersion: 1))
        }
        do {
            _ = try await router.execute("chat") { $0.id.rawValue }
            XCTFail("expected noEligibleCandidate")
        } catch let error as RoutingError {
            guard case .noEligibleCandidate(_, let skipped) = error else { return XCTFail("got \(error)") }
            XCTAssertEqual(skipped.map(\.reason), [.outsideRolloutCohort(bucket: 58, percent: 0)])
        }
    }

    // MARK: - Rollout

    func testRolloutPercentAndMinimumVersionDecideEligibility() async throws {
        // demo-install-0002 lands in bucket 68 for salt "canary-v2" (checked in CohortTests).
        let routes = table(version: 1, ("chat", [
            binding("pct68", rollout: Rollout(percent: 68, salt: "canary-v2")),
            binding("pct69", rollout: Rollout(percent: 69, salt: "canary-v2")),
            binding("needs16", rollout: Rollout(minimumAppVersion: try appVersion("1.6"), percent: 100, salt: "x")),
            binding("ga"),
        ]))
        let oldApp = try makeRouter(bakedIn: routes, appVersion: "1.4")
        let oldPlan = try await oldApp.plan(for: "chat")
        XCTAssertEqual(oldPlan.candidates.map(\.id), ["pct69", "ga"])
        XCTAssertEqual(oldPlan.skipped.map(\.reason), [
            .outsideRolloutCohort(bucket: 68, percent: 68),
            .appVersionBelowMinimum(try appVersion("1.6")),
        ])

        let newApp = try makeRouter(bakedIn: routes, appVersion: "1.6.0")
        let newPlan = try await newApp.plan(for: "chat")
        XCTAssertEqual(newPlan.candidates.map(\.id), ["pct69", "needs16", "ga"])
    }

    // MARK: - Session pinning

    func testSessionStaysOnItsModelWhenANewTablePromotesAnother() async throws {
        let signer = TestSigner()
        let x = binding("x")
        let y = binding("y")
        let fetcher = StubFetcher()
        let store = try RoutingTableStore(bakedIn: table(version: 1, ("chat", [x, y])), verifier: try signer.verifier(),
                                          fetcher: fetcher, clock: ManualClock())
        let router = ModelRouter(store: store, context: ClientContext(appVersion: try appVersion("1"), installID: "i"))
        let upstream = ScriptedUpstream()

        let first = try await router.execute("chat", session: "A") { try await upstream.call($0) }
        XCTAssertEqual(first.binding, x)
        await fetcher.enqueue(.envelope(try signer.sign(table(version: 2, ("chat", [y, x])))))
        let refreshed = await router.refreshTable()
        XCTAssertEqual(refreshed, .updated(version: 2))

        let again = try await router.execute("chat", session: "A") { try await upstream.call($0) }
        XCTAssertEqual(again.binding, x, "the conversation keeps its model and its prompt cache")
        XCTAssertEqual(again.plan.honoredPin, "x")
        let fresh = try await router.execute("chat", session: "B") { try await upstream.call($0) }
        XCTAssertEqual(fresh.binding, y, "new conversations get the new primary")
        let sessionless = try await router.execute("chat") { try await upstream.call($0) }
        XCTAssertEqual(sessionless.binding, y)
    }

    func testTransientFailureServesFromFallbackButKeepsThePin() async throws {
        let router = try makeRouter(bakedIn: table(version: 1, ("chat", [binding("x"), binding("y")])))
        let upstream = ScriptedUpstream()
        _ = try await router.execute("chat", session: "A") { try await upstream.call($0) }

        await upstream.set("x", .transient(retryAfter: nil))
        let blip = try await router.execute("chat", session: "A") { try await upstream.call($0) }
        XCTAssertEqual(blip.binding.id, "y")

        await upstream.set("x", .ok)
        let back = try await router.execute("chat", session: "A") { try await upstream.call($0) }
        XCTAssertEqual(back.binding.id, "x", "the pin survived the blip")
    }

    func testPinIsDroppedWhenItsModelIsRetired() async throws {
        let router = try makeRouter(bakedIn: table(version: 1, ("chat", [binding("x"), binding("y")])))
        let upstream = ScriptedUpstream()
        _ = try await router.execute("chat", session: "A") { try await upstream.call($0) }
        await upstream.set("x", .retired)
        let moved = try await router.execute("chat", session: "A") { try await upstream.call($0) }
        XCTAssertEqual(moved.binding.id, "y")
        XCTAssertEqual(moved.plan.honoredPin, "x", "the pin was still good when this request was planned")
        let next = try await router.execute("chat", session: "A") { try await upstream.call($0) }
        XCTAssertEqual(next.plan.honoredPin, "y", "the session re-pinned as soon as its model was retired")
        XCTAssertNil(next.plan.droppedPin)
        let calls = await upstream.calls
        XCTAssertEqual(calls, ["x", "x", "y", "y"])
    }

    func testPinIsDroppedWhenItsBindingLeavesTheTableOrTheRollout() async throws {
        let signer = TestSigner()
        let x = binding("x")
        let xRolledBack = binding("x", rollout: Rollout(percent: 0, salt: "rollback"))
        let y = binding("y")
        let fetcher = StubFetcher()
        let store = try RoutingTableStore(bakedIn: table(version: 1, ("chat", [x, y])), verifier: try signer.verifier(),
                                          fetcher: fetcher, clock: ManualClock())
        let router = ModelRouter(store: store, context: ClientContext(appVersion: try appVersion("1"), installID: "i"))
        let upstream = ScriptedUpstream()

        _ = try await router.execute("chat", session: "A") { try await upstream.call($0) }
        _ = try await router.execute("chat", session: "B") { try await upstream.call($0) }
        await fetcher.enqueue(.envelope(try signer.sign(table(version: 2, ("chat", [xRolledBack, y])))))
        let toV2 = await router.refreshTable()
        XCTAssertEqual(toV2, .updated(version: 2))
        let rolledBack = try await router.execute("chat", session: "A") { try await upstream.call($0) }
        XCTAssertEqual(rolledBack.plan.droppedPin, "x", "a rollback to 0% moves pinned sessions too")
        XCTAssertEqual(rolledBack.binding, y)

        await fetcher.enqueue(.envelope(try signer.sign(table(version: 3, ("chat", [y])))))
        let toV3 = await router.refreshTable()
        XCTAssertEqual(toV3, .updated(version: 3))
        let removed = try await router.execute("chat", session: "B") { try await upstream.call($0) }
        XCTAssertEqual(removed.plan.droppedPin, "x")
        XCTAssertEqual(removed.binding, y)
    }

    func testRouterPrunesBreakerStateWhenANewTableDropsABinding() async throws {
        let signer = TestSigner()
        let b = binding("b")
        let c = binding("c")
        let fetcher = StubFetcher()
        let store = try RoutingTableStore(bakedIn: table(version: 1, ("chat", [b, c])), verifier: try signer.verifier(),
                                          fetcher: fetcher, clock: ManualClock())
        let router = ModelRouter(store: store, context: ClientContext(appVersion: try appVersion("1"), installID: "i"))
        let upstream = ScriptedUpstream(["b": .rejected])
        for _ in 0..<2 { _ = try await router.execute("chat") { try await upstream.call($0) } }
        let quarantined = try await router.plan(for: "chat")
        XCTAssertEqual(quarantined.skipped.map(\.reason), [.quarantined])

        await fetcher.enqueue(.envelope(try signer.sign(table(version: 2, ("chat", [c])))))
        _ = await router.refreshTable()
        _ = try await router.plan(for: "chat")  // the router prunes state for bindings v2 doesn't list

        await fetcher.enqueue(.envelope(try signer.sign(table(version: 3, ("chat", [b, c])))))
        _ = await router.refreshTable()
        let relisted = try await router.plan(for: "chat")
        XCTAssertEqual(relisted.candidates.map(\.id), ["b", "c"], "b's quarantine was forgotten when v2 dropped it")
    }

    func testRouterTimesBreakersWithAMonotonicClockByDefault() async throws {
        let store = try RoutingTableStore(bakedIn: table(version: 1, ("chat", [binding("a")])),
                                          verifier: try TestSigner().verifier(), fetcher: StubFetcher())
        let router = ModelRouter(store: store, context: ClientContext(appVersion: try appVersion("1"), installID: "i"))
        let clock = await router.clock
        XCTAssertTrue(clock is MonotonicClock, "a wall clock here would let device clock changes move cool-downs")
    }

    func testBreakerTimingUsesTheInjectedRouterClock() async throws {
        // The store's wall clock jumps back an hour; the breaker, timed by the router's own clock, is unaffected.
        let wall = ManualClock()
        let breakerClock = ManualClock()
        let store = try RoutingTableStore(bakedIn: table(version: 1, ("chat", [binding("a"), binding("b")])),
                                          verifier: try TestSigner().verifier(), fetcher: StubFetcher(), clock: wall)
        let router = ModelRouter(store: store, context: ClientContext(appVersion: try appVersion("1"), installID: "i"),
                                 health: BindingHealthBook(random: SequenceRandom([0.5])), clock: breakerClock)
        let upstream = ScriptedUpstream(["a": .transient(retryAfter: 30)])
        _ = try await router.execute("chat") { try await upstream.call($0) }
        wall.advance(-3_600)
        let plan = try await router.plan(for: "chat")
        XCTAssertEqual(plan.skipped.map(\.reason), [.coolingDown(until: breakerClock.now().addingTimeInterval(30))])
        breakerClock.advance(31)
        let after = try await router.plan(for: "chat")
        XCTAssertEqual(after.candidates.map(\.id), ["a", "b"])
    }

    /// Two requests planned under v1 are held on fallback c after b rejected both. Two confirmed rejections
    /// would quarantine b. Meanwhile v2 drops b; `relistBeforeFinish` decides whether v3 lists it again before
    /// or after the requests finish. Tier "other" carries live state (d cooling down) that must survive.
    private func lateOutcomeScenario(relistBeforeFinish: Bool) async throws -> (chat: RoutePlan, other: RoutePlan) {
        let signer = TestSigner()
        let fetcher = StubFetcher()
        let clock = ManualClock()
        let other = ("other", [binding("d"), binding("e")])
        let store = try RoutingTableStore(bakedIn: table(version: 1, ("chat", [binding("b"), binding("c")]), other),
                                          verifier: try signer.verifier(), fetcher: fetcher, clock: ManualClock())
        let router = ModelRouter(store: store, context: ClientContext(appVersion: try appVersion("1"), installID: "i"),
                                 clock: clock)
        let gate = Gate()
        let upstream = ScriptedUpstream(["b": .rejected, "c": .gated(gate), "d": .transient(retryAfter: 300)])

        async let first = router.execute("chat") { try await upstream.call($0) }
        async let second = router.execute("chat") { try await upstream.call($0) }
        await eventually { await gate.waiting == 2 }
        _ = try await router.execute("other") { try await upstream.call($0) }  // d now cools down for 300 s

        await fetcher.enqueue(.envelope(try signer.sign(table(version: 2, ("chat", [binding("c")]), other))))
        _ = await router.refreshTable()
        _ = try await router.plan(for: "chat")  // prunes b
        if relistBeforeFinish {
            await fetcher.enqueue(.envelope(try signer.sign(table(version: 3, ("chat", [binding("b"), binding("c")]), other))))
            _ = await router.refreshTable()
            _ = try await router.plan(for: "chat")  // b listed again, with fresh state
        }

        await gate.release()
        _ = try await first
        _ = try await second

        if !relistBeforeFinish {
            await fetcher.enqueue(.envelope(try signer.sign(table(version: 3, ("chat", [binding("b"), binding("c")]), other))))
            _ = await router.refreshTable()
        }
        return (try await router.plan(for: "chat"), try await router.plan(for: "other"))
    }

    func testALateOutcomeCannotResurrectStateForABindingTheTableDropped() async throws {
        let plans = try await lateOutcomeScenario(relistBeforeFinish: false)
        XCTAssertEqual(plans.chat.candidates.map(\.id), ["b", "c"], "b comes back healthy")
        guard case .coolingDown = plans.other.skipped.first?.reason else {
            return XCTFail("live state for a listed binding must survive, got \(plans.other.skipped)")
        }
    }

    func testALateOutcomeIsNotRecordedAgainstABindingRelistedAfterItWasPlanned() async throws {
        let plans = try await lateOutcomeScenario(relistBeforeFinish: true)
        XCTAssertEqual(plans.chat.candidates.map(\.id), ["b", "c"], "evidence from before the drop doesn't count after the relist")
        guard case .coolingDown = plans.other.skipped.first?.reason else {
            return XCTFail("live state for a listed binding must survive, got \(plans.other.skipped)")
        }
    }

    /// Drops `id` from tier "chat" (v2) and lists it again (v3), planning after each so the router sees both.
    private func dropAndRelist(_ id: String, keeping other: String, router: ModelRouter, fetcher: StubFetcher,
                               signer: TestSigner) async throws {
        await fetcher.enqueue(.envelope(try signer.sign(table(version: 2, ("chat", [binding(other)])))))
        _ = await router.refreshTable()
        _ = try await router.plan(for: "chat")
        await fetcher.enqueue(.envelope(try signer.sign(table(version: 3, ("chat", [binding(id), binding(other)])))))
        _ = await router.refreshTable()
        _ = try await router.plan(for: "chat")
    }

    func testAStaleProbeDoesNotFreeTheProbeSlotOfABindingRelistedSinceItWasReserved() async throws {
        let signer = TestSigner()
        let fetcher = StubFetcher()
        let clock = ManualClock()
        let store = try RoutingTableStore(bakedIn: table(version: 1, ("chat", [binding("a"), binding("b")])),
                                          verifier: try signer.verifier(), fetcher: fetcher, clock: ManualClock())
        let router = ModelRouter(store: store, context: ClientContext(appVersion: try appVersion("1"), installID: "i"),
                                 health: BindingHealthBook(random: SequenceRandom([0.5])), clock: clock)
        let upstream = ScriptedUpstream(["a": .transient(retryAfter: nil)])
        for _ in 0..<3 { _ = try await router.execute("chat") { try await upstream.call($0) } }
        clock.advance(60)
        let oldGate = Gate()
        await upstream.set("a", .gated(oldGate))
        async let oldProbe = router.execute("chat") { try await upstream.call($0) }  // probes a under v1
        await eventually { await oldGate.waiting == 1 }

        try await dropAndRelist("a", keeping: "b", router: router, fetcher: fetcher, signer: signer)
        await upstream.set("a", .transient(retryAfter: nil))
        for _ in 0..<3 { _ = try await router.execute("chat") { try await upstream.call($0) } }
        clock.advance(60)
        let newGate = Gate()
        await upstream.set("a", .gated(newGate))
        async let newProbe = router.execute("chat") { try await upstream.call($0) }  // probes a under v3
        await eventually { await newGate.waiting == 1 }

        await oldGate.release()
        _ = try await oldProbe
        let during = try await router.plan(for: "chat")
        XCTAssertEqual(during.skipped.map(\.reason), [.probeInFlight], "the old probe must not free the new probe's slot")

        await newGate.release()
        let probed = try await newProbe
        XCTAssertEqual(probed.binding.id, "a")
        let after = try await router.plan(for: "chat")
        XCTAssertEqual(after.candidates.map(\.id), ["a", "b"], "the current probe still closes the breaker")
    }

    func testAStaleProbeReservedDuringTheCurrentListingStillFreesItsSlot() async throws {
        // R is planned under v1 but reaches "a" only after v3 listed it again and its fresh breaker cooled down,
        // so R takes the current listing's probe. Its outcome is stale evidence, but the slot is still freed.
        let signer = TestSigner()
        let fetcher = StubFetcher()
        let clock = ManualClock()
        let store = try RoutingTableStore(bakedIn: table(version: 1, ("chat", [binding("x"), binding("a")])),
                                          verifier: try signer.verifier(), fetcher: fetcher, clock: ManualClock())
        let router = ModelRouter(store: store, context: ClientContext(appVersion: try appVersion("1"), installID: "i"),
                                 health: BindingHealthBook(random: SequenceRandom([0.5])), clock: clock)
        let gate = Gate()
        let upstream = ScriptedUpstream(["x": .gatedThenTransient(gate)])
        async let stale = router.execute("chat") { try await upstream.call($0) }  // planned under v1: [x, a]
        await eventually { await gate.waiting == 1 }

        await fetcher.enqueue(.envelope(try signer.sign(table(version: 2, ("chat", [binding("x"), binding("y")])))))
        _ = await router.refreshTable()
        _ = try await router.plan(for: "chat")
        await fetcher.enqueue(.envelope(try signer.sign(table(version: 3, ("chat", [binding("a"), binding("y"), binding("x")])))))
        _ = await router.refreshTable()
        _ = try await router.plan(for: "chat")
        await upstream.set("a", .transient(retryAfter: nil))
        for _ in 0..<3 {
            let served = try await router.execute("chat") { try await upstream.call($0) }
            XCTAssertEqual(served.binding.id, "y")
        }
        clock.advance(60)  // a is half-open under v3

        await upstream.set("a", .ok)
        await gate.release()
        let probed = try await stale
        XCTAssertEqual(probed.attempts.map(\.bindingID), ["x", "a"], "x failed, then R probed a")
        let plan = try await router.plan(for: "chat")
        XCTAssertFalse(plan.skipped.map(\.reason).contains(.probeInFlight), "the stale probe freed the slot it held")
        let next = try await router.execute("chat") { try await upstream.call($0) }
        XCTAssertEqual(next.binding.id, "a", "a can be probed again")
    }

    func testAStaleRetirementIsStillRecordedAfterARelist() async throws {
        let signer = TestSigner()
        let fetcher = StubFetcher()
        let store = try RoutingTableStore(bakedIn: table(version: 1, ("chat", [binding("c"), binding("d")])),
                                          verifier: try signer.verifier(), fetcher: fetcher, clock: ManualClock())
        let router = ModelRouter(store: store, context: ClientContext(appVersion: try appVersion("1"), installID: "i"),
                                 clock: ManualClock())
        let gate = Gate()
        let upstream = ScriptedUpstream(["c": .gatedThenRetired(gate)])
        async let late = router.execute("chat") { try await upstream.call($0) }  // planned under v1
        await eventually { await gate.waiting == 1 }

        try await dropAndRelist("c", keeping: "d", router: router, fetcher: fetcher, signer: signer)
        await gate.release()
        let served = try await late
        XCTAssertEqual(served.binding.id, "d")
        let plan = try await router.plan(for: "chat")
        XCTAssertEqual(plan.candidates.map(\.id), ["d"])
        XCTAssertEqual(plan.skipped.map(\.reason), [.modelRetired], "retirement is a fact about the model, so a stale 404 still counts")
    }

    func testSessionPinsEvictTheLeastRecentlyUsedSession() {
        var pins = SessionPins(capacity: 2)
        pins.set("x", for: "A")
        pins.set("x", for: "B")
        pins.touch("A")
        pins.set("y", for: "C")
        XCTAssertEqual(pins.count, 2)
        XCTAssertEqual(pins.binding(for: "A"), "x")
        XCTAssertNil(pins.binding(for: "B"))
        XCTAssertEqual(pins.binding(for: "C"), "y")
        XCTAssertEqual(SessionPins(capacity: -4).capacity, 1)
    }

    func testRouterPinCapacityBoundsMemory() async throws {
        let store = try RoutingTableStore(bakedIn: table(version: 1, ("chat", [binding("x")])), verifier: try TestSigner().verifier(),
                                          fetcher: StubFetcher(), clock: ManualClock())
        let router = ModelRouter(store: store, context: ClientContext(appVersion: try appVersion("1"), installID: "i"), pinCapacity: 8)
        for index in 0..<50 {
            _ = try await router.execute("chat", session: SessionID("s\(index)")) { $0.id.rawValue }
        }
        let count = await router.pinCount
        XCTAssertEqual(count, 8)
    }

    // MARK: - Concurrency

    func testOnlyOneConcurrentCallProbesAHalfOpenBinding() async throws {
        let clock = ManualClock()
        let router = try makeRouter(bakedIn: table(version: 1, ("chat", [binding("a"), binding("b")])), clock: clock)
        let upstream = ScriptedUpstream(["a": .transient(retryAfter: nil)])
        for _ in 0..<3 { _ = try await router.execute("chat") { try await upstream.call($0) } }
        clock.advance(60)  // past any cool-down: "a" is half-open

        let gate = Gate()
        await upstream.set("a", .gated(gate))
        async let probe = router.execute("chat") { try await upstream.call($0) }
        await eventually { await gate.waiting == 1 }

        // While the probe is suspended, a second call must not also probe "a".
        let concurrent = try await router.execute("chat") { try await upstream.call($0) }
        XCTAssertEqual(concurrent.binding.id, "b")
        XCTAssertEqual(concurrent.plan.skipped.map(\.reason), [.probeInFlight])

        await gate.release()
        let probed = try await probe
        XCTAssertEqual(probed.binding.id, "a")
        let plan = try await router.plan(for: "chat")
        XCTAssertEqual(plan.candidates.map(\.id), ["a", "b"], "the successful probe closed the breaker")
    }

    func testAFailedProbeReopensTheBreakerAndFreesTheProbeSlot() async throws {
        // If the router handed back `.normal` instead of the probe reservation, the failed probe would leave
        // the slot taken and "a" would be skipped as probeInFlight forever.
        let clock = ManualClock()
        let router = try makeRouter(bakedIn: table(version: 1, ("chat", [binding("a"), binding("b")])), clock: clock)
        let upstream = ScriptedUpstream(["a": .transient(retryAfter: nil)])
        for _ in 0..<3 { _ = try await router.execute("chat") { try await upstream.call($0) } }
        clock.advance(60)

        let probe = try await router.execute("chat") { try await upstream.call($0) }
        XCTAssertEqual(probe.attempts.map(\.bindingID), ["a", "b"], "the probe went to a, failed, and b served")
        let reopened = try await router.plan(for: "chat")
        guard case .coolingDown = reopened.skipped.first?.reason else {
            return XCTFail("expected a to be cooling down again, got \(reopened.skipped)")
        }

        clock.advance(60)
        await upstream.set("a", .ok)
        let recovered = try await router.execute("chat") { try await upstream.call($0) }
        XCTAssertEqual(recovered.binding.id, "a", "the probe slot was freed, so the next probe could run")
    }

    func testCandidateRetiredWhileAnEarlierAttemptWasSuspendedIsNotCalled() async throws {
        // "b" (chat) and "c" (other) share a model. While call 1 waits on "a", call 2 learns that model is gone.
        let shipped = table(version: 1, ("chat", [binding("a"), binding("b", model: "shared")]),
                            ("other", [binding("c", model: "shared"), binding("d")]))
        let router = try makeRouter(bakedIn: shipped)
        let gate = Gate()
        let upstream = ScriptedUpstream(["a": .gatedThenTransient(gate), "c": .retired])

        async let first = router.execute("chat") { try await upstream.call($0) }
        await eventually { await gate.waiting == 1 }
        let second = try await router.execute("other") { try await upstream.call($0) }
        XCTAssertEqual(second.binding.id, "d")

        await gate.release()
        do {
            _ = try await first
            XCTFail("expected exhaustion: 'a' failed and 'b' must be skipped")
        } catch let error as RoutingError {
            guard case .exhausted(_, let attempts) = error else { return XCTFail("got \(error)") }
            XCTAssertEqual(attempts.map(\.bindingID), ["a"])
        }
        let calls = await upstream.calls
        XCTAssertFalse(calls.contains("b"), "the plan listed 'b', but it was re-checked after the await")
    }
}
