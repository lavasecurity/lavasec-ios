import Foundation

/// Current-path DNS evidence. A tier can be broken while a different tier serves the request.
/// Keep this separate from cumulative counters and from independent HTTPS verification.
public enum DNSServiceEvidence: Codable, Equatable, Sendable {
    /// No current answer since activation or a change of scope.
    case checking
    /// A matching, deliverable response from the named tier.
    case served(DNSResolverTier, DNSResolverTierHealthSnapshot.ResolverKind)
    /// A bounded canary verified a route without client delivery or restart credit.
    case verified(DNSResolverTier, DNSResolverTierHealthSnapshot.ResolverKind)
    /// The permitted ladder did not serve a client. Only a participating Device leg may be repaired.
    case uncovered(device: DNSResolverTier?)
}

/// A tunnel answer belongs to the authenticated transport that carried it. Physical
/// DNS grants and in-flight work always have the shorter path-callback lifetime.
public struct TunnelDNSContext: Equatable, Sendable {
    /// A generation counter can restart when the provider is replaced.
    public let provider: String
    private let session: UInt64
    private let transport: UInt64
    private let epoch: UInt64

    /// Captured by the driver when the live runner, channel or verification boundary changes.
    public init?(provider: String, session: UInt64?, transport: UInt64?, epoch: UInt64?) {
        guard !provider.isEmpty, let session, let transport, let epoch else { return nil }
        self.provider = provider
        self.session = session
        self.transport = transport
        self.epoch = epoch
    }

    /// The identity carried by a provider observation for comparison with live query ownership.
    public init?(_ publication: ProtectionStatusPublication) {
        self.init(provider: publication.providerLifecycleID, session: publication.sessionGeneration,
                  transport: publication.transportGeneration, epoch: publication.verificationEpoch)
    }

    /// Require all four identities before carrying a result or admitting a canary.
    public init?(_ evidence: ProtectionStatusEvidence) {
        guard evidence.lifecycleIsActive, evidence.isChained, let id = evidence.providerLifecycleID else { return nil }
        self.init(provider: id, session: evidence.sessionGeneration,
                  transport: evidence.transportGeneration, epoch: evidence.verificationEpoch)
    }
}

/// Paces the idle T0 measurement selected by the recovery tree. Both settle and
/// heartbeat share one slot. A callback burst cannot bypass the two-second work budget.
/// Only a check that stayed current and went unanswered spends backoff. A check fenced
/// out by a path callback, scope change or discard returns its slot, because the
/// publisher turns a pending check into Status unavailable after ten seconds.
/// pinned: ConnectivityRecoveryTests.testDiscardedIdleChecksDoNotSpendBackoff
public struct TunnelDNSVerification: Sendable {
    private static let delays: [TimeInterval] = [5, 10, 30, 60]
    private static let workBudget: TimeInterval = 2
    private var context: TunnelDNSContext?
    private var next: MonotonicDeadline?
    private var spacing: MonotonicDeadline?
    private var outstanding: (serial: UInt64, budget: MonotonicDeadline)?
    private var failures = 0
    private var serial: UInt64 = 0

    /// No work is outstanding when the provider starts.
    public init() {}

    /// A valid result ends the backoff. Keep the short spacing across a noisy path.
    /// A client answer passes no serial. A late idle answer from a superseded claim is ignored.
    public mutating func answered(_ claim: UInt64? = nil) {
        if let claim, claim != outstanding?.serial { return }
        failures = 0
        next = spacing
        outstanding = nil
    }

    /// The current check expired without a usable answer. Only this outcome spends backoff.
    public mutating func unanswered(_ claim: UInt64) {
        guard claim == outstanding?.serial else { return }
        outstanding = nil
        failures = min(failures + 1, Self.delays.count - 1)
    }

    /// The check produced no current verdict. Return the slot after its work budget.
    public mutating func release(_ claim: UInt64) {
        guard let pending = outstanding, pending.serial == claim else { return }
        outstanding = nil
        next = pending.budget
    }

    /// A new route has its own transport. Forget backoff earned on the previous path. The path
    /// epoch fences the old route's in-flight check, so its late outcome finds no claim to settle.
    public mutating func routeChanged() {
        failures = 0
        next = nil
        spacing = nil
        outstanding = nil
    }

    /// Reserve a rotating query. Back off unanswered checks independently of client DNS.
    public mutating func claim(in current: TunnelDNSContext,
                               now: ContinuousClock.Instant = ContinuousClock().now) -> UInt64? {
        if context != current {
            // The provider fences the old transport's work; its outcome cannot block this one.
            context = current
            failures = 0
            next = nil
            outstanding = nil
        }
        if let pending = outstanding {
            guard pending.budget.hasExpired(now: now) else { return nil }
            // An outcome that never arrived counts as unanswered so lost work cannot spin.
            unanswered(pending.serial)
        }
        guard next?.hasExpired(now: now) != false else { return nil }
        spacing = MonotonicDeadline(after: Self.delays[0], now: now)
        next = MonotonicDeadline(after: Self.delays[failures], now: now)
        serial &+= 1
        outstanding = (serial, MonotonicDeadline(after: Self.workBudget, now: now))
        return serial
    }
}

public extension DNSServiceEvidence {
    /// Only T0 answers have transport-scoped provenance. A split-tunnel backup uses the physical path.
    var isTunnelAnswer: Bool {
        self == .served(.tierZero, .upstream) || self == .verified(.tierZero, .upstream)
    }

    /// Cellular monitoring can repeat every few seconds on one live bearer. Wi-Fi can
    /// roam on the same index. Keep ambiguous callbacks and all physical tiers fail-closed.
    func survivesPathCallback(previous: TunnelNetworkKind?, next: TunnelNetworkKind,
                              previousIndex: UInt32?, nextIndex: UInt32?, continuouslySatisfied: Bool,
                              sameBinding: Bool) -> Bool {
        isTunnelAnswer && sameBinding && PathScopedEvidence.tunnelAnswer.survives(PathCallbackChange(
            previousKind: previous, nextKind: next, previousSatisfied: continuouslySatisfied,
            nextSatisfied: continuouslySatisfied, previousIndex: previousIndex, nextIndex: nextIndex))
    }

    /// A T0 answer on the same chained binding stays in use, unproven, across a repeat that
    /// cannot prove the network. The tree then orders a check and bounds the wait.
    func staysOnProbation(after change: PathCallbackChange, sameBinding: Bool) -> Bool {
        isTunnelAnswer && sameBinding && PathScopedEvidence.tunnelAnswer.staysOnProbation(change)
    }
}

/// Facts gathered on the DNS state queue. Specialist components may supply evidence and
/// execute a selected step. They must not select another recovery owner.
public struct ConnectivityRecoveryInputs: Sendable {
    /// Provider's live path observation, which can lead the health projection.
    public var pathSatisfied = true
    /// Changes on an incident, observation or configuration boundary, never on a heartbeat.
    public var scope: UUID
    /// Effective service in this resolver scope.
    public var service: DNSServiceEvidence = .checking
    /// Identity at the actual T0 answer. A callback or heartbeat cannot refresh it.
    public var tunnelAnswerContext: TunnelDNSContext?
    /// When a path callback that could not prove the network left the T0 answer unproven.
    /// Nil once a T0 answer arrives after it. Set once, never extended by a later callback.
    public var tunnelAnswerProbationSince: Date?
    /// Tier with independent, current, egress-authorized proof after an in-place reread.
    public var confirmedDevice: DNSResolverTier?
    /// The Device DNS addresses in use were read on the current route and the route has not
    /// changed since. A restart to read them again would read on the same route.
    public var deviceCaptureOnCurrentRoute = false
    /// The upstream owns the entire authorized ladder with no physical alternative.
    public var tunnelOnly = false
    /// Whether a configured Device tier owns recapture rather than generic transport recovery.
    public var hasDeviceTier = false
    /// Startup, filter, lifecycle and explicit protection intent permit recovery.
    public var repairPermitted = false
    /// On Demand has been confirmed armed.
    public var onDemand = false
    /// Persisted cross-process restart ledger, never reset by a roam.
    public var attempts: [Date] = []
    /// Cooldown marker retained even for credited attempts.
    public var lastCommitted: Date?
    /// A specialist has completed its own durable admission for a mode transition.
    public var transition: ConnectivityRecovery.Transition?
    /// Initialize with no authority to restart.
    public init(scope: UUID = UUID()) { self.scope = scope }
}

/// The sole recovery instruction in a protection-status revision. Ownership is derived,
/// never independently stored. A working service or an inactive lifecycle has no incident.
public struct ConnectivityRecovery: Codable, Equatable, Sendable {
    /// Which party can unblock the incident.
    public enum Owner: String, Codable, Sendable {
        /// Wait for the path or external service.
        case network
        /// An authorized automatic action is pending or executing.
        case lava
        /// Only explicit user intervention can help.
        case user
    }

    /// Mode changes use the chained driver's own persistence and pacing.
    public enum Transition: String, Codable, Sendable {
        /// Retire a surrendered engine into DNS-only operation.
        case surrender
        /// Return from DNS-only after fresh internet verification.
        case restoreChain
        /// Recover an upstream that was unavailable at boot.
        case boot
    }

    /// Exactly one next step. A scheduled retry requires new evidence before cancellation.
    public enum Step: Codable, Equatable, Sendable {
        /// No intervention.
        case none
        /// No usable interface, including Airplane Mode without Wi-Fi.
        case waitForPath
        /// No useful local restart for the observed external failure.
        case waitForUpstream
        /// Recheck DNS on the authorized resolver ladder.
        case checkDNS
        /// Verify an idle chain over T0 without contributing to outage detection.
        case verifyTunnelDNS
        /// Ask the driver for a bounded check after unanswered T0-only demand.
        case checkTunnelDNS
        /// WireGuard owns forwarding verification and session repairs.
        case verifyTunnel
        /// A paced attempt remains.
        case cooldown
        /// The tunnel may commit one DNS restart after revalidation.
        case restart(TunnelSelfReconnectPolicy.RestartReason)
        /// A durably authorized chain transition can proceed.
        case changeMode(Transition)
        /// A manual retry has a concrete repair mechanism.
        case reconnect
    }

    /// Opaque incident identity shared by presentation and command authorization.
    public let scope: UUID
    /// Selected action for this revision.
    public let step: Step
    /// Current service independent of the preferred resolver's health.
    public let service: DNSServiceEvidence
    /// Projection for Guard, activity and notifications.
    public let severity: ProtectionConnectivitySeverity
    /// Applicable automatic restart limit, if a restart would be useful.
    public let budget: TunnelSelfReconnectPolicy.Budget?
    /// Caller with the next useful step.
    public var owner: Owner? {
        switch step {
        case .none: nil
        case .waitForPath, .waitForUpstream: .network
        case .checkDNS, .verifyTunnelDNS, .checkTunnelDNS, .verifyTunnel, .cooldown, .restart, .changeMode: .lava
        case .reconnect: .user
        }
    }
    /// Legacy presentation vocabulary. Only a user-owned repair offers Reconnect.
    public var assessment: ProtectionConnectivityAssessment {
        .init(severity: severity, primaryAction: owner == .user ? .reconnect : .turnOff)
    }
}

public extension ConnectivityRecovery {
    /// The selected step as a closed word for the status-change log line. No names,
    /// addresses or identifiers: only which step, and for a restart or mode change, which kind.
    /// pinned: ConnectivityRecoveryTests.testStatusChangeLogLabelsAreAClosedVocabulary
    var stepLabel: String {
        switch step {
        case .none: "none"
        case .waitForPath: "waitForPath"
        case .waitForUpstream: "waitForUpstream"
        case .checkDNS: "checkDNS"
        case .verifyTunnelDNS: "verifyTunnelDNS"
        case .checkTunnelDNS: "checkTunnelDNS"
        case .verifyTunnel: "verifyTunnel"
        case .cooldown: "cooldown"
        case .restart(let reason): "restart-\(reason.rawValue)"
        case .changeMode(let transition): "changeMode-\(transition.rawValue)"
        case .reconnect: "reconnect"
        }
    }

    /// The service evidence as a closed word for the status-change log line.
    var serviceLabel: String {
        switch service {
        case .checking: "checking"
        case .served(let tier, _): "served-\(tier.rawValue)"
        case .verified(let tier, _): "verified-\(tier.rawValue)"
        case .uncovered(let device): "uncovered-\(device?.rawValue ?? "none")"
        }
    }
}

public extension ConnectivityHealthSupervisor {
    /// The longest the tree treats an unproven T0 answer as service. It covers one heartbeat to
    /// start the idle check, one missed pacing slot and the check's own two-second budget.
    /// Nothing schedules a read at this instant: published status follows on the next
    /// publication, at most one status heartbeat later.
    static let tunnelAnswerProbationSeconds: TimeInterval = 15

    /// THE recovery tree. Keep the order explicit. All automatic and manual paths, including
    /// commit-time checks, use this function. See docs/architecture/connectivity-recovery.md.
    static func decide(_ evidence: ProtectionStatusEvidence, inputs: ConnectivityRecoveryInputs,
                       now: Date) -> ConnectivityRecovery {
        let health = evidence.health
        // Missing provenance must not make a previous session's T0 answer current.
        let staleTunnel = inputs.service.isTunnelAnswer && (inputs.tunnelAnswerContext == nil
            || inputs.tunnelAnswerContext != TunnelDNSContext(evidence))
        // An unproven answer is worth one bounded check. A wall clock that stepped backward
        // ends the probation instead of extending it.
        let probation = inputs.service.isTunnelAnswer
            ? inputs.tunnelAnswerProbationSince.map { now.timeIntervalSince($0) } : nil
        let probationExpired = probation.map { $0 < 0 || $0 >= tunnelAnswerProbationSeconds } ?? false
        let service: DNSServiceEvidence = staleTunnel || probationExpired ? .checking : inputs.service
        func result(_ step: ConnectivityRecovery.Step, _ severity: ProtectionConnectivitySeverity,
                    _ budget: TunnelSelfReconnectPolicy.Budget? = nil) -> ConnectivityRecovery {
            .init(scope: inputs.scope, step: step, service: service, severity: severity, budget: budget)
        }

        guard evidence.lifecycleIsActive else { return result(.none, .recovering) }
        let surrendered = inputs.transition == .surrender && evidence.isChained && evidence.runtimeCondition == .retired
        if !surrendered, evidence.runtimeCondition == .retired || (evidence.pauseUntil ?? .distantPast) > now {
            return result(.none, .recovering)
        }
        guard inputs.pathSatisfied, health.networkPathIsSatisfied, evidence.runtimeCondition != .offline else {
            return result(.waitForPath, .networkUnavailable)
        }
        // reportSurrender has already shut down the runner. Its routes cannot be
        // left installed through a filtering pause, unavailable snapshot or missing
        // On Demand. This only retires the terminal engine. It never turns Guard on.
        if surrendered { return result(.changeMode(.surrender), .recovering) }
        if let startup = evidence.startupPhase {
            return startup == .blockedDNSRoutes ? result(.reconnect, .needsReconnect) : result(.checkDNS, .recovering)
        }
        if let transition = inputs.transition, transition != .surrender,
           inputs.repairPermitted, inputs.onDemand {
            return result(.changeMode(transition), .recovering)
        }
        if evidence.isChained, evidence.runtimeCondition == .revalidating {
            // A peer reply can also wake an idle session. Only the driver may confirm it.
            return result(.verifyTunnelDNS, .recovering)
        }
        if evidence.isChained, (evidence.runtimeCondition ?? .normal) != .normal {
            return result(.verifyTunnel, .recovering)
        }

        // Effective service wins over a failed leg, even if the failed tier has its own grant.
        // Never import physical smoke-probe failures into the chained driver's diagnosis.
        let raw = evidence.isChained ? ProtectionConnectivitySeverity.healthy
            : ProtectionConnectivityPolicy.assessment(isConnected: true, health: health, now: now).severity
        let reason: TunnelSelfReconnectPolicy.RestartReason
        switch service {
        case .served(let tier, let kind), .verified(let tier, let kind):
            if tier == .tierTwo {
                return result(.none, kind == .device ? .usingDeviceDNSFallback : .usingEncryptedFallback)
            }
            if probation != nil, evidence.isChained {
                // The answer still describes this session and transport. Only the network under
                // it is unproven, so verify without withdrawing the status first.
                // pinned: ConnectivityRecoveryTests.testAnUnprovenTunnelAnswerIsVerifiedWithoutLosingItsStatus
                return result(.verifyTunnelDNS, raw == .dnsSlow ? .dnsSlow : .healthy)
            }
            return result(.none, raw == .dnsSlow ? .dnsSlow : .healthy)
        case .checking:
            return result(evidence.isChained ? .verifyTunnelDNS : .checkDNS, .recovering)
        case .uncovered(let device):
            if let device, device == inputs.confirmedDevice, !inputs.deviceCaptureOnCurrentRoute {
                // A restart exists to read Device DNS again. It is worth its cost only when the
                // addresses in use came from an earlier route. Read on this route with no route
                // change since, they would be read again from the same place, so the failure is
                // the network's and the ordinary checks keep going. The internet check is not
                // consulted: a captive network must keep working (lavasec-infra
                // plans/2026-12-18-ios-connectivity-recovery-tree-hardening-plan.md, defect 13).
                // pinned: ConnectivityRecoveryTests.testDeviceDNSRestartNeedsACaptureFromAnEarlierRoute
                reason = .deviceDNSRecapture
            } else if evidence.isChained {
                return result(inputs.tunnelOnly ? .checkTunnelDNS : .verifyTunnel, .recovering)
            } else if !inputs.hasDeviceTier, raw == .needsReconnect, health.lastFailureReason == "receive-failed" {
                // A sustained local receive fault can be repaired by rebuilding the transport.
                // Silence or a remote refusal alone cannot establish a local transport fault.
                reason = .wedge
            } else if device == nil && (raw == .needsReconnect || health.lastFailureReason == "http-status-failure") {
                return result(.waitForUpstream, .recovering)
            } else {
                return result(.checkDNS, .recovering)
            }
        }

        // Automatic ownership includes cooldown. Exhaustion wins over a simultaneous cooldown.
        guard inputs.repairPermitted else { return result(.checkDNS, .recovering) }
        let budget = TunnelSelfReconnectPolicy.budget(for: reason, recentReconnectTimes: inputs.attempts,
            lastCommittedReconnectAt: inputs.lastCommitted, now: now)
        if !inputs.onDemand || budget.remaining == 0 { return result(.reconnect, .needsReconnect, budget) }
        if budget.retryAt != nil { return result(.cooldown, .recovering, budget) }
        return result(.restart(reason), .recovering, budget)
    }
}
