# Connectivity and recovery

**Change one tree.** `ConnectivityHealthSupervisor.decide(_:inputs:now:)` in
[ConnectivityRecovery.swift](../../Sources/LavaSecKit/ConnectivityRecovery.swift) selects the next action.
Make changes to diagnosis, precedence, action ownership and recovery eligibility there.
Add a regression to `ConnectivityRecoveryTests` for every new branch.

## Decision order

1. Exclude an inactive provider. A pause prevents ordinary recovery. The one exception
   is retiring routes for a terminally surrendered VPN whose engine has already stopped.
   Path loss defers that cleanup until a usable path returns. It consumes no DNS attempt
   and never enables protection. A working authorized DNS answer ends the DNS incident.
2. **Network.** If either the physical monitor or applied health has no usable path, wait.
   This includes Airplane Mode without usable Wi-Fi. A missing path cannot identify the radio setting.
   Remote resolver rejection or silence alone cannot authorize a process restart.
3. **Lava.** Observe the result of the complete permitted [DNS ladder](dns-tiers.md).
   A failure at T0 or T1 stays in tier history even when a lower tier serves the client.
   Check an uncovered lookup. Try an in-place reread and independently confirm an eligible
   Device tier. Keep chained verification and forwarding repair with the existing driver.
   A cooldown with quota remaining stays here. Use the persisted budget's retry time to
   request new evidence. A timer, network change or relaunch cannot prove service.
4. **User.** Offer Reconnect for a confirmed actionable repair when the budget is spent
   or automatic relaunch is unavailable, and for blocked setup. A spent quota wins over
   a simultaneous cooldown. Check the publication, connected epoch and intent again at execution.

Raw resolver counters produce a ResolverHealthAssessment. That type can request another
measurement and cannot authorize an action. Only the provider delivers or clears
connectivity notifications. The foreground app only requests permission.

The decision records service, step, severity and any restart budget. The step determines
the owner. The publisher attaches it to the provider's existing boot, lifecycle, revision
and lease. Sleep counts against that lease. Renew on every heartbeat and before
the wake handler returns, even if service looks identical. Guard, Live Activity, shortcuts, activity history and notification delivery must
consume that decision. Inactive, missing, superseded and expired publications grant no action.
Guard keeps Turn off independent. A stale tap never turns into a different action.
A Live Activity restart during blocked setup must observe the provider renew its grant
after seeing the connecting session. Check explicit intent under the mutation fence
before writing ON. An accepted foreground reconnect advances the intent revision.

An attempted restart can still be refused. Reserve the cancellation only after admission
under the shared lifecycle fence. Recheck boot readiness within its bounded window.
For an already cleared surrender, retry the completion on the heartbeat with fresh path
evidence and a fresh store read. Never clear a second surrender to finish a deferred one.

## Extension points

| Component | Responsibility |
| --- | --- |
| Resolver orchestrator and tier evidence | Authorized egress, order, matching answers, client deadlines and independent per-tier grants |
| Path monitor | Retire stale permissions and probe tokens on every callback. Reset transport and idle-check backoff on actual route change, including a new interface of the same kind. A retained T0 answer keeps its recovery scope |
| Replay queue | Keep the original deadline and bounded queue. Wait offline, expire once, and reclassify on the settled current path |
| Chained driver and boot policy | Verify and repair their own transports. Persist specialist transition eligibility and limits |
| DNS state queue | Gather facts and run the tree again before committing. Only `commitRecovery` may cancel a provider for recovery |

## Tunnel DNS evidence after a path callback

Classify the callback once with `PathCallbackChange` and ask `PathScopedEvidence` how long
each fact may live (`INV-PATH-1`). Never compare kinds, interface indices or epochs at a
new site. New state the callback must retire gets an entry there, with a lifetime.

A repeated Wi-Fi or wired callback leaves a T0 answer on probation instead of retiring it.
The provider records when (`tunnelAnswerProbationSince`, set by the first such callback only)
and passes it to the tree as a fact. The tree keeps the answer's status, selects
`verifyTunnelDNS`, and treats the answer as missing once
`tunnelAnswerProbationSeconds` have passed. A T0 answer or a current unanswered idle check
ends the probation. A check fenced out by a later callback only returns its pacing slot, and
the bound ends what is left. Do not add a timer for this: the bound is evaluated in `decide`
on every read, so published status follows on the next heartbeat.

Work that leaves the DNS queue or waits captures one `EvidenceStamp` (lifecycle and path
epoch) where it starts and compares it with `liveEvidenceStamp` where it acts. Do not carry
and compare the two counters separately.

Measure waits, holds and backoff on the continuous clock (`MonotonicDeadline`, the
publication clock). A direct `Date()` comparison in the provider must be listed in
`WallClockExpirySourceTests` with the reason a clock step cannot hurt it.

Always retire physical evidence, pending query ownership, driver probe results in flight,
Device grants and the previous recovery scope. A repeated satisfied cellular callback can
preserve a successful T0 answer only when the routed index and binding still match.
The tree checks the answering provider, session, transport and verification epoch again
on every decision. A different Wi-Fi network can reuse the same interface index.
Require fresh evidence on every Wi-Fi callback, loss of signal and network switch.
Read the driver's live identity at admission and completion, including backup-only and
empty completions. A delivered backup can disarm the DNS hold opened by its own
transport even if that hold retired its runner. The driver retires this exception on
roam, wake or window retirement. It cannot authorize positive service on a new tunnel.
Score endpoint backoff separately using the path epoch at each send.

Keep both measurements on the same bounded T0 executor. Only the tree chooses which to run.

- **Verify idle service** with `verifyTunnelDNS` when a chain lacks a current DNS answer
  or awaits authenticated peer traffic after wake. Settle and heartbeat share a two-second
  work budget per request and back off at 5, 10, 30 and 60 seconds. Only a check that stays
  current and goes unanswered spends backoff. A check fenced out by a path callback, scope
  change or discard returns its slot after the work budget, and a route change forgets
  earned backoff. Otherwise path churn alone would outlast the ten-second bound below. A usable, matching
  answer can verify DNS. Neither outcome counts as client demand, a delivered reply,
  general VPN forwarding or a restart attempt. The driver still verifies peer traffic.
- **Confirm an existing outage** with `checkTunnelDNS`. Only this step can take a driver
  claim and submit a wire outcome to its silence detector.

The provider bounds uninterrupted active checking to ten seconds across repeated
callbacks. If proof is still missing it publishes unavailable and continues measuring.
Only new evidence can resolve the diagnosis. Suspension does not spend the wake window.
If iOS omits wake, the Focus poll or a current DNS-only packet consumes the pending sleep
through the same resolver resume path and restarts the heartbeat. A later wake
can renew status without resetting those resolvers twice. Clear checking time at
the suspension boundary so the first resumed observer gets a fresh window.

If the chain has no physical alternative, the heartbeat can request one T0 check
after two distinct unanswered client names and the driver's existing 21-second interval.
A current wire outcome is required. The canary supplies no name diversity or delivery credit.
A real answer, rescue or retired window invalidates its result. Discarded work releases
its claim for a later heartbeat. An upstream error reply can disprove transport silence
without verifying usable DNS service.

Keep physical probes out of a latched chain. A portal exception cannot grant restart
permission. Preserve the full-tunnel and strict restrictions, same-tier reply fence,
masked-capture provenance, retained-address route proof, On Demand and explicit intent.
Keep DNS admission separate from forwarding, HTTPS verification and filtering readiness.
The DNS ledger survives switches. Only delivered Device answers credit a Device restart.

## Investigating a single destination

An allow decision describes filtering. For a reported stall, use the corresponding local
Domain History row to check the DNS result and the packet write independently. The existing
history preference, export selection, clear operation and seven-day retention apply.
No addresses, aliases or server text are added. Blank fields mean unavailable evidence,
including rows from older builds.

- Compare the numeric question type and reply source. Only a live upstream response
  describes the current resolver. A cache hit, intentional AAAA suppression, local
  SERVFAIL or replacement block can all occur while the tunnel is forwarding traffic.
- Check the full EDNS response code and the number of validated terminal addresses
  for A and AAAA. An accepted write can contain an error or a legitimate negative.
  Acceptance means iOS took the packet. It cannot establish HTTP delivery.
- In QA, compare the final chained session sample before teardown with the preceding
  poll. The counters cover all destinations and cannot identify the affected app.
  Do not attribute cancellation failures after the stop to the original incident.

These fields are observations only. Keep recovery in the decision tree above.
A single destination failure does not authorize a restart or a less restrictive DNS tier.

## Regression checks

Run `swift test` and the full iOS build. Exercise Wi-Fi to cellular and back, a same-kind
interface change, equivalent callback bursts, Airplane Mode with and without Wi-Fi, a
masked reread with all retained addresses unroutable, an authorized rescue, cooldown
and quota exhaustion, and recovery while authenticating. On hardware compare the first
current DNS answer, any unanswered client deadline and committed restarts with the path timeline.
Keep customer logs outside the repository.
