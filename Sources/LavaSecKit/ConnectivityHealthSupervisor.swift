import Foundation

/// Signal diagnostics. A signal by itself cannot authorize any recovery command.
public struct ConnectivityHealthAssessment: Equatable, Sendable {
    /// The worst level across the composed signals — the currency the three-level ``HealthVerdict``
    /// exists to make combinable. `.healthy` iff every signal is healthy.
    public let overallLevel: HealthVerdict.Level

    /// Each signal's verdict, keyed by id. A consumer surfaces the non-healthy ones (with their
    /// `reason` diagnostic label) to say WHICH dimension is degraded/down, not merely that one is.
    public let verdicts: [ConnectivityHealthSignalID: HealthVerdict]

    /// Action projected from the supplied decision. Raw diagnostics grant no reconnect.
    public let recommendedAction: ProtectionConnectivityAction

    public init(
        overallLevel: HealthVerdict.Level,
        verdicts: [ConnectivityHealthSignalID: HealthVerdict],
        recommendedAction: ProtectionConnectivityAction
    ) {
        self.overallLevel = overallLevel
        self.verdicts = verdicts
        self.recommendedAction = recommendedAction
    }

    /// The verdict for one signal, or `.healthy` if that signal was not evaluated (an empty/partial
    /// supervisor). Lets a consumer read a dimension without unwrapping the dictionary.
    public func verdict(for id: ConnectivityHealthSignalID) -> HealthVerdict {
        verdicts[id] ?? .healthy
    }

    /// The non-healthy signals in a STABLE order (``ConnectivityHealthSignalID/allCases``), so a
    /// surface lists degraded/down dimensions deterministically instead of in dictionary order.
    public var unhealthySignals: [(id: ConnectivityHealthSignalID, verdict: HealthVerdict)] {
        ConnectivityHealthSignalID.allCases.compactMap { id in
            guard let verdict = verdicts[id], verdict.level != .healthy else { return nil }
            return (id, verdict)
        }
    }
}

/// Composes signal diagnostics and owns the ordered recovery decision in ConnectivityRecovery.swift.
/// The physical resolver and HTTPS signals have no authority while the chain is latched.
public struct ConnectivityHealthSupervisor: Sendable {
    private let signals: [any ConnectivityHealthSignal]

    /// The shipping supervisor: connectivity-health signals in stable id order.
    public init() {
        self.init(signals: [DNSResolutionHealth(), LinkPathHealth(), DataPathHealth(), InternetPathHealth()])
    }

    /// Inject a specific signal set — for tests that need a subset/order. Production uses `init()`.
    init(signals: [any ConnectivityHealthSignal]) {
        self.signals = signals
    }

    public func assess(
        for inputs: ConnectivityHealthInputs,
        authority: DNSHealthAuthority,
        recovery: ConnectivityRecovery? = nil,
        now: Date = Date()
    ) -> ConnectivityHealthAssessment {
        let verdicts = Dictionary(
            signals.map { ($0.id, verdict(from: $0, for: inputs, authority: authority, now: now)) },
            uniquingKeysWith: { first, _ in first })

        let overallLevel = verdicts.values
            .max(by: { Self.severityRank($0.level) < Self.severityRank($1.level) })?
            .level ?? .healthy

        // This diagnostics-only API has no live lifecycle or budget facts. It must not
        // synthesize a manual command. Only decide(_:inputs:now:) owns action selection.
        let recommendedAction = recovery?.assessment.primaryAction ?? .turnOff

        return ConnectivityHealthAssessment(
            overallLevel: overallLevel,
            verdicts: verdicts,
            recommendedAction: recommendedAction)
    }

    /// Physical internet evidence is also quiescent while chained; it cannot open physical egress.
    /// One signal's verdict, gated by ownership. While the tunnel supervisor owns health the
    /// DNS-resolution signal is short-circuited to `.healthy` (quiescent): it reads the physical-DNS
    /// policy over `inputs.health`, but the provider freezes the physical failure fields while chained
    /// (it mirrors only the CHAINED counters — see `mirrorChainedHealthCountersIfChanged`), so a
    /// pre-latch failure streak / device-DNS-fallback marker / uncovered failed smoke probe would
    /// otherwise produce a permanent STALE `.down`/`.degraded` that never reflects the chained path.
    /// Enforcing the short-circuit here (not merely documenting the intent) is what makes link +
    /// data-path load-bearing while chained. Link and data-path are live current-state, so they are
    /// evaluated under both owners. (Kilo, #555)
    /// pinned: ConnectivityHealthSupervisorTests.testDNSResolutionSignalIsQuiescentWhileTunnelSupervisorOwnsHealth
    private func verdict(
        from signal: any ConnectivityHealthSignal,
        for inputs: ConnectivityHealthInputs,
        authority: DNSHealthAuthority,
        now: Date
    ) -> HealthVerdict {
        if (signal.id == .dnsResolution || signal.id == .internetPath), authority.owner == .tunnelSupervisor {
            return .healthy
        }
        return signal.verdict(for: inputs, now: now)
    }

    /// Severity ordering for the overall level — `down` (2) worst, then `degraded` (1), `healthy`
    /// (0). Not the enum's `String` rawValue order (which is alphabetical and would rank `down`
    /// below `healthy`). Private: the composed `overallLevel` is what tests assert, not the rank.
    private static func severityRank(_ level: HealthVerdict.Level) -> Int {
        switch level {
        case .healthy: 0
        case .degraded: 1
        case .down: 2
        }
    }
}
