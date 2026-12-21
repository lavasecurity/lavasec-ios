import Foundation

/// What one delivered path callback says about the network, decided once for every consumer.
///
/// iOS repeats callbacks for a network that has not changed, and a different Wi-Fi network can
/// reuse the interface index of the last one. Each piece of evidence used to answer "is this the
/// same network?" with its own inline comparison; three field defects were one of those answers
/// being wrong (lavasec-infra plans/2026-12-18-ios-connectivity-recovery-tree-hardening-plan.md,
/// workstream 6). This is the single answer.
public enum PathCallbackChange: String, CaseIterable, Equatable, Sendable {
    /// Kind, satisfaction or the routed interface index differs from the last callback, or
    /// this is the first one. Nothing learned before it describes this route.
    case routeChanged
    /// The same satisfied cellular bearer on the same known interface index. The only repeat
    /// that proves the network is unchanged.
    case repeatedCellularRoute
    /// The same satisfied Wi-Fi or wired route on the same known interface index. Usually the
    /// same network, but a different Wi-Fi network can reuse the index, so it proves nothing.
    /// Proof of service does not survive it. A tunnel answer may stay in use on probation
    /// while one check re-proves it (`PathScopedEvidence.staysOnProbation`).
    case repeatedUnprovenRoute
    /// Nothing observable changed and nothing identifies a network: the path is unsatisfied,
    /// unrouted or of unknown kind.
    case repeatedAmbiguousRoute

    /// Classifies a callback against the previous one. A nil `previousKind` is the first callback.
    /// pinned: PathScopedEvidenceTests.testOnlyASatisfiedCellularRepeatOnAKnownIndexProvesTheSameNetwork
    public init(previousKind: TunnelNetworkKind?, nextKind: TunnelNetworkKind,
                previousSatisfied: Bool, nextSatisfied: Bool,
                previousIndex: UInt32?, nextIndex: UInt32?) {
        if previousKind != nextKind || previousSatisfied != nextSatisfied || previousIndex != nextIndex {
            self = .routeChanged
        } else if nextKind == .cellular && nextSatisfied && nextIndex != nil {
            self = .repeatedCellularRoute
        } else if (nextKind == .wifi || nextKind == .wired) && nextSatisfied && nextIndex != nil {
            self = .repeatedUnprovenRoute
        } else {
            self = .repeatedAmbiguousRoute
        }
    }
}

/// Every kind of evidence the provider's path callback is responsible for, with how long each
/// may live. The callback asks `survives(_:)` instead of deriving its own condition, and
/// `PathScopedEvidenceSourceTests` fails when the callback handles state that is not listed
/// here or when evidence-like provider state is neither listed nor explicitly exempted.
///
/// A lifetime is the longest a fact may live. A fact can still carry a stricter rule of its
/// own: a tunnel answer also needs the same chained binding.
public enum PathScopedEvidence: String, CaseIterable, Sendable {
    /// Which resolution owns each waiting client query.
    case queryOwnership
    /// Device grants, failed legs and every other physical DNS fact stamped with the path epoch.
    case physicalDNSGrants
    /// The pending replay wake for clients displaced by a resolver change.
    case replayWake
    /// Per-tier DNS health and the retry it scheduled.
    case tierEvidence
    /// Smoke probes in flight.
    case smokeProbes
    /// The internet check in flight and the interface it was bound to.
    case internetProbeInFlight
    /// An answer from the chained upstream's own DNS.
    case tunnelAnswer
    /// A passed internet check.
    case internetVerification
    /// The hold after a chained socket probe declined a recovery.
    case socketReadinessRetry
    /// Resolver transport backoff, the masked-handoff exhaustion mark and the route epoch.
    case routeBackoff
    /// Idle chained DNS check pacing.
    case idleTunnelPacing
    /// Internet check failure backoff.
    case internetFailureBackoff
    /// Where the captured Device DNS addresses came from.
    case captureProvenance
    /// The last observed kind, satisfaction and routed interface index themselves.
    case pathObservation

    /// The longest a fact may outlive the callback that follows it.
    public enum Lifetime: String, Sendable {
        /// Retired by every callback. In-flight work and physical facts never carry over.
        case oneCallback
        /// Kept only across a repeat that proves the same network.
        case sameCellularRoute
        /// Kept until the route changes. Only pacing and backoff, never proof of service.
        case sameRoute
        /// Rewritten from every callback.
        case rewritten
    }

    /// The lifetime of this evidence.
    public var lifetime: Lifetime {
        switch self {
        case .queryOwnership, .physicalDNSGrants, .replayWake, .tierEvidence, .smokeProbes,
             .internetProbeInFlight:
            .oneCallback
        case .tunnelAnswer, .internetVerification, .socketReadinessRetry:
            .sameCellularRoute
        case .routeBackoff, .idleTunnelPacing, .internetFailureBackoff:
            .sameRoute
        case .captureProvenance, .pathObservation:
            .rewritten
        }
    }

    /// Whether this evidence may be kept across a callback of the given class.
    /// pinned: PathScopedEvidenceTests.testProofOfServiceNeverSurvivesAnAmbiguousRepeat
    public func survives(_ change: PathCallbackChange) -> Bool {
        switch lifetime {
        case .oneCallback, .rewritten: false
        case .sameCellularRoute: change == .repeatedCellularRoute
        case .sameRoute: change != .routeChanged
        }
    }

    /// Whether this evidence stays in use, unproven, while a check re-proves it.
    ///
    /// Only a tunnel answer, and only across a repeat that most likely is the same network.
    /// Retiring it at once published Status rechecking on every repeated Wi-Fi callback:
    /// 77 times in 15.5 minutes on one unchanged network (lavasec-infra
    /// plans/2026-12-18-ios-connectivity-recovery-tree-hardening-plan.md, sixth export).
    /// Probation is not survival. The tree orders an immediate check, an unanswered check
    /// retires the answer, and `ConnectivityHealthSupervisor.tunnelAnswerProbationSeconds`
    /// bounds the wait (`INV-PATH-1`).
    /// pinned: PathScopedEvidenceTests.testOnlyATunnelAnswerStaysOnProbationAndOnlyOnAnUnprovenRepeat
    public func staysOnProbation(_ change: PathCallbackChange) -> Bool {
        self == .tunnelAnswer && change == .repeatedUnprovenRoute
    }
}
