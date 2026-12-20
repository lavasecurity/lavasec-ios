# The DNS tier scaffold

**Canonical.** This document defines what T0, T1 and T2 mean. Every resolver decision in the
app — which resolver is asked, in what order, on which interface, and what a surface calls it —
derives from these three tiers. New DNS behaviour is expressed as a rule about a tier, not as a
new policy type beside them.

## The three tiers

The scaffold numbers the **user's intent**, not the order of attempts in a given session.

| Tier | What it is | Where it comes from | Exists when |
| --- | --- | --- | --- |
| **T0** | The chained upstream's own resolver | the WireGuard profile's `DNS =` | only while chaining is latched |
| **T1** | The resolver the user selected | `resolverPresetID` + the `customResolver*` fields | always |
| **T2** | The fallback the user selected — what answers the names T1 could not | `fallbackToDeviceDNS`, or `usesEncryptedDeviceDNSFallback` + `fallbackResolverPresetID`; which one follows T1 | whenever the user has enabled it |

Two consequences follow, and they are the whole point of numbering intent rather than attempts:

- **A tier keeps its number in every mode.** The resolver in Settings is T1 whether or not
  chaining is on. Turning chaining on does not renumber it; it inserts T0 *above* it.
- **A tier is a setting, so only the user moves it.** Lava may decline to reach a tier — no
  upstream, a refused egress, an unreachable resolver — and it may fall past one. It never
  rewrites which resolver a tier names, and no surface may report a tier as though the user had
  changed it (`ChainedSurfaceState`, PR #636).

For a two-profile stack, T0 uses the full profile's usable DNS entries (row 2
when both are full), or the first profile when both are split. Its packets follow the stack's fixed
destination selection; a full profile anywhere disables physical T1/T2 fallback.
This is not domain/suffix-specific DNS routing. See `wireguard-chain.md`.

## The ladder

Resolution walks downward and stops at the first rung that serves.

```
chained, latched            DNS-only
────────────────────        ────────────────────
T0  upstream DNS =          (absent)
 ↓  through the tunnel
T1  user's resolver         T1  user's resolver
 ↓  physical, split only     ↓  physical
T2  enabled selected        T2  enabled selected
    fallback, if any            fallback, if any
 ↓
(fail closed, INV-DNS-1)    (fail closed, INV-DNS-1)
```

The ladder never fails open (`INV-DNS-1`). Running out of rungs is a refusal, not a bypass.

Cache admission shares `DNSResolverSmokeProbe.indicatesServedAnswer` with live service evidence:
only structurally valid NOERROR/NODATA or NXDOMAIN replies may enter, using the full EDNS RCODE.
Errors remain uncacheable even with answer records or an authority SOA, so replay cannot bypass
fresh recovery attempts. TTL and negative-SOA bounds apply after this shared gate.
`DNSResponseCacheTests.testCacheAdmissionUsesTheWholeResponseCodeForEverySectionShape` and
`testCacheRefusesRepliesTheSharedServiceValidatorCannotAccept` enforce the boundary.

### T2 is one optional, explicitly selected rung

DNS settings presents T1 and optional T2 as an ordered list. Each choice is a
provider/transport pair; either tier may be Device DNS, a built-in alternative,
or a validated custom resolver (Plus). Two alternatives may be stacked. An exact
duplicate is rejected. Removing T1 promotes T2; the final remaining row cannot
be removed. In edit mode, the panel footer offers Add with one row and Swap order
with two, using the same action scaffold as the VPN profile list. Swaps remain
pending until Save and Cancel discards them. Editing and picker/custom drafts
never publish partial ladders. In normal mode each numbered row has a native switch.
Inactive rows keep their provider and position; at least one row must stay active,
enforced at the configuration boundary as well as by disabling the last active switch.
The effective ladder skips inactive rows without changing their saved order. Toggle
commits reuse the resolver reload/route reapply path; editing and Swap wait for Save.
Backup schema 3 retains inactive selections; older clients refuse that schema.

`usesExplicitDNSTiers` marks configurations saved by this editor. Before that
marker exists, the legacy transport-dependent toggle semantics remain unchanged:
Device DNS uses `usesEncryptedDeviceDNSFallback`; other primaries use
`fallbackToDeviceDNS`. Dormant preferences never become active during migration.
With explicit tiers, those existing fields encode the single secondary choice:
Device DNS or an alternative in `fallbackResolverPresetID` and its custom fields.
`ResolverTierTwo` still resolves exactly one rung and its nested plan has no fallback.

System DNS profile selection is separate from this local resolution ladder. Its
DoT/DoH provider controls system lookups while Guard is stopped; Guard captures its
exact endpoints while running. Profile installation and system selection are read
back independently. Saving a changed provider automatically reconnects an active Guard through its existing
intent-fenced lifecycle, so endpoint routes follow the new profile. A stopped Guard stays off.

### What differs between the two columns

Only **T0's presence** and **T1's egress**. While chained, T1 is a separate rung on the
PHYSICAL interface and is permitted only under a split tunnel
(`ChainedResolverEgress.permitsTierOneFallbackOnPhysicalInterface`, `INV-CHAIN-5`); under a full
tunnel there is no T1 rung at all, because the leak it would cause is the thing chaining was
turned on to prevent. In DNS-only mode T1 is simply the plan's own route and runs physically by
the ordinary ladder.

Whatever rung sits beneath T1 is the same in both columns, and while chained it runs on the
RUNG'S own interface rather than the orchestrator's (`INV-CHAIN-7`).

### Permission, answer meaning, and health are separate

The implementation follows [infra PR #340](https://github.com/lavasecurity/lavasec-infra/pull/340).
Before each transition, the same live lifecycle, latch, path, whole-query deadline,
enabled selection, filtering and configured egress rules must still permit it.
A full-tunnel hop anywhere in the chain forbids physical T1/T2 fallback. Split mode
also requires the user's existing DNS fallback preference. No result grants a new interface.

An authorized lower tier may run after silence, connection/send/receive failure,
temporary interface or socket unavailability, exhausted usable endpoints, backoff,
or the current tier's time budget. A tier that never sent a packet remains a local
failure; advancing does not manufacture peer failure evidence. An unusable T1 does
not remove an independently usable selected T2. Global worker/port exhaustion,
stopped or replaced ownership, and whole-query expiry stop the ladder. Missing
encrypted endpoints never substitute plain DNS or a public resolver that the user
did not select. Existing bounded endpoint recovery remains the owner of backoff.

Matched malformed replies may advance; wrong-source or mismatched replies do not
authorize immediate fallback. UDP truncation takes the supported bounded retry to
the same resolver first. The full EDNS RCODE and EDE evidence are inspected together:
explicit block or DNSSEC/validation evidence forbids a second view even alongside
an operational hint. EDE Not Ready, No Reachable Authority and Network Error can
justify operational fallback. Bare REFUSED/SERVFAIL and unknown errors require
the existing independent resolver-wide outage evidence. These verdicts never
silently change the chosen transport or relax TLS verification.

Ordinary valid NXDOMAIN and NOERROR/NODATA remain terminal and remain service
evidence for their own tier. A positive answer followed by HTTP/TLS failure does
not start another DNS ladder. `DNSFallbackResponseTests`,
`ResolverOrchestratorTests.testLocalTierUnavailabilityCanUseAuthorizedFallbackWithoutPeerFailure`,
`testStoppedExpiredExhaustedOrUnmatchedTierCannotMultiplyFallbackWork`,
`testEmptyEncryptedEndpointsSkipToExplicitFallbackWithoutTransportDowngrade` and
`testOperationalErrorsRequireCredibleEvidenceAtBothTierTransitions` enforce these boundaries.

### Exact Wi-Fi portal exception

Registry revision 1 contains only `deltawifi.com` and `wifi.delta.com`; it is not a
suffix, redirect or arbitrary captive-network rule. A matching IN-class A/AAAA
address-negative may continue through the enabled saved ladder toward Device DNS
only on a currently satisfied Wi-Fi path, with usable Device DNS captured for the
current path epoch, an enabled Device DNS tier, and permitted physical egress.
The original name and every reachable alias must independently pass filtering
and exact-registry admission. HTTPS/SVCB, unrelated or private
names, unregistered aliases, invalid graphs, explicit policy and DNSSEC failures
receive no exception. The first enabled tier completing the requested address
family can serve; a fixed T1 positive does not force an extra Device DNS query.

Current profiles contain resolver addresses and `AllowedIPs`, not exclusive DNS
suffix ownership. `AllowedIPs` cannot establish which names a resolver owns. The
exact public registry protects ordinary private and unknown names, but the model
cannot detect an operator's private override of these same two public hostnames.
Arbitrary managed-domain routing remains outside this change; adding ownership
metadata later must add its admission gate before these lookups can continue.

Only a valid selected Device DNS response with the requested-family terminal
address earns Device portal-rescue credit. A CNAME-only answer, an address in an
unrelated section, a negative or a failed rescue preserves the original valid
negative and its cache lifetime. A DNS address does not establish web connectivity.
Cache/coalescing context includes the current network, route/resolver identity,
capture ownership and versioned operational/portal admission; changing that context
cannot replay an earlier permission. Operational fallback and portal admission have
independent policy flags and registry revision in `DNSFallbackQueryContext.cacheIdentity`.

An empty system read while Lava owns DNS cannot refresh capture ownership. A usable
cold capture may bind once to the monitor's first satisfied path; later handoffs or
masked wake reads cannot relabel it. A fresh usable capture establishes new ownership.
Fresh capture ownership is required for the portal negative-answer exception. Ordinary
queries retain the existing UR-55 behavior: preserved Device DNS addresses remain usable
under the normal route, backoff and bounded health/recovery owners. A stale provenance
flag alone never empties their execution plan or strands an otherwise working resolver.
`dnsFallbackPathEpoch` advances on every delivered path callback, including callbacks
whose visible properties look unchanged. This conservative DNS capture/cache fence
is separate from the health/backoff path epoch; it neither resets peer evidence nor
uses a coarse Wi-Fi/cellular label as proof that DNS belongs to the same network.
`DNSPortalTierFallbackTests.testAllEightPublicFixturesPermitOnlyTheScopedDeviceDNSContinuation`,
`testEveryCurrentNetworkAndExistingTierPermissionIsRequired`,
`testUnregisteredOrFilteredAliasCannotExpandPhysicalScope`,
`ResolverOrchestratorTests.testFailedPortalRescuePreservesOriginalNegativeAndRawTierEvidence`,
`testOrdinaryAndPrivateNegativesStayTerminalWithPortalContext` and
`DeviceDNSCaptureProvenanceTests` qualify this exception.

## Naming rules

- Identifiers say `tierZero`, `tierOne`, `tierTwo` and mean exactly the rows above. A tier token
  in a name is a claim about the user's setting, so it must be true in both modes.
- Code that means "whichever tier this session's runtime plan was built from" says **`planned`**,
  never a tier number. `planned` is T0 while chained and T1 while DNS-only — deliberately
  relative, because the plan builder has already resolved it and a number there would be false in
  one of the two modes.
- Diagnostics and log events use the same tokens (`chained-tier-one-relatched`), so a capture can
  be read against this table.

### The numbering this replaces

Before PR #637 the code numbered **attempts within a chained session** and started at one, so the
same setting carried different numbers in different modes:

| old name | meant | now |
| --- | --- | --- |
| "tier-1" | the plan's primary route | `planned` (T0 chained, T1 DNS-only) |
| "tier-2", `tierTwo*` | the chained physical rung — the user's own resolver | **T1**, `tierOne*` |
| "tier-3" | the encrypted fallback | **T2** |

`AppConfiguration.chainedTierTwoFallbackEnabled` was renamed to `chainedTierOneFallbackEnabled`;
its encoded key is pinned to the old spelling, because the numbering was wrong and the persisted
configuration is not.

The old scheme is why `AppConfiguration` had to carry the sentence *"the ONE selection the user
makes — serves both modes, tier-1 in DNS-only and tier-2 while chained"*, and why
`ChainedResolverEgress` had to carry *"there the chosen resolver IS tier-1"* as an aside. Both
were describing one setting with two numbers. Under this scaffold neither sentence is needed.

## Request lifetime across tiers

T0, T1 and T2 consume one lookup budget. Forwarding and broker work have eight active
slots, at most 128 queued jobs / 512 KiB, and a 12-second continuous-clock deadline.
Each admitted tier receives at most two seconds, capped by that same original
deadline. Endpoint failover, bootstrap and TCP retry share the tier's time; returning
to a tier cannot replenish it. An unsent tier-budget expiry can advance with neutral
health evidence; whole-query expiry remains terminal. `ResolverTierExecutionBudgetTests`
checks the distinction and immutable per-tier deadlines.
Coalesced clients share the first lookup's remaining lifetime; the waiter owner caps
256 clients, 16 per key, and 1 MiB including query/key bytes and metadata allowance.
These small independent limits bound outage bursts below the extension's ~50 MiB
process ceiling; they do not reserve memory or replace the separate filter/engine budgets.
A macOS allocation sample of the package owners under 10,000 distinct 4 KiB queries
retained 1,750,224 bytes with 126 waiters and 118 pending jobs. The waiter value was
96 bytes, within the 128-byte metadata allowance. This measures the queue/registry
sample, not the complete NetworkExtension process or its physical-device peak.

Overload and expiry return SERVFAIL to current clients. Runtime reset purges queued
jobs; stopped lifecycles cannot write old responses. Active work retains its slot until
its transport callback finishes. Completion identities prevent a late response from
settling a fresh lookup of the same name. Every new attempt rechecks the original
runtime and deadline while preserving the tier's existing egress rules. Encrypted work
that expires before sending is neutral for endpoint health and keeps its connection
pool. Completed attempts still contribute evidence after client expiry, once only,
without counting a late answer as delivered service or fallback rescue. See `INV-DNS-6`.
A validated DoH reply processed after its attempt deadline is withheld from the client
and ends the ladder: its hidden answer may carry a negative or policy verdict that
cannot authorize another authority. It still proves peer liveness, without backoff or
connection-pool reset. `ResolverTierEvidenceTests.testReplyAfterDeadlineProvesPeerLivenessWithoutClaimingService`
enforces the distinction between terminal execution and a resolver failure.

## Enforcement

- `DNSTierScaffoldTests` — the tier tokens keep their canonical meanings and the retired
  numbering does not return to DNS code.
- `INV-CHAIN-5` — chained DNS egresses through the tunnel, with T1-under-split as the one named
  exception.
- `INV-CHAIN-7` — the T1 rung runs the full ladder beneath it, on its own interface.
- `INV-DNS-1` — the bottom of the ladder is a refusal.

### Tier-owned health and recovery

Execution and recovery use the same canonical tier identity. `DNSResolutionResult.tierEvidence`
seals each raw T0, T1 and T2 leg before fallback attempts or replies merge. A promoted Device
DNS fallback is still T2. Runtime promotion uses the same selected T2 as per-query fallback:
an explicit alternative wins over a stale Device fallback flag in restored settings. Device
mode requires a selected Device tier; a promoted or solely enabled T2 advertises no lower
execution leg or cache suffix. The restored-configuration cases in `DNSResolverRuntimePlanTests`
cover explicit provider precedence, legacy Device mode and terminal selected Device mode.
Each leg carries its resolver source, actual egress, lifecycle/latch
identity, send/launch path epoch, and its own service/reply/failure/refusal outcome. A physical
rung whose destinations follow profile `AllowedIPs` reports tunnel or mixed egress, rather
than claiming that every socket admitted by the split exception is physically carried.

`ResolverTierHealth` keeps independent bounded counters and repair state for all three tiers.
T2 rescuing a query cannot clear T1's failure; T0 serving a different query cannot clear T2's.
Valid NOERROR/NODATA/NXDOMAIN is service evidence for its own tier. A source-matched reply
without service ends that tier's no-response condition but retains separate rejection evidence.
Policy refusal, suppression, abandoned work and expiry before sending do not establish a
resolver failure. A completed reply after the client deadline is liveness, not delivered service.

Recovery follows the tier's resolver capability:

| Resolver source | Typed repair owner | Cold restart grant |
| --- | --- | --- |
| T0 upstream | Existing chained session/outage supervisor | Its existing bounded session/surrender ladder |
| Fixed T1 or T2 endpoint | Existing endpoint backoff/recovery launch | Never from fixed endpoint failure alone |
| Physical Device DNS at T1 or T2 | In-place capture, then guarded cold recapture | A fresh independent failure confirms the first failure |

A Device timeout is evidence about one lookup, not proof that the resolver stopped answering.
The 2026-10-02 EVA Air capture showed concurrent Device lookups replying while another timed
out and caused a restart. The first real no-response failure therefore records suspicion and
requests confirmation of that same configured tier. Confirmation must reach the wire after
the first failure was observed. Concurrent failures and UDP/TCP retries within one lookup
cannot confirm each other. DNS-queue sequences order send admission and observed completion;
no elapsed-time window or wall-clock threshold decides whether confirmation is independent.

A same-tier reply retires the suspicion, including a resolver-declared error or a reply after
the client deadline. A failure sent before a newer Device reply cannot re-establish silence
when it eventually completes. Source-matched UDP and TCP replies are observed before a retry
or another endpoint can delay the leg, including truncated or mismatched DNS replies that
prove reachability without service. Raw replies retain their original observation order
through slower leg or lower-tier completion; historical counters still record the lookup's
actual outcome.

The Device grant is independent of aggregate connectivity. The provider requires current
lifecycle/latch/path evidence, permitted physical egress, available filtering, a satisfied live
path, and attempted addresses that still belong to the captured network resolvers and are
outside profile coverage. Full/strict tunnels, mixed/tunnel egress, masked capture alone,
missing/forbidden addresses and resolver-declared errors cannot grant cold recapture.

A granted recapture restarts only when the addresses in use came from an earlier route. The
capture records the route epoch it was read on (`DeviceDNSCaptureProvenance.captureRouteEpoch`;
the route epoch advances when the route changes, not on every path callback). Read on the
current route with no route change since, a restart would read on the same route again, so
the tree keeps checking instead (`ConnectivityRecoveryInputs.deviceCaptureOnCurrentRoute`).
The internet check is not consulted, so a captive network behaves as before. What this gives
up: a network that changes its resolver addresses without a route change, and a Wi-Fi swap
the path cannot distinguish, are no longer repaired by an automatic restart. The in-place
read cannot see either, because it is masked while the tunnel owns DNS (`INV-DNS-5`). They
recover at the next route change, tunnel restart or manual reconnect.

One owned confirmation uses the existing Device executor and captured resolver addresses.
It is scoped to the failed tier and rechecks its physical allowance, destination coverage,
runtime, lifecycle, latch and path before sending or observing a reply. Context replacement
retires admission; outstanding work retains its slot until completion or discard. Generic
physical health probes remain suspended while chained. Full/strict tunnels cannot run this
confirmation. Local send failures, backoff and synthetic probe timeouts are neutral; a canary
reply establishes liveness without crediting service delivered to a client. Confirmation
returns after its first source-matched reply, without a TCP retry to complete a client answer.
Organic lookups retain their normal UDP/TCP behavior. Legacy Device recovery triggers use
this same confirmation rule.

One coordinator commits every process restart. It revalidates the scoped Device grant on a
fresh DNS queue turn, shares the persisted 90-second cooldown and 600-second attempt window
with wedge recovery, and caps unproductive recaptures at three per window. A single timer
requests fresh confirmation at the next budget opportunity; a stored timeout cannot cancel
the tunnel merely because its cooldown expired. A same-tier reply retires the no-response
opportunity; path, configuration, latch and lifecycle changes retire the entire observation
context. A fallback-mode promotion within the same configured ladder does not erase failure
evidence.

Productive recapture credit requires an accepted, deliverable Device DNS response. T0 or a
fixed alternative cannot erase its attempt. Credit reduces the window count but preserves a
separate durable cooldown marker. The shared snapshot and connectivity diagnostics expose
per-tier counters, actual routes, evidence times and typed repair status without queried names,
resolver endpoints or network identifiers.

The existing tier pane publishes the latest local admission reason and its own
timestamp separately from the last actual resolver observation. A socket failure or
missing usable capture says why the tier could not run, without incrementing
peer failures, refreshing an old peer timestamp, or inventing a repair grant. A
current local skip with no initiated repair shows "Not started" rather than "Not needed";
an existing real deferred repair remains visible under its original freshness gate.
A later neutral event with no admission reason clears the previous local explanation.
`ResolverTierEvidenceTests.testLocalAdmissionReasonsStaySeparateFromPeerHealthAndRepair`
and `testAbandonedWireAttemptClearsPriorAdmissionWithoutRewritingPeerHealth`, together
with `DNSResolverTierHealthPresentationTests`, enforce this distinction.

Numeric fallback diagnostics also persist independently of verbose debug-log eviction
and domain-history consent: the last 24 hourly aggregates and eight incident summaries
share a 128 KiB cap. Finite fields retain tier, transport/egress, attempted/sent/selected
facts, result/reason, query type, full RCODE, requested-address presence, timing and
capture provenance. They contain no names, endpoints, network identities or profile
data. Local exports include `dns-fallback-history-*.json` and existing build/source
provenance in the manifest. Clear all local logs clears this history through a durable
cross-process watermark that also rejects callbacks originating before the clear;
turning domain/count logging off does not erase or suppress numeric decisions.
`DNSFallbackHistoryTests` covers retention, bounded decoding, privacy, export and clear replay.

`ResolverTierEvidenceTests`, `ResolverOrchestratorTests`, `TunnelSelfReconnectPolicyTests`,
`DNSResolverTierHealthSnapshotTests`, `DNSResolverTierHealthPresentationTests` and
`ResolverTierRecoverySourceTests` enforce the execution, admission, persistence and pane seams.

### Encrypted endpoint recovery

DoH, DoT, and DoQ use the existing resolver backoff owner. Healthy alternatives retain
priority. When every permitted endpoint is suppressed, the owner grants at most one recovery
launch per second across concurrent queries, choosing the first endpoint in the caller's
order. A failed launch does not walk the rest of the suppressed list. The normal endpoint
penalties and lifecycle/latch/egress gates still apply; a recovery grant never authorizes a
physical fallback in full-tunnel mode. This applies to both the selected resolver and an
encrypted fallback. `ResolverBackoffPolicyTests`, `ResolverOrchestratorTests`, and
`ResolverBackoffRecoverySourceTests` cover the policy, ladder, and provider isolation.

### Answer aliases and filtering

The shared response path checks reachable answer-section CNAME and queried HTTPS/SVCB
names before forwarding or caching. `DNSResponseAliases` reuses the bounded wire-name
reader, caps retained alias descriptors at 128 and traversal at 16 lookup nodes after the
question, and refuses malformed targets, cycles and over-limit graphs before caching. A permitted
question receives SERVFAIL when its aliases cannot be inspected safely.
Unrelated owners and authority/additional records do not become filter targets.

Each client response, including a cache hit, uses the current filter snapshot and pause
state. Each name retains its existing explicit-allow and threat-guardrail precedence;
allowing a question does not implicitly allow a different destination named by a resolver.
A current pause permits would-block aliases with a short TTL; resumed protection blocks
them. Bootstrap responses keep their existing precedence. The same path serves DNS-only
and chained modes without changing tier selection or egress permissions.

Forwarded queries record their final filtering decision at settlement. The startup latency
metric stays at dispatch, including the distinct paused-forward label; it does not measure
upstream response time. Wake replays carry
the existing recorded-decision marker; a discarded upstream attempt cannot double-count
the eventual answer. Resolver-failure evidence excludes clients served replacement blocks.
This inspects DNS names, not IP traffic, HTTPS content or in-app encrypted DNS.

### Unavailable filtering notice

Warm-artifact reuse, compatible last-known-good fallback and temporary loading stay silent.
The tunnel confirms current service after the full fallback search. Shared artifact triage
also requires a fresh app repair outcome for the current configuration: selected rules
still exceed the budget after refresh, or a custom source requires a permitted foreground
refresh. A 30-second debounce and recent blocked client query establish sustained impact;
they do not establish that recovery is exhausted. Unknown causes, ordinary source/network
failures and active repair stay silent. This applies to DNS-only and chained sessions.

The notice names the required selection review or custom-source refresh. App-side refresh can
download and publish rules; the tunnel's cache-only compiler cannot fetch missing lists and
is deliberately suppressed while the chained engine is resident. An over-budget selection or
unavailable custom source may need further review; opening Lava does not guarantee repair. A usable
warm artifact never needs a precautionary notification or a forced foreground refresh.

Recovery, temporary pause and session end clear the notice without waiting for a resolver
probe. The
provider rechecks its lifecycle, failure, preferences and foreground state after permission
lookup. The app rechecks shared history across notification suspension points so a pending
resolver notice cannot overwrite the higher-priority filter incident. The notice contains no
domains and only opens the Guard page; it cannot change protection or complete onboarding.
Only successful system submission records delivery. One in-flight submission and the
existing 60-second grace bound retries; current history and posture are rechecked on completion.
Executable policy tests cover grace, freshness and deduplication. Source checks and simulator
compilation cover wiring; physical notification delivery remains a device-QA item.

### Coverage and essential services

DNS filtering applies to queries Lava receives. In-app encrypted DNS and direct IP
connections can bypass name filtering, including with chaining. DNS activity can originate
in the background and does not establish page visits. Settings and activity screens state
these limits explicitly.

Downloaded catalog and custom lists retain all valid domain rules, including Apple,
sign-in and Lava service domains. There are no built-in service-domain exemptions.
Explicit allowed exceptions override ordinary list and manual blocks; reviewed threat
guardrails retain their separate precedence. Parser rules version 5 invalidates parsed
caches and prepared snapshots that omitted service-domain rules. Existing raw payloads
can be parsed again without requiring an upstream content change.

### Ordered two-hop WireGuard chains

For two active profiles, T0 follows the full provider (the second for two full
profiles) or the first of two split profiles. Its transport follows the ordered routing
model. Physical T1/T2 fallback requires every active profile to be split
tunnel, as well as the user's fallback consent. A full-tunnel entry therefore
blocks physical fallback even with a split exit. See [WireGuard chains](wireguard-chain.md)
for capture scope, secret storage, and the transport contract.

### Independent internet evidence

A satisfied physical path and a DNS reply do not verify internet access. The unified
`ConnectivityHealthSupervisor` includes `InternetPathHealth` alongside DNS, link and
chained data-path evidence. The provider publishes its verdict through the existing
`ProtectionStatusPublication` contract; Guard and the activity log consume that status.
The diagnostics panel distinguishes the check result and its completion time from DNS
success. Failed or expired checks say **Internet unverified**, not offline or captive:
a network outage, endpoint block, system DNS profile or other interference can all prevent
verification. Actual link loss and existing DNS repair states retain their precedence.

The shared publication identity and heartbeat belong to every provider lifecycle, including
DNS-only fallback. Chained mode persists that same identity with its existing crash marker;
DNS-only proves its writer identity through fenced live IPC without creating a chained marker.
The app retains canonical publication ownership in both modes, with the same ordering and
expiry rules. Legacy providers without a DNS-only publication retain their health projection.

Sampling consults `DNSHealthAuthority.physicalInterfaceHealthProbesMayRun`: it runs only
in DNS-only mode, including after chained surrender. It never opens a physical exception
while chaining is latched (full or split). Chained forwarding remains the existing tunnel
supervisor's responsibility. This is independent evidence, not T3: positive DNS followed
by failed HTTPS does not advance or reorder the T0/T1/T2 ladder.

A sample makes HTTPS HEAD requests to `example.com` and `cloudflare.com`, with normal
certificate validation and TLS 1.2 or later, bound to the observed physical interface.
Either can verify access by returning a complete 2xx/3xx header; one blocked endpoint does not condemn the path. Redirects are not followed. Requests contain
no cookies, user domains, account identifiers or telemetry; results stay in local health
and user-exported diagnostics. These fixed requests are necessary to distinguish local
DNS success from external connectivity. They are bounded to two connections, six seconds
and 4 KiB of response headers per endpoint. The existing five-second status heartbeat
schedules checks every five minutes after success; failure retries back off from 30 seconds
to five minutes. Consequently, silent loss on an otherwise unchanged DNS-only path can
take up to about five minutes to appear. A successful check is limited evidence about
these endpoints, not a guarantee that every destination is reachable.

Each delivered path observation invalidates prior evidence and outstanding work. A
five-second admission floor bounds callback storms. The existing surrender recovery owner
requires fresh evidence from that same path before admission, persistence and final cancel;
its on-demand, lifecycle, recoverable-reason and rolling-budget guards still apply. A later
successful check can resume recovery on an unchanged path after network authorization is
restored. Repeated healthy samples do not initiate further recovery attempts. No new restart loop or network-specific exception is introduced.

### DNS-profile preparation and recovery

DNS-profile route discovery is a startup prerequisite under `INV-DNS-7`. A pending
provider is not evidence that filtering is active: the shared `ProtectionStatusPublication`
carries its startup phase and Guard shows **Preparing network** while discovery waits.
Before connected identity is available, only this negative claim may be read, within the
same ten-second lease, current boot and observed startup boundary. It grants no connected
ownership or recovery authority.

Each interface-bound discovery evaluation retains its five-second deadline. Equivalent
`NWPath` callbacks preserve the in-progress evaluation; a changed path retires its old
connection and token. Initial capture still requires both interface evaluations to settle.
No timeout, working DNS probe, or independent Internet check approves an unknown NAT64
capture destination (`INV-DNS-7`).

One cellular case can settle on the profile's native IPv6 literal. After a continuous
one-second IPv4 `ENETDOWN` wait, a second unsent UDP socket evaluates that literal on
the same required interface. Both the monitor and the ready socket must show a satisfied
IPv6-only cellular path, the original socket must still be waiting with no IPv4 support,
and the effective IPv6 destination must match the profile exactly. The normal capture
set retains both configured literals. The IPv4 socket keeps observing for delayed NAT64
and an admitted translation follows the normal serialized route update. A changed path,
stop or failed discovery retires the observations in flight. Neither readiness signal
proves a DNS reply, Internet reachability or a usable VPN peer.

The first 45 seconds of an incident use bounded active retry pacing. After four failed
evaluations or expiry of that window, preparation enters **Waiting for network setup**,
with a five-second evaluation after each 30-second quiet interval. Budget expiry does not
fail `startTunnel` and does not request provider replacement. The start remains pending,
with no claim that filtering is active. iOS may still end a pending provider independently.
A boot-scoped record reserves work before evaluation and retains the original incident
boundary and pacing across that replacement. Explicit Guard retry/new boot resets it;
successful startup clears it. A meaningful path transition can expedite a retained wait
with the same five-second floor; it cannot duplicate an in-flight evaluation. Cancelled
scheduled work also checks its schedule generation before acting.

Independent Internet diagnostics may run during preparation under the existing physical
health authority only. Their evidence cannot clear surrender or cancel the unfinished
provider; those recovery commits also require completed startup. The one startup-completion
boundary revalidates current Internet evidence, even if repeated healthy samples consumed
the original verification edge while waiting. Ordinary healthy polling remains edge-triggered.
Physical self-reconnect stands down during preparation. WireGuard construction follows successful discovery so
its outage budget is not consumed by a separate prerequisite.

The [shared recovery decision](connectivity-recovery.md) distinguishes pending automatic
work from blocked setup. A blocked setup or a confirmed user-owned repair offers Reconnect
and a separate Turn off. Active configuration disables input. Authorization rechecks the
current recovery grant and explicit intent. Pending setup, forwarding verification,
automatic recovery, slow service and functioning fallbacks cannot offer a competing restart.

The QA tunnel samples at most one cellular mismatch per provider lifecycle. The original
IPv4 discovery socket must still be waiting with ENETDOWN at the deadline, and a verified
HTTPS result must be at most 15 seconds old on the same cellular interface and current
path epoch. The four-second comparison uses the configured profile endpoints. It records
address families, path capabilities, waiting reasons, timing and binding equality in the
device log. UDP readiness measures local path evaluation only. The TCP control may open
a connection but sends no application data. A system-synthesized candidate is evaluated
only on the original interface and never enters the capture set. A missing candidate
does not prove the carrier lacks NAT64. No comparison result feeds health or recovery.

Suspended and post-wake revalidation use **Checking protection**, without
borrowing old healthy evidence or reporting an outage solely from suspension. Explicit
network loss and failure retain precedence; missing/expired publications remain unavailable.

Session-ending diagnostics record the classifier-approved cause, origin, runtime condition,
session/verification ordinals, and ages of authenticated/forwarded evidence. They contain
no queried domains, endpoint addresses, network identities or credentials. Physical-device
validation remains necessary for the iOS/carrier-specific ENETDOWN condition; deterministic
replay verifies the recovery contract, not a repair of the operating system's radio state.
