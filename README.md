# RoutingPlane

**Your shipped binary will outlive the model it calls.** RoutingPlane is a Swift package for the client half of a model-routing control plane. It keeps an iOS app's AI features working after a model is retired or a request parameter is removed, with no App Store release.

[![CI](https://github.com/rajatslakhina/model-routing-control-plane-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/rajatslakhina/model-routing-control-plane-kit/actions/workflows/ci.yml)
![Swift 6](https://img.shields.io/badge/Swift-6-orange) ![iOS 17+ · macOS 14+](https://img.shields.io/badge/platforms-iOS%2017%2B%20%C2%B7%20macOS%2014%2B-blue)

**Demo app:** [model-routing-control-plane-demo-app](https://github.com/rajatslakhina/model-routing-control-plane-demo-app). A separate iOS app that depends on this package from GitHub and replays the 30 Nov retirements, and shows signed-table updates and session pinning, on three screens (with screenshots).

## Why this matters

On 30 November 2026 Anthropic retired Claude Sonnet 4.5 on the API and ended fast mode for Claude Opus 4.8 ([model deprecations](https://platform.claude.com/docs/en/resources/model-deprecations)). Server code got a one-line fix. An iOS app that compiled `"claude-sonnet-4-5"` or `speed: "fast"` into its binary had no server to fix: the feature broke on every phone running that build, and some of those phones won't update for months.

The model ID is a dependency that can disappear on a vendor's schedule, and the app binary is the hardest place to change it. This package moves the choice out of the binary.

- Features ask for a **capability tier** (`chat.fast`, `reasoning.deep`), never a model ID.
- A **signed, versioned routing table** maps each tier to an ordered fallback chain of model bindings (model + parameters + prompt-template version + rollout rule).
- The app ships a **baked-in copy** of that table for a cold start with no network, revalidates it in the background, and keeps the newest table it has verified.
- At request time the **router** walks the chain with per-binding circuit breakers, remembers retired models, and keeps each conversation on one model so it doesn't lose its prompt cache.

## The 30 Nov replay

`testShippedTableSurvivesThe30NovRetirementAndFastModeRemoval` runs a table an app could have shipped in October against an API that answers the way the 30 Nov changes imply. The error responses are simulated (see [Limits](#honest-limits)).

| Request | Model IDs compiled in | RoutingPlane, same baked-in table |
|---|---|---|
| `chat.fast` #1 | `claude-sonnet-4-5` → 404, feature broken | Sonnet 4.5 → 404 → model retired → `claude-haiku-4-5` serves |
| `chat.fast` #2 | 404 again, on every request | Sonnet 4.5 skipped without a call; Haiku serves |
| `reasoning.deep` #1 | Opus 4.8 + `speed: fast` → 400, broken | fast binding → 400 → plain Opus 4.8 serves the same request |
| `reasoning.deep` #2 | 400 again | fast binding → 400 → Opus serves; second confirmed rejection quarantines it |
| `reasoning.deep` #3 | 400 again | fast binding skipped; Opus serves |

The retired model costs one call per process; the removed parameter costs two (plus any requests that were already in flight when that evidence arrived). When the routing service then publishes a fixed table, those bindings disappear from the chain on every phone at its next refresh.

## Design

```
 Feature ──"chat.fast"──▶ ModelRouter ──plan──▶ RoutingTableStore ──▶ baked-in │ disk cache │ network
                              │                       ▲                         (Ed25519-verified,
                              │                       └── single-flight refresh   version must rise)
                              ▼
                   HealthTracking (per binding)
                   breakers · retired models · quarantine
                              │
                              ▼
                     operation(binding) ──▶ your Messages API client
```

| Type | Responsibility |
|---|---|
| `RoutingTable`, `TierRoute`, `ModelBinding`, `Rollout` | The data model, with `validate()` and hard size limits (256 KiB payload, 64 tiers, 8 candidates per tier). |
| `SignedRoutingTable`, `Ed25519TableVerifier` | Verifies the exact signed bytes against a keyring of trusted public keys, then decodes and validates. |
| `RoutingTableStore` (actor) | Baked-in → cache → network. Stale-while-revalidate, single-flight refresh, failure backoff, strictly increasing versions. |
| `BindingHealthBook` (`HealthTracking`) | Circuit breaker per binding, retired-model set, evidence-based quarantine. Injectable. `beginAttempt` returns an `AttemptReservation` (`.normal` or `.probe`) that the router hands back with the outcome. |
| `DefaultFailureClassifier` (`FailureClassifying`) | Maps an error to `modelUnavailable`, `requestRejected`, `transient`, `fatal` or `cancelled`. Injectable. |
| `ModelRouter` (actor) | `plan(for:session:)` and `execute(_:session:operation:)`: rollout eligibility, the fallback chain, session pinning. Times breakers with `MonotonicClock` by default. |
| `RoutingPlaneUI` (separate product) | The demo's SwiftUI screens and simulated services. The core module has no UI dependency. |

### Decisions and trade-offs

**Tiers, not model IDs.** A tier is a product promise ("fast chat"). The routing service owns which model keeps it. *Rejected:* a remote-config string per feature. It still puts one model ID on the device with no fallback chain, no health tracking and no signature.

**Cohorts are computed on the device.** A rollout is `{percent, salt, minimumAppVersion}`. The device hashes `salt:installID` with FNV-1a 64 into a bucket from 0 to 99. So every install downloads the *same* table. The table can sit behind a CDN, and the signature means the CDN can't alter it. *Rejected:* server-side per-user tables, which need an origin request per user and leak cohort membership into caching. *Rejected:* Swift's `Hasher`, which is seeded per process, so installs would change cohort on every launch. A known-answer test pins the published FNV vectors, and a negative-control test shows that check fails for `Hasher`.

**Verify bytes, then decode.** The signature covers the payload exactly as received. *Rejected:* re-encoding the decoded table to check it, which depends on two JSON encoders agreeing byte for byte.

**Versions only go up.** The store accepts a table only if its version is higher than the one it holds. That rejects a replayed older table even though its signature is valid. The floor is whatever this install holds: after a reinstall or a wiped cache it falls back to the baked-in version (see [Limits](#honest-limits)). The cost: the service rolls back by re-publishing old content under a new version number. A newer baked-in table (a new app build) also beats an older disk cache.

**Stale beats older.** A stale table is still the newest verified one. The store serves it at once and revalidates in the background. It never falls back to the older baked-in copy because time passed. Automatic retries back off from 5 s to 300 s after failures; `refresh()` (on foreground, say) skips the backoff. *Trade-off:* a signed table has no expiry, so a phone that can't reach the service keeps using it. That covers the offline case, and also an attacker who blocks updates (a freeze attack). It's deliberate, because a model API rejecting a retired model is already handled per request.

**Three kinds of failure, three memories.**
- *Transient* (429, 529, 5xx, timeouts): a per-binding breaker opens after 3 consecutive failures. The cool-down's ceiling starts at 2 s and doubles each time a probe fails and the breaker reopens, capped at 120 s. The cool-down itself uses *equal jitter* (half the ceiling fixed, half random), so the first one is 1 to 2 s, a fleet of phones doesn't retry in lockstep, and no cool-down rounds to zero. A `Retry-After` opens the breaker at once, capped at 600 s, and sets a server hold that neither a late success nor a later probe failure ends: a late success closes the breaker but can't send traffic back early (`testALateSuccessDoesNotCutAServerRetryAfterShort`). A cap of 0 means `Retry-After` is ignored. After the cool-down, exactly one request probes. `beginAttempt` hands out a `.probe` reservation, and only that reservation's outcome can free the probe slot or reopen the breaker. A late result from a request that started before the breaker opened never frees the probe slot and never raises the backoff ceiling. A `Retry-After` it carries is still honoured, and a later probe failure can't shorten that window. A late success closes the breaker, because it is evidence, but an outstanding probe keeps its slot until its own outcome arrives, even across a later reopen (`testLateResultsFromAttemptsThatStartedBeforeTheBreakerOpenedDoNotTouchTheProbe`, `testLateFailuresDoNotLengthenTheNextCooldown`, `testAFailedProbeNeverShortensARetryAfterRecordedWhileItWasOut`, `testALateSuccessClosesTheBreakerButTheOutstandingProbeKeepsItsSlotAcrossCycles`).
- *Model unavailable* (404 `not_found_error`): the **model** is retired for the process. Every binding that uses it is skipped, even if a table lists it again.
- *Rejected* (other 4xx): a 400 might be the caller's request or this binding's parameter. The router doesn't guess. It tries the next candidate. If a later candidate serves the **same request**, that is evidence against the rejecting binding. Two such confirmations, with no success in between, quarantine it. If every candidate rejects, the request is at fault: the router throws `allCandidatesRejected` and blames no binding.
- *Fatal* (401, 403) and *cancellation* stop the chain and rethrow the original error. No other model fixes bad credentials.

**Session pinning, for prompt-cache affinity.** After a successful call the session is pinned to the binding that served it. A new table that promotes a different primary applies to new conversations; an ongoing one keeps its model, so it keeps its cached prefix. A transient failure serves that one request from a fallback but keeps the pin. The pin moves only when its binding leaves the table, drops out of the install's rollout (so a rollback to 0% still moves everyone), or fails permanently. Pins sit in a bounded LRU (512 sessions by default).

**Concurrency.** Both the store and the router are actors. `execute` suspends once per attempt, and other calls run during that suspension. So the router doesn't trust anything it read before the `await`: it re-reserves each binding with `beginAttempt` immediately before using it. That is also how the half-open probe stays single: a second concurrent call sees `probeInFlight` and falls through to the next candidate (`testOnlyOneConcurrentCallProbesAHalfOpenBinding`). Breaker state is pruned to the newest table's bindings when the table version moves forward; a `plan()` that resumes holding an older snapshot never prunes, so it can't wipe state for bindings in the newer one. An outcome from a request planned before the router last saw a binding enter its table (the router planned against a table that dropped it, and perhaps one that listed it again, while the request was in flight) isn't recorded as evidence. The router learns of tables only when it plans, so a drop and relist it never planned against counts as continuous listing; nothing was pruned in that case, so there is nothing to resurrect. Such outcomes are dropped whether they land while the binding is absent or after it is listed again (`testALateOutcomeCannotResurrectStateForABindingTheTableDropped`, `testALateOutcomeIsNotRecordedAgainstABindingRelistedAfterItWasPlanned`). A model retirement is always recorded (`testAStaleRetirementIsStillRecordedAfterARelist`). A stale probe frees its slot only if it reserved that slot during the binding's current listing (`testAStaleProbeReservedDuringTheCurrentListingStillFreesItsSlot`), so it can't free a newer probe's slot (`testAStaleProbeDoesNotFreeTheProbeSlotOfABindingRelistedSinceItWasReserved`). Refreshes are single-flight: eight concurrent `refresh()` calls make one network request (`testConcurrentRefreshesShareOneNetworkRequest`).

**Bounded by construction.** Tables are size-limited. Breaker state is pruned to the current table's bindings whenever the table version moves forward. Pins are LRU-bounded. The retired-model set has a backstop cap. Arithmetic that could trap is clamped: failure counters saturate, backoff exponents are capped, jitter and `Retry-After` reject non-finite values, and cohort buckets come from `UInt64 % 100`.

## Capacity, back of the envelope

These are assumptions to argue with, not measurements. Take 10 M daily installs, 4 foreground sessions each, and a 1-hour `refreshAfterSeconds`. That's about 40 M conditional table requests a day: roughly 460 per second on average, maybe 1.5 K per second at peak. Nearly all are "not modified" answers with no body. Because the table is identical for every install, a CDN can serve it, and the origin sees only cache misses after each new version. A full table with 10 tiers is a few KB, well under the 256 KiB limit. The model API sees no extra traffic from routing, except one 404 per process per retired model and two 400s per removed parameter (plus whatever was already in flight).

## Failure modes

| Failure | What the client does |
|---|---|
| Model retired | One 404 (plus requests already in flight), then the model is skipped for the process; fallback serves |
| Parameter removed from one model | Next candidate serves; quarantined after 2 confirmed rejections |
| Malformed request | Every candidate rejects → `allCandidatesRejected`; no binding blamed |
| Overload / rate limit | Breaker with jittered cool-down; `Retry-After` honoured (≤ 600 s); one probe at a time |
| Bad credentials | Stops at once and rethrows the 401/403 |
| Routing service down | Keeps the current table; background retries back off from 5 s to 300 s |
| Forged or tampered table | Rejected (`badSignature`, `unknownKey`); current table kept |
| Replay of a signed table older than the one this install holds | Rejected (`versionNotNewer`) |
| Future table schema | Rejected (`unsupportedSchema`, read from the payload before the full decode); current table kept |
| Tampered disk cache | Re-verified on load and ignored |
| Device clock changed | Breakers and `Retry-After` holds are timed with `MonotonicClock` (`ContinuousClock`), which the wall clock can't move, so they're unaffected. The table store uses the wall clock: a jump back past the last confirmation marks the table stale, so it revalidates (failure backoff can delay that by at most 300 s); a smaller jump can postpone revalidation by at most one refresh interval |
| Cold start with no network | Baked-in table |

## Usage

```swift
.package(url: "https://github.com/rajatslakhina/model-routing-control-plane-kit.git", from: "2.1.1")
```

```swift
import RoutingPlane

let store = try RoutingTableStore(
    bakedIn: AppRouting.bakedIn,                       // compiled in: the cold-start copy
    verifier: try Ed25519TableVerifier(trustedKeys: ["routing-2026": publicKeyBytes]),
    fetcher: MyRoutingClient(),                        // conforms to RoutingTableFetching
    persistence: FileTablePersistence(fileURL: cacheURL)
)
let router = ModelRouter(store: store, context: ClientContext(appVersion: appVersion, installID: installID))

let result = try await router.execute("chat.fast", session: conversationID) { binding in
    try await messages.send(model: binding.model, parameters: binding.parameters,
                            template: binding.promptTemplateVersion, maxTokens: binding.maxOutputTokens)
}
show(result.value)   // result.binding, result.attempts and result.plan say how it was served
```

Your networking layer throws `UpstreamError(statusCode:errorType:message:retryAfter:)` for HTTP errors. To map your API's errors differently, pass your own `FailureClassifying`.

## Honest limits

- **Client only.** This repo has no routing service. Signing, publishing, server-side rate limits and token budgets, and *automatic* rollback when error rates or time-to-first-token get worse all live on a server you'd build. The client side of a rollback (dropping a binding's percent to 0) is supported and tested.
- **The error mapping is an assumption.** `DefaultFailureClassifier` treats 404 `not_found_error` as "model gone" and other 4xx as "rejected". Check that against the responses your API version actually returns. The demo and the tests use simulated responses in that shape, not captured ones.
- **A request-caused 400 can still quarantine a healthy binding.** Evidence counts when a later candidate serves the same request. If two prompts in a row are too long for the primary's context window and a larger-window fallback serves both, the primary is quarantined until the table drops it, and every short prompt then pays the fallback's cost. A classifier that knows your API's request-specific errors (prompt too long, say) can return `fatal` for them (stop and surface the error to the caller) instead of `requestRejected`.
- **Replay protection is only as strong as the version this install remembers.** After a reinstall, a wiped cache or `persistence: nil`, the floor is the baked-in version, so any validly signed table newer than that is accepted, including a superseded one. There is also no signed expiry, so an attacker on the path can withhold newer tables. A Keychain-backed version floor and a signed `expiresAt` would close both gaps.
- **Injecting a wall clock into the router weakens its breaker timing.** `BindingHealthBook` then ignores any deadline more than a minute beyond its larger cap (600 s by default), because that can only come from a backwards jump. The next outcome recorded for that binding clears the deadline. If none is recorded before the wall clock catches up, the stale deadline applies again, for at most about 11 minutes. The default `MonotonicClock` avoids all of this.
- **No per-attempt timeout.** The router doesn't time out `operation`. A half-open probe that never returns keeps its binding in `probeInFlight` for the rest of the process, so the operation you pass must enforce a timeout (URLSession's request timeout, say).
- **Health is per process.** Retired models, breakers and quarantines are not persisted. After a relaunch, a retired model listed in the table costs one more 404. A refreshed table that drops it costs nothing.
- **Key rotation needs one app release ahead.** The keyring is compiled in. To rotate, ship the next public key before signing with it. Revoking a leaked key needs an app update.
- **Sample model IDs.** The demo and tests use real-looking model names as sample data. Which models exist is the routing service's business, not this package's.
- `FileTablePersistence` does synchronous file I/O inside an `async` method. The table is at most 256 KiB, but a large app might move this off the calling executor.

## Verification

- `swift build -Xswiftc -warnings-as-errors` and `swift test` (86 XCTest tests) on macOS, plus `xcodebuild` for the iOS Simulator. CI runs the same commands on every push to `main` and on every pull request: see the [Actions tab](https://github.com/rajatslakhina/model-routing-control-plane-kit/actions).
- **Negative controls.** The properties this README leans on (stable cohort hashing, tamper rejection, sticky retirement) are checked by functions in `PropertyChecks.swift`. `NegativeControlTests` runs each check against a deliberately broken implementation: the per-process `Hasher`, a verifier that skips the signature, and a health tracker that treats 404 as transient. Each check must report violations, so none of them can pass vacuously.

## License

MIT
