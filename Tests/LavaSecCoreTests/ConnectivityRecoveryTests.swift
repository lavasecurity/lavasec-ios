import XCTest
@testable import LavaSecDNS
@testable import LavaSecKit

final class ConnectivityRecoveryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000)
    private func evidence(path: Bool = true, chained: Bool = false, active: Bool = true,
                          paused: Bool = false, condition: ChainedRuntimeCondition = .normal,
                          failure: String? = nil, session: UInt64 = 1, transport: UInt64 = 1,
                          epoch: UInt64 = 1, id: String = "provider") -> ProtectionStatusEvidence {
        var health = TunnelHealthSnapshot(startedAt: now.addingTimeInterval(-600), networkPathIsSatisfied: path)
        if let failure {
            health.lastFailureReason = failure
            health.consecutiveUpstreamFailureCount = 3
            health.lastUpstreamFailureAt = now
        }
        return .init(sampledAt: now, lifecycleIsActive: active, health: health,
                     pauseUntil: paused ? now.addingTimeInterval(30) : nil, isChained: chained,
                     sessionGeneration: chained ? session : nil, forwardedBytes: chained ? 10 : nil,
                     transportGeneration: chained ? transport : nil, providerLifecycleID: id,
                     verificationEpoch: chained ? epoch : nil, runtimeCondition: condition)
    }

    private func stale(_ ages: [Double] = []) -> ConnectivityRecoveryInputs {
        var facts = ConnectivityRecoveryInputs()
        facts.service = .uncovered(device: .tierOne)
        facts.hasDeviceTier = true
        facts.confirmedDevice = .tierOne
        facts.repairPermitted = true
        facts.onDemand = true
        facts.attempts = ages.map { now.addingTimeInterval(-$0) }
        return facts
    }

    private func decide(_ facts: ConnectivityRecoveryInputs, _ observation: ProtectionStatusEvidence? = nil) -> ConnectivityRecovery {
        ConnectivityHealthSupervisor.decide(observation ?? evidence(), inputs: facts, now: now)
    }

    func testPathLossPreemptsEveryRestartIncludingModeChangesAndSpentBudgets() {
        for transition: ConnectivityRecovery.Transition? in [nil, .surrender, .restoreChain, .boot] {
            for attempts in [[], [10], [10, 110, 210]] {
                var facts = stale(attempts.map(Double.init))
                facts.transition = transition
                XCTAssertEqual(decide(facts, evidence(path: false)).step, .waitForPath)
                facts.pathSatisfied = false // physical callback led the projected flag
                let result = decide(facts)
                XCTAssertEqual(result.owner, .network)
                XCTAssertNil(result.budget)
                XCTAssertEqual(result.assessment.primaryAction, .turnOff)
            }
        }
    }

    func testPausedTerminalSurrenderRetiresDeadRoutesWithoutGrantingDNSRestart() {
        let retired = evidence(chained: true, paused: true, condition: .retired)
        var facts = ConnectivityRecoveryInputs()
        facts.transition = .surrender
        // The driver has already stopped. Terminal cleanup cannot depend on
        // filtering readiness, confirmed automatic relaunch or DNS quota.
        XCTAssertEqual(decide(facts, retired).step, .changeMode(.surrender))
        XCTAssertNil(decide(facts, retired).budget)
        XCTAssertEqual(decide(facts, evidence(chained: true, active: false, condition: .retired)).step, .none)
        XCTAssertEqual(decide(facts, evidence(chained: true, paused: true)).step, .none)
        facts.pathSatisfied = false
        XCTAssertEqual(decide(facts, retired).step, .waitForPath)
        facts.pathSatisfied = true
        XCTAssertEqual(decide(facts, retired).step, .changeMode(.surrender))
        XCTAssertEqual(decide(stale(), evidence(paused: true)).step, .none)
        XCTAssertEqual(decide(stale(), retired).step, .none)
    }

    func testLegacyChainedEvidenceDefaultsMissingConditionToNormal() throws {
        let normal = evidence(chained: true)
        let data = try JSONEncoder().encode(normal)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields.removeValue(forKey: "runtimeCondition")
        let legacy = try JSONDecoder().decode(ProtectionStatusEvidence.self,
            from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertNil(legacy.runtimeCondition)
        let facts = stale()
        XCTAssertEqual(decide(facts, legacy), decide(facts, normal))
    }

    func testAirplaneModeWithWorkingWiFiAndOfflineReturnNeedFreshDNS() {
        var facts = stale()
        XCTAssertEqual(decide(facts, evidence(path: false)).owner, .network)
        XCTAssertEqual(decide(facts, evidence(chained: true, condition: .offline)).step, .waitForPath)
        facts.service = .checking
        XCTAssertEqual(decide(facts).step, .checkDNS)
        facts.service = .served(.tierOne, .device)
        XCTAssertEqual(decide(facts).severity, .healthy)
        XCTAssertNil(decide(facts).owner)
    }

    func testStaleCaptureCooldownCreditCapAndExactWindowBoundary() {
        XCTAssertEqual(decide(stale()).step, .restart(.deviceDNSRecapture))
        var credited = stale()
        credited.lastCommitted = now.addingTimeInterval(-30)
        XCTAssertEqual(decide(credited).step, .cooldown)
        XCTAssertEqual(decide(credited).budget?.retryAt, now.addingTimeInterval(60))
        XCTAssertEqual(decide(credited).budget?.remaining, 3)
        XCTAssertEqual(decide(stale([90])).step, .restart(.deviceDNSRecapture))
        let exhausted = decide(stale([1, 101, 201]))
        XCTAssertEqual(exhausted.owner, .user)
        XCTAssertEqual(exhausted.budget?.remaining, 0)
        XCTAssertEqual(exhausted.budget?.retryAt, now.addingTimeInterval(399))
        XCTAssertEqual(decide(stale([90, 190, 600])).owner, .lava)
        let switched = TunnelSelfReconnectPolicy.budget(for: .wedge,
            recentReconnectTimes: stale([10, 110, 210]).attempts, lastCommittedReconnectAt: nil, now: now)
        XCTAssertEqual(switched.retryAt, now.addingTimeInterval(490))
    }

    func testIntentFilteringAndTierPermissionCannotBeBypassedByAutomaticOrManualRetry() {
        for armed in [true, false] {
            var facts = stale()
            facts.onDemand = armed
            XCTAssertEqual(decide(facts).owner, armed ? .lava : .user)
            XCTAssertNil(decide(facts, evidence(active: false)).owner)
            XCTAssertNil(decide(facts, evidence(paused: true)).owner)
            facts.repairPermitted = false
            XCTAssertEqual(decide(facts).step, .checkDNS)
            facts.repairPermitted = true
            for tier: DNSResolverTier? in [.tierTwo, nil] {
                facts.confirmedDevice = tier
                XCTAssertEqual(decide(facts).step, .checkDNS)
                XCTAssertEqual(decide(facts, evidence(chained: true)).step, .verifyTunnel)
            }
        }
    }

    func testLadderRescueAndLateRepliesDoNotRaceColdRecapture() {
        var facts = stale([1, 101, 201])
        let failure = leg(.tierOne, .device, .failure)
        let rescue = leg(.tierTwo, .fixed, .served)
        facts.service.observe([failure, rescue], selected: .tierTwo)
        XCTAssertEqual(decide(facts).severity, .usingEncryptedFallback)
        XCTAssertNil(decide(facts).owner)
        facts.service.observe([failure], selected: nil, probe: true)
        XCTAssertNil(decide(facts).owner)
        facts.service.observe([failure, rescue.recordingClientDeadlineExpired()], selected: .tierTwo)
        XCTAssertEqual(decide(facts).owner, .user)
        facts.service.observe([leg(.tierZero, .upstream, .served)], selected: .tierZero)
        facts.tunnelAnswerContext = TunnelDNSContext(evidence(chained: true))
        XCTAssertNil(decide(facts, evidence(chained: true, failure: "timeout")).owner)
    }

    func testChainedSilenceNeverUsesPhysicalWedgeAndRemoteFailureCannotRestartFixedResolver() {
        var facts = ConnectivityRecoveryInputs()
        facts.onDemand = true
        facts.repairPermitted = true
        facts.service = .uncovered(device: nil)
        for failure in ["timeout", "http-status-failure", "rejected-response"] {
            XCTAssertEqual(decide(facts, evidence(failure: failure)).step, .waitForUpstream)
            XCTAssertEqual(decide(facts, evidence(chained: true, failure: failure)).step, .verifyTunnel)
        }
        XCTAssertEqual(decide(facts, evidence(failure: "receive-failed")).step, .restart(.wedge))
        XCTAssertEqual(decide(facts, evidence(chained: true, condition: .recovering)).step, .verifyTunnel)
        facts.service = .served(.tierZero, .upstream)
        facts.tunnelAnswerContext = TunnelDNSContext(evidence(chained: true))
        XCTAssertNil(decide(facts, evidence(chained: true, failure: "receive-failed")).owner)
    }

    /// The log line that explains a status change may carry only these words.
    func testStatusChangeLogLabelsAreAClosedVocabulary() {
        func recovery(_ step: ConnectivityRecovery.Step, _ service: DNSServiceEvidence = .checking) -> ConnectivityRecovery {
            .init(scope: UUID(), step: step, service: service, severity: .recovering, budget: nil)
        }
        let steps: [(ConnectivityRecovery.Step, String)] = [
            (.none, "none"), (.waitForPath, "waitForPath"), (.waitForUpstream, "waitForUpstream"),
            (.checkDNS, "checkDNS"), (.verifyTunnelDNS, "verifyTunnelDNS"), (.checkTunnelDNS, "checkTunnelDNS"),
            (.verifyTunnel, "verifyTunnel"), (.cooldown, "cooldown"), (.restart(.wedge), "restart-wedge"),
            (.restart(.deviceDNSRecapture), "restart-deviceDNSRecapture"),
            (.changeMode(.surrender), "changeMode-surrender"), (.changeMode(.restoreChain), "changeMode-restoreChain"),
            (.changeMode(.boot), "changeMode-boot"), (.reconnect, "reconnect"),
        ]
        for (step, label) in steps { XCTAssertEqual(recovery(step).stepLabel, label) }
        XCTAssertEqual(recovery(.none, .checking).serviceLabel, "checking")
        XCTAssertEqual(recovery(.none, .served(.tierZero, .upstream)).serviceLabel, "served-\(DNSResolverTier.tierZero.rawValue)")
        XCTAssertEqual(recovery(.none, .verified(.tierTwo, .fixed)).serviceLabel, "verified-\(DNSResolverTier.tierTwo.rawValue)")
        XCTAssertEqual(recovery(.none, .uncovered(device: .tierOne)).serviceLabel, "uncovered-\(DNSResolverTier.tierOne.rawValue)")
        XCTAssertEqual(recovery(.none, .uncovered(device: nil)).serviceLabel, "uncovered-none")
    }

    /// Sixth export: 77 healthy-to-rechecking flips in 15.5 minutes on one unchanged Wi-Fi
    /// network, one per repeated path callback. The answer now keeps its status while the tree
    /// orders the check, for a bounded time measured from the first unproven callback.
    func testAnUnprovenTunnelAnswerIsVerifiedWithoutLosingItsStatus() throws {
        let chain = evidence(chained: true)
        let limit = ConnectivityHealthSupervisor.tunnelAnswerProbationSeconds
        for answer in [DNSServiceEvidence.served(.tierZero, .upstream), .verified(.tierZero, .upstream)] {
            var facts = ConnectivityRecoveryInputs()
            facts.service = answer
            facts.tunnelAnswerContext = try XCTUnwrap(TunnelDNSContext(chain))
            XCTAssertEqual(decide(facts, chain).step, .none)

            for age in [0, 1, limit - 0.001] {
                facts.tunnelAnswerProbationSince = now.addingTimeInterval(-age)
                let result = decide(facts, chain)
                XCTAssertEqual(result.step, .verifyTunnelDNS, "\(age)")
                XCTAssertEqual(result.service, answer, "\(age)")
                XCTAssertEqual(result.severity, .healthy, "\(age)")
            }
            // The bound ends it, and so does a wall clock that stepped backward.
            for age in [limit, limit + 60, -1] {
                facts.tunnelAnswerProbationSince = now.addingTimeInterval(-age)
                let result = decide(facts, chain)
                XCTAssertEqual(result.step, .verifyTunnelDNS, "\(age)")
                XCTAssertEqual(result.service, .checking, "\(age)")
                XCTAssertEqual(result.severity, .recovering, "\(age)")
            }
            // Probation never outranks what the tree already checks first.
            facts.tunnelAnswerProbationSince = now
            XCTAssertEqual(decide(facts, evidence(path: false, chained: true)).step, .waitForPath)
            XCTAssertEqual(decide(facts, evidence(chained: true, condition: .recovering)).step, .verifyTunnel)
            XCTAssertEqual(decide(facts, evidence(chained: true, condition: .revalidating)).severity, .recovering)
            XCTAssertEqual(decide(facts, evidence(chained: true, session: 2)).service, .checking)
            facts.tunnelAnswerContext = nil
            XCTAssertEqual(decide(facts, chain).service, .checking)
        }
        // Only a T0 answer can be on probation. A stray timestamp changes nothing else.
        var physical = ConnectivityRecoveryInputs()
        physical.tunnelAnswerProbationSince = now.addingTimeInterval(-600)
        physical.service = .served(.tierOne, .device)
        XCTAssertEqual(decide(physical).step, .none)
        physical.service = .checking
        XCTAssertEqual(decide(physical).step, .checkDNS)
    }

    /// Fifth export: a start captured two Device DNS addresses, the primary probe and the Device
    /// DNS confirmation both failed on a network that was not up yet, and the tunnel restarted
    /// 9 s after it became ready, with no route change in between.
    func testDeviceDNSRestartNeedsACaptureFromAnEarlierRoute() {
        var facts = stale()
        XCTAssertEqual(decide(facts).step, .restart(.deviceDNSRecapture), "an earlier route's capture restarts as before")

        facts.deviceCaptureOnCurrentRoute = true
        let held = decide(facts)
        XCTAssertEqual(held.step, .checkDNS)
        XCTAssertEqual(held.owner, .lava)
        XCTAssertEqual(held.severity, .recovering)
        XCTAssertNil(held.budget, "no restart is pending, so no budget is quoted or spent")
        // Neither a spent budget nor a missing On Demand turns it into a manual reconnect.
        var spent = stale([10, 110, 210])
        spent.deviceCaptureOnCurrentRoute = true
        XCTAssertEqual(decide(spent).step, .checkDNS)
        facts.onDemand = false
        XCTAssertEqual(decide(facts).step, .checkDNS)
        facts.onDemand = true
        // The internet check is not part of the rule in either direction.
        for failure in [nil, "timeout", "receive-failed", "http-status-failure"] as [String?] {
            XCTAssertEqual(decide(facts, evidence(failure: failure)).step, .checkDNS)
        }
        // A chained session keeps its own owner, as it does for an unconfirmed Device tier.
        XCTAssertEqual(decide(facts, evidence(chained: true)).step, .verifyTunnel)

        // The route changes: the same failure restarts again.
        facts.deviceCaptureOnCurrentRoute = false
        XCTAssertEqual(decide(facts).step, .restart(.deviceDNSRecapture))
        // The fact alone grants nothing: without a confirmed Device tier it changes no step.
        var unconfirmed = stale()
        unconfirmed.confirmedDevice = nil
        let before = decide(unconfirmed).step
        unconfirmed.deviceCaptureOnCurrentRoute = true
        XCTAssertEqual(decide(unconfirmed).step, before)
        // Path loss still comes first.
        facts.deviceCaptureOnCurrentRoute = true
        XCTAssertEqual(decide(facts, evidence(path: false)).step, .waitForPath)
    }

    func testCellularCallbackKeepsOnlySameTransportTunnelAnswers() throws {
        let chain = evidence(chained: true)
        var facts = ConnectivityRecoveryInputs()
        func survives(_ answer: DNSServiceEvidence, from: TunnelNetworkKind = .cellular,
                      to: TunnelNetworkKind = .cellular, index: UInt32? = 3,
                      satisfied: Bool = true, binding: Bool = true) -> Bool {
            answer.survivesPathCallback(previous: from, next: to, previousIndex: 3, nextIndex: index,
                                        continuouslySatisfied: satisfied, sameBinding: binding)
        }
        for answer in [DNSServiceEvidence.served(.tierZero, .upstream), .verified(.tierZero, .upstream)] {
            facts.service = answer
            facts.tunnelAnswerContext = nil
            XCTAssertEqual(decide(facts, chain).step, .verifyTunnelDNS)
            facts.tunnelAnswerContext = try XCTUnwrap(TunnelDNSContext(chain))
            // RC9 on 5G saw 13 network-settled events in the screenshot minute.
            for _ in 0..<13 {
                facts.scope = UUID()
                XCTAssertTrue(survives(answer))
                XCTAssertEqual(decide(facts, chain).step, .none)
            }
            XCTAssertFalse(survives(answer, from: .wifi))
            XCTAssertFalse(survives(answer, to: .wifi))
            XCTAssertFalse(survives(answer, from: .wifi, to: .wifi))
            XCTAssertFalse(survives(answer, index: nil))
            XCTAssertFalse(survives(answer, index: 4))
            XCTAssertFalse(survives(answer, satisfied: false))
            XCTAssertFalse(survives(answer, binding: false))
            for replacement in [evidence(chained: true, session: 2), evidence(chained: true, transport: 2),
                                evidence(chained: true, epoch: 2), evidence(chained: true, id: "replacement")] {
                XCTAssertEqual(decide(facts, replacement).service, .checking)
                XCTAssertEqual(decide(facts, replacement).step, .verifyTunnelDNS)
            }
        }
        for other in [DNSServiceEvidence.checking, .uncovered(device: .tierOne), .served(.tierOne, .device),
                      .verified(.tierTwo, .fixed), .served(.tierTwo, .device)] {
            XCTAssertFalse(survives(other))
        }
    }

    func testReplacedTunnelCannotWriteLateFailureExpiryOrBackupOverNewSuccess() throws {
        let old = try XCTUnwrap(TunnelDNSContext(evidence(chained: true)))
        let fresh = try XCTUnwrap(TunnelDNSContext(evidence(chained: true, epoch: 2)))
        let backup = leg(.tierOne, .device, .served)
        for outcome: ResolverTierEvidence.Outcome in [.failure, .answered, .notAttempted, .served] {
            let t0 = leg(.tierZero, .upstream, outcome)
            for batch in [[t0], [t0, backup]] {
                XCTAssertFalse(DNSServiceEvidence.admitsLookup(batch, admitted: old, current: fresh))
                XCTAssertFalse(DNSServiceEvidence.admitsLookup(batch, admitted: nil, current: fresh))
                XCTAssertFalse(DNSServiceEvidence.admitsLookup(batch, admitted: fresh, current: nil))
                XCTAssertTrue(DNSServiceEvidence.admitsLookup(batch, admitted: fresh, current: fresh))
            }
        }
        for batch in [[backup], []] {
            XCTAssertFalse(DNSServiceEvidence.admitsLookup(batch, admitted: old, current: fresh))
            XCTAssertFalse(DNSServiceEvidence.admitsLookup(batch, admitted: old, current: nil))
            XCTAssertTrue(DNSServiceEvidence.admitsLookup(batch, admitted: fresh, current: fresh))
            XCTAssertTrue(DNSServiceEvidence.admitsLookup(batch, admitted: nil, current: nil))
        }
        var kept = DNSServiceEvidence.served(.tierZero, .upstream)
        kept.observe([], selected: nil)
        XCTAssertEqual(kept, .served(.tierZero, .upstream))
    }

    func testIdleMeasurementNeverClaimsAnOutageOrUsesPhysicalBackup() {
        var facts = ConnectivityRecoveryInputs()
        for tunnelOnly in [true, false] {
            facts.tunnelOnly = tunnelOnly
            for condition: ChainedRuntimeCondition in [.normal, .revalidating] {
                let check = decide(facts, evidence(chained: true, condition: condition))
                XCTAssertEqual(check.step, .verifyTunnelDNS)
                XCTAssertNil(check.budget)
                XCTAssertEqual(check.owner, .lava)
            }
            XCTAssertEqual(decide(facts, evidence(chained: true, condition: .suspended)).step, .verifyTunnel)
            XCTAssertEqual(decide(facts, evidence(chained: true, condition: .recovering)).step, .verifyTunnel)
            XCTAssertEqual(decide(facts, evidence(chained: true, condition: .offline)).step, .waitForPath)
            XCTAssertEqual(decide(facts, evidence(chained: true, paused: true)).step, .none)
            XCTAssertEqual(decide(facts, evidence(chained: true, active: false)).step, .none)
            XCTAssertEqual(decide(facts).step, .checkDNS)
        }
    }

    func testSettleAndHeartbeatShareBackoffUntilAnswerOrTransportChange() throws {
        let context = try XCTUnwrap(TunnelDNSContext(evidence(chained: true)))
        let now = ContinuousClock().now
        var verification = TunnelDNSVerification()
        for (index, seconds) in [0, 5, 15, 45, 105, 165].enumerated() {
            let instant = now.advanced(by: .seconds(seconds))
            XCTAssertEqual(verification.claim(in: context, now: instant), UInt64(index + 1))
            XCTAssertNil(verification.claim(in: context, now: instant.advanced(by: .seconds(2))))
        }
        let next = try XCTUnwrap(TunnelDNSContext(evidence(chained: true, transport: 2)))
        XCTAssertNotNil(verification.claim(in: next, now: now.advanced(by: .seconds(168))))
        XCTAssertNotNil(verification.claim(in: next, now: now.advanced(by: .seconds(173))))
        verification.answered()
        XCTAssertNotNil(verification.claim(in: next, now: now.advanced(by: .seconds(178))))
        XCTAssertNotNil(verification.claim(in: next, now: now.advanced(by: .seconds(188))))
    }

    func testDiscardedIdleChecksDoNotSpendBackoff() throws {
        // A 2.3.1 RC11 phone fenced idle checks out on repeated path callbacks. Counting those
        // as unanswered pushed the next check past the ten-second Status unavailable bound.
        let context = try XCTUnwrap(TunnelDNSContext(evidence(chained: true)))
        let start = ContinuousClock().now
        func at(_ seconds: Double) -> ContinuousClock.Instant { start.advanced(by: .milliseconds(Int(seconds * 1000))) }
        var verification = TunnelDNSVerification()
        var instant = 0.0
        for _ in 0..<6 {
            let claim = try XCTUnwrap(verification.claim(in: context, now: at(instant)))
            // The two-second work budget still bounds a callback burst.
            XCTAssertNil(verification.claim(in: context, now: at(instant + 1)))
            verification.release(claim)
            XCTAssertNil(verification.claim(in: context, now: at(instant + 1.5)))
            instant += 2
        }
        // Six discarded checks later, the next slot is the work budget, not 60 seconds.
        let current = try XCTUnwrap(verification.claim(in: context, now: at(instant)))
        verification.unanswered(current)
        // Releases spent nothing: the first genuine miss still waits only the five-second step.
        XCTAssertNil(verification.claim(in: context, now: at(instant + 4.9)))
        XCTAssertNotNil(verification.claim(in: context, now: at(instant + 5)))
    }

    func testOnlyACurrentUnansweredCheckSpendsBackoff() throws {
        let context = try XCTUnwrap(TunnelDNSContext(evidence(chained: true)))
        let start = ContinuousClock().now
        func at(_ seconds: Int) -> ContinuousClock.Instant { start.advanced(by: .seconds(seconds)) }
        var verification = TunnelDNSVerification()
        let first = try XCTUnwrap(verification.claim(in: context, now: at(0)))
        verification.unanswered(first)
        XCTAssertNil(verification.claim(in: context, now: at(4)))
        let second = try XCTUnwrap(verification.claim(in: context, now: at(5)))
        // A late outcome for the superseded claim cannot settle or release the current one.
        verification.release(first)
        verification.answered(first)
        XCTAssertNil(verification.claim(in: context, now: at(6)))
        verification.unanswered(second)
        // The second unanswered check scheduled ten seconds and raised the next step to thirty.
        XCTAssertNil(verification.claim(in: context, now: at(14)))
        let third = try XCTUnwrap(verification.claim(in: context, now: at(15)))
        // A matching answer ends the backoff and keeps the five-second spacing.
        verification.answered(third)
        XCTAssertNil(verification.claim(in: context, now: at(19)))
        XCTAssertNotNil(verification.claim(in: context, now: at(20)))
    }

    func testRouteChangeAndNewTransportForgetEarnedBackoff() throws {
        let context = try XCTUnwrap(TunnelDNSContext(evidence(chained: true)))
        let start = ContinuousClock().now
        func at(_ seconds: Int) -> ContinuousClock.Instant { start.advanced(by: .seconds(seconds)) }
        var verification = TunnelDNSVerification()
        var instant = 0
        for delay in [5, 10, 30] {
            let claim = try XCTUnwrap(verification.claim(in: context, now: at(instant)))
            verification.unanswered(claim)
            instant += delay
        }
        let pending = try XCTUnwrap(verification.claim(in: context, now: at(instant)))
        verification.unanswered(pending)
        XCTAssertNil(verification.claim(in: context, now: at(instant + 3)))
        verification.routeChanged()
        let fresh = try XCTUnwrap(verification.claim(in: context, now: at(instant + 3)))
        // The old route's in-flight claim was retired. Its late outcome cannot spend new backoff.
        verification.routeChanged()
        verification.unanswered(fresh)
        XCTAssertNotNil(verification.claim(in: context, now: at(instant + 3)))
        // An in-flight claim on the old transport cannot block the first check on a new one.
        let replacement = try XCTUnwrap(TunnelDNSContext(evidence(chained: true, transport: 2)))
        XCTAssertNotNil(verification.claim(in: replacement, now: at(instant + 4)))
    }

    func testIdleT0CheckIsConfinedToAnUncoveredTunnelOnlyRoute() {
        var facts = ConnectivityRecoveryInputs()
        facts.service = .uncovered(device: nil)
        facts.tunnelOnly = true
        let chain = evidence(chained: true)
        XCTAssertEqual(decide(facts, chain).step, .checkTunnelDNS)
        XCTAssertEqual(decide(facts, evidence(chained: true, condition: .offline)).step, .waitForPath)
        XCTAssertEqual(decide(facts, evidence(chained: true, condition: .recovering)).step, .verifyTunnel)
        facts.tunnelOnly = false
        XCTAssertEqual(decide(facts, chain).step, .verifyTunnel)
        facts.tunnelOnly = true
        facts.service = .verified(.tierZero, .upstream)
        facts.tunnelAnswerContext = TunnelDNSContext(chain)
        XCTAssertEqual(decide(facts, chain).step, .none)
    }

    func testSkippedBackupCannotDisprovePreviouslyServingTier() {
        for prior in [DNSServiceEvidence.served(.tierTwo, .fixed), .verified(.tierTwo, .fixed)] {
            var service = prior
            let primary = leg(.tierOne, .device, .failure)
            let skipped = leg(.tierTwo, .fixed, .notAttempted)
            service.observe([primary, skipped], selected: nil, probe: true)
            XCTAssertEqual(service, prior)
            service.observe([primary, leg(.tierTwo, .fixed, .failure)], selected: nil, probe: true)
            XCTAssertEqual(service, .uncovered(device: .tierOne))
        }
    }

    func testProbeCannotDiagnoseAnUntestedTierOrGiveClientCredit() {
        var service = DNSServiceEvidence.served(.tierTwo, .fixed)
        let preferred = leg(.tierOne, .device, .failure)
        service.observe([preferred], selected: nil, probe: true)
        XCTAssertEqual(service, .served(.tierTwo, .fixed))
        service.observe([leg(.tierOne, .device, .served)], selected: .tierOne, probe: true)
        XCTAssertEqual(service, .verified(.tierOne, .device))
        service.observe([preferred], selected: nil, probe: true)
        XCTAssertEqual(service, .uncovered(device: .tierOne))
    }

    func testUndeliveredReplyCannotKeepAnOlderPositiveOrCreateARestart() {
        var facts = stale()
        facts.service = .served(.tierOne, .device)
        let late = leg(.tierOne, .device, .served).recordingClientDeadlineExpired()
        facts.service.observe([late], selected: .tierOne)
        XCTAssertEqual(facts.service, .checking)
        XCTAssertEqual(decide(facts).step, .checkDNS)
        XCTAssertNil(decide(facts).budget)
    }

    func testForegroundReconnectRequiresUnchangedIntentAndRetiresOldRestore() {
        for enabled in [true, false] {
            var intent = ProtectionRestoreIntentState(isEnabled: enabled)
            let request = intent.makeRestoreRequest()
            XCTAssertTrue(intent.allowsExplicitReconnect(request))
            typealias Read = ProtectionRestoreIntentStore.ReadOutcome
            XCTAssertTrue(Read.absent.agreesWithExplicitIntent(enabled))
            XCTAssertTrue(Read.stored(isEnabled: enabled).agreesWithExplicitIntent(enabled))
            XCTAssertFalse(Read.stored(isEnabled: !enabled).agreesWithExplicitIntent(enabled))
            XCTAssertFalse(Read.corrupt.agreesWithExplicitIntent(enabled))
            XCTAssertFalse(Read.unreadable.agreesWithExplicitIntent(enabled))
            intent.recordUserIntent(isEnabled: true)
            XCTAssertFalse(intent.allowsExplicitReconnect(request))
            XCTAssertFalse(intent.allows(request))
        }
    }

    func testPublicationOwnershipAndActionAgreeAcrossHandoffsAndAuthentication() throws {
        var publisher = ProtectionStatusPublisher()
        var reader = ProtectionStatusPublicationReader()
        let connected = now.addingTimeInterval(-20)
        let clock = ProtectionStatusPublicationClock.Sample(date: now, bootSessionID: "boot", continuousNanoseconds: 1)
        var facts = stale([2, 120, 230])
        func publish() throws -> ProtectionStatusPublication {
            let report = try XCTUnwrap(publisher.observe(evidence(), clock: clock, inputs: facts))
            let wire = try JSONDecoder().decode(ProtectionStatusPublication.self, from: JSONEncoder().encode(report))
            XCTAssertTrue(reader.admit(wire, clock: clock, providerLifecycleID: "provider", connectedAt: connected))
            let status = reader.status(clock: clock, providerLifecycleID: "provider", connectedAt: connected)
            XCTAssertEqual(status.recommendsReconnect, wire.recovery?.owner == .user)
            return wire
        }
        let tapped = try publish()
        XCTAssertTrue(tapped.displaysReconnect(clock: clock))
        XCTAssertTrue(try publish().continuesReconnect(tapped))
        facts.scope = UUID()
        XCTAssertFalse(try publish().continuesReconnect(tapped))
        XCTAssertFalse(tapped.permitsReconnect(clock: clock, providerLifecycleID: "replacement", connectedAt: connected))
        XCTAssertFalse(tapped.displaysReconnect(clock: .init(date: now, bootSessionID: "boot", continuousNanoseconds: 10_000_000_001)))
        facts.pathSatisfied = false
        XCTAssertEqual(try publish().status, .connected(.networkUnavailable))
        facts.pathSatisfied = true
        facts.service = .checking
        XCTAssertFalse(try publish().displaysReconnect(clock: clock))
        facts.service = .served(.tierOne, .device)
        XCTAssertEqual(try publish().status, .connected(.healthy))
        XCTAssertFalse(reader.admit(tapped, clock: clock, providerLifecycleID: "provider", connectedAt: connected))
    }

    func testBurstReplaysOnlyOnSettledLatestPathWithOriginalDeadline() {
        var window = ResolverReplayWindow()
        let start = ContinuousClock().now
        let expiry = MonotonicDeadline(after: 12, now: start)
        for tick in [0, 50, 90, 170] {
            let instant = start.advanced(by: .milliseconds(tick))
            window.observe(now: instant)
            XCTAssertEqual(window.delay(satisfied: true, earliest: expiry, now: instant), 0.1, accuracy: 0.0001)
        }
        XCTAssertEqual(window.delay(satisfied: false, earliest: expiry, now: start.advanced(by: .seconds(7))), 5)
        XCTAssertEqual(window.delay(satisfied: true, earliest: expiry, now: start.advanced(by: .seconds(7))), 0)
        let last = start.advanced(by: .milliseconds(11_999))
        window.observe(now: last)
        XCTAssertEqual(window.delay(satisfied: true, earliest: expiry, now: last), 0.001, accuracy: 0.0001)
        XCTAssertEqual(window.delay(satisfied: false, earliest: expiry, now: expiry.instant), 0)
    }

    private func leg(_ tier: DNSResolverTier, _ kind: ResolverTierEvidence.ResolverKind,
                     _ outcome: ResolverTierEvidence.Outcome) -> ResolverTierEvidence {
        .init(tier: tier, resolverKind: kind, transport: .deviceDNS, egress: .physical,
              outcome: outcome, originatingLifecycle: 1, originatingLatchEpoch: nil, pathEpoch: 1,
              resolverAddresses: [], attemptCount: outcome == .notAttempted ? 0 : 1)
    }
}

final class ConnectivityRecoverySourceTests: XCTestCase {
    func testIdleTunnelVerificationNeverCreatesOutageEvidenceOrOverwritesClientTraffic() throws {
        let source = try readPacketTunnelProviderSource()
        let check = try sourceBlock(in: source, startingAt: "func requestChainedDNSCheckIfDue()",
                                    endingBefore: "func scheduleResolverSmokeProbeIfNeeded")
        XCTAssertTrue(check.contains("case .verifyTunnelDNS:"))
        XCTAssertTrue(check.contains("runChainedDNSCheck(driver: runtime.driver, decision: decision, token: nil)"))
        XCTAssertTrue(check.contains("case .checkTunnelDNS:"))
        XCTAssertTrue(check.contains("if let token, !driver.finishTunnelDNSCheck"))
        XCTAssertTrue(check.contains("resolveTunnelledPlainDNS(query, route: route, lifetime: lifetime)"))
        XCTAssertFalse(check.contains("recordUpstreamResult("))
        XCTAssertFalse(check.contains("resolveUpstream("))
        for fence in ["self.dnsFallbackPathEpoch == path", "self.resolverRuntimeGeneration == generation",
                      "self.tunnelDataPathLatchEpoch == route.originatingLatchEpoch",
                      "self.chainedRuntime?.driver === driver", "self.recoveryScopeID == decision.scope",
                      "DNSResolverSmokeProbe.acceptsResolutionResponse", "guard lifetime.isAdmitted",
                      "self.resolverTierObservationSequence == sequence",
                      "TunnelDNSContext(self.currentProtectionStatusEvidence()) == context",
                      "self.recoveryDecision(now: Date()) == decision", "token != nil || decision.service == .checking"] {
            XCTAssertTrue(check.contains(fence), fence)
        }
        let heartbeat = try sourceBlock(in: source, startingAt: "func startProtectionStatusHeartbeat()",
                                        endingBefore: "func publishProtectionStatus(")
        XCTAssertTrue(heartbeat.contains("self.retryDeferredRecoveryIfNeeded()\n                self.requestChainedDNSCheckIfDue()"))
        XCTAssertFalse(heartbeat.contains(".checkTunnelDNS"))
        let settle = try sourceBlock(in: source, startingAt: "func performCoalescedNetworkSettleProbe()",
                                     endingBefore: "scheduleResolverSmokeProbeIfNeeded(reason: \"network-settled\")")
        XCTAssertTrue(settle.contains("publishProtectionStatus()\n            requestChainedDNSCheckIfDue()"))
        XCTAssertTrue(source.contains("resolverTierContextIdentity = keepingTunnelAnswer ? currentResolverTierContextIdentity() : nil"))
        let record = try sourceBlock(in: source, startingAt: "func recordUpstreamResult(",
                                     endingBefore: "let previousService = dnsServiceEvidence")
        XCTAssertTrue(record.contains("guard DNSServiceEvidence.admitsLookup(result.tierEvidence, admitted: tunnelContext,"))
        XCTAssertTrue(record.contains("current: chainedRuntime?.driver.dnsContext(provider: protectionStatusLifecycleID)) else { return }"))
        XCTAssertTrue(source.contains("let tunnelContext = chainedRuntime?.driver.dnsContext(provider: protectionStatusLifecycleID)"))
        XCTAssertTrue(source.contains("self?.protectionStatusPublisher.suspendChecking()"))
        let resume = try sourceBlock(in: source, startingAt: "private func resumeResolverAfterSleep()",
                                     endingBefore: "self.invalidateInFlightSmokeProbes()")
        XCTAssertTrue(resume.contains("guard sleepBeganAt != nil else { return }"))
        XCTAssertTrue(resume.contains("self.resolverSleepBeganAt = nil"))
        XCTAssertTrue(source.contains("resumeChainedTunnelIfSuspended()\n        resumeAfterMissedWakeIfNeeded()"))
        XCTAssertTrue(source.contains("guard tunnelLifecycleIsActive, resolverSleepBeganAt != nil else { return }"))
        let subtitle = try sourceBlock(in: readSource(.appViewModelCore), startingAt: "var protectionSubtitle:",
                                       endingBefore: "var protectionActions:")
        XCTAssertFalse(subtitle.contains("return \"Checking protection\""))
        XCTAssertTrue(subtitle.contains("Waiting for a network response."))
    }

    func testRetainedTunnelAnswerKeepsScopeAndRouteChangeResetsPacing() throws {
        let source = try readPacketTunnelProviderSource()
        let reset = try sourceBlock(in: source, startingAt: "func resetResolverTierEvidence(keepingTunnelAnswer: Bool)",
                                    endingBefore: "func currentResolverTierContextIdentity()")
        XCTAssertTrue(reset.contains("if !keepingTunnelAnswer { recoveryScopeID = UUID() }"))
        XCTAssertEqual(reset.components(separatedBy: "recoveryScopeID = UUID()").count - 1, 1)
        let path = try sourceBlock(in: source, startingAt: "monitor.pathUpdateHandler = {",
                                   endingBefore: "self.deviceDNSCaptureProvenance.observePath(")
        let backoff = try XCTUnwrap(path.range(of: "self.resolverBackoffPolicy.reset() }"))
        let pacing = try XCTUnwrap(path.range(of: "self.tunnelVerification.routeChanged()"))
        let sameRoute = try XCTUnwrap(path.range(of: "} else if update.isSatisfied {"))
        XCTAssertLessThan(backoff.lowerBound, pacing.lowerBound)
        XCTAssertLessThan(pacing.lowerBound, sameRoute.lowerBound)
    }

    func testOnlyTheCurrentProviderDecisionCanCancelOrAuthorizeRecovery() throws {
        let source = try readPacketTunnelProviderSource()
        let executable = sourceCodeOnly(source)
        XCTAssertEqual(executable.components(separatedBy: "cancelTunnelWithError(").count - 1, 1)
        let commit = try sourceBlock(in: source, startingAt: "func commitRecovery(", endingBefore: "func commitModeTransition(")
        XCTAssertTrue(commit.contains("recoveryDecision(now: Date()).step == expected"))
        XCTAssertTrue(commit.contains("committedRecoveryGeneration != generation"))
        let fence = try XCTUnwrap(commit.range(of: "ProtectionLifecycleMutationFence.acquire("))
        let check = try XCTUnwrap(commit.range(of: "recoveryDecision(now: Date()).step == expected"))
        let reserve = try XCTUnwrap(commit.range(of: "reserve()"))
        let cancel = try XCTUnwrap(commit.range(of: "cancelTunnelWithError(nil)"))
        XCTAssertLessThan(fence.lowerBound, check.lowerBound)
        XCTAssertLessThan(check.lowerBound, reserve.lowerBound)
        XCTAssertLessThan(reserve.lowerBound, cancel.lowerBound)
        XCTAssertTrue(source.contains("self.retryDeferredRecoveryIfNeeded()"))
        XCTAssertTrue(source.contains("if !committed, self.committedRecoveryGeneration != generation"))
        XCTAssertTrue(source.contains("case .restart, .changeMode:"))
        XCTAssertTrue(source.contains("guard bootFence != nil else { return false }"))
        XCTAssertFalse(executable.contains("TunnelSelfReconnectPolicy.decision("))
        for mode in ["surrender", "restoreChain", "boot"] {
            XCTAssertTrue(executable.contains("commitModeTransition(.\(mode),"))
        }
        let host = try readSource(.appViewModelCore)
        let presentation = try sourceBlock(in: host, startingAt: "var guardStatusPresentation:",
                                           endingBefore: "private func visibleGuardPanelNotice(")
        XCTAssertFalse(presentation.contains("dnsTierHealth"))
        XCTAssertFalse(presentation.contains("primaryAction ="))
        XCTAssertTrue(source.contains("assessment: recoveryDecision(now: now).assessment"))
    }
}
