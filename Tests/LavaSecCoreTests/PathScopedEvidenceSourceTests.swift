import XCTest

@testable import LavaSecKit

/// Ties `PathScopedEvidence` to the provider's path callback in both directions, and makes a
/// new piece of evidence-like provider state a deliberate decision rather than an omission.
final class PathScopedEvidenceSourceTests: XCTestCase {
    /// The statement in the path callback that handles each kind of evidence.
    private static let sites: [PathScopedEvidence: [String]] = [
        .queryOwnership: ["self.inFlightQueryCoalescer.drainAll()"],
        .physicalDNSGrants: ["self.dnsFallbackPathEpoch += 1"],
        .replayWake: ["self.resolverReplayWindow.observe()", "self.resolverReplayWake = nil",
                      "self.resolverReplayWakeDeadline = nil"],
        .tierEvidence: ["self.resetResolverTierEvidence(keepingTunnelAnswer: keepAnswer || onProbation)"],
        .smokeProbes: ["self.invalidateInFlightSmokeProbes()"],
        .internetProbeInFlight: ["self.internetPathProbe = nil", "self.internetPathProbeInterface = "],
        .tunnelAnswer: ["self.dnsServiceEvidence.survivesPathCallback(",
                        "self.dnsServiceEvidence.staysOnProbation(after: change, sameBinding: sameBinding)"],
        .internetVerification: ["PathScopedEvidence.internetVerification.survives(change)"],
        .socketReadinessRetry: ["if !PathScopedEvidence.socketReadinessRetry.survives(change) {\n"
            + "                    self.chainedSocketReadinessRetry.reset()"],
        .routeBackoff: ["if !PathScopedEvidence.routeBackoff.survives(change) {",
                        "self.resolverBackoffPathEpoch += 1", "self.resolverBackoffPolicy.reset()",
                        "self.exhaustedMaskedDNSHandoffEpoch = nil", "self.lastPhysicalDNSHandoffEpoch = "],
        .idleTunnelPacing: ["self.tunnelVerification.routeChanged()"],
        .internetFailureBackoff: [
            "preserveFailureBackoff: PathScopedEvidence.internetFailureBackoff.survives(change)"],
        .captureProvenance: ["self.deviceDNSCaptureProvenance.observePath("],
        .pathObservation: ["self.resolverTierObservedPathKind = update.kind",
                           "self.latestMonitoredPathIsSatisfied = update.isSatisfied",
                           "self.latestPhysicalInterfaceIndex = nextPhysicalIndex"],
    ]

    /// Which registry entry owns each provider stored property the callback touches.
    private static let owners: [String: PathScopedEvidence] = [
        "dnsFallbackPathEpoch": .physicalDNSGrants,
        "resolverReplayWindow": .replayWake, "resolverReplayWake": .replayWake,
        "resolverReplayWakeDeadline": .replayWake,
        "internetPathProbe": .internetProbeInFlight, "internetPathProbeInterface": .internetProbeInFlight,
        "dnsServiceEvidence": .tunnelAnswer, "tunnelAnswerContext": .tunnelAnswer,
        "tunnelAnswerProbationSince": .tunnelAnswer,
        "internetPathHealthMonitor": .internetVerification,
        "chainedSocketReadinessRetry": .socketReadinessRetry,
        "resolverBackoffPathEpoch": .routeBackoff, "resolverBackoffPolicy": .routeBackoff,
        "exhaustedMaskedDNSHandoffEpoch": .routeBackoff, "lastPhysicalDNSHandoffEpoch": .routeBackoff,
        "tunnelVerification": .idleTunnelPacing,
        "deviceDNSCaptureProvenance": .captureProvenance,
        "resolverTierObservedPathKind": .pathObservation, "latestMonitoredPathIsSatisfied": .pathObservation,
        "latestPhysicalInterfaceIndex": .pathObservation,
        "chainedBootRecoveryPathObservation": .pathObservation, "chainedBootRecoveryPathGate": .pathObservation,
    ]

    /// Stored properties the callback reads or forwards to without owning their lifetime.
    private static let plumbing: [String: String] = [
        "health": "the published projection, rewritten from the monitors",
        "chainedRuntime": "read for the current binding; the runtime retires its own state from the path feed",
        "resolverProbeCoalescer": "asked for a fresh check; holds no evidence",
        "cellularComparison": "QA comparison only", "qaPathTime": "QA timing only",
    ]

    /// Provider state with an evidence-like name that the path callback's first turn leaves alone,
    /// and why that is right. A new property matching `evidenceWords` must be registered above or
    /// listed here with its reason.
    private static let exempt: [String: String] = [
        "pathMonitor": "the monitor itself",
        "lastObservedPathKind": "second turn: the applied observation, rewritten in handleNetworkPathUpdate",
        "lastObservedPathIsSatisfied": "second turn: the applied observation, rewritten in handleNetworkPathUpdate",
        "lastAppliedRouteEpoch": "second turn: compared against the handoff epoch the first turn wrote",
        "chainedHandoffRecoveryPending": "second turn: pumped by handleNetworkPathUpdate",
        "deviceDNSCaptureRetryCycle": "second turn: re-armed or cancelled by handleNetworkPathUpdate",
        "latestResolverTierEvidence": "retired inside resetResolverTierEvidence",
        "resolverTierRecoveryRetry": "retired inside resetResolverTierEvidence",
        "fallbackRecoverySmokeProbeWorkItem": "retired inside invalidateInFlightSmokeProbes",
        "resolverTierObservationSequence": "an ordering counter that only ever advances",
        "resolverWedgeRecoveryArmedDeadline": "its probe re-confirms the wedge when it fires",
        "resolverAdmissionExpiryDeadline": "client deadlines are kept across a path change by design",
        "resolverSmokeProbeTimer": "the repeating timer, not a result",
        "lastWireSmokeProbeAt": "a throttle that only applies above a failure streak the path change resets",
        "dnsPatchStartupRetryWork": "lifecycle-scoped patch discovery",
        "dnsPatchObservedEndpoints": "lifecycle-scoped patch discovery",
        "lastChainedDataPathStatsSample": "one session byte sample for the health window",
        "lastObservedConfigurationGeneration": "a configuration watermark",
        "publishedFallbackEvidencePolicyIdentity": "identifies the ladder policy, not the network",
        "lastObservedLockedSharedContentAt": "device-lock evidence",
        "latchedDataPathMode": "lifecycle-scoped data-path latch",
        "latchedDataPathRefusal": "lifecycle-scoped data-path latch",
        "latchedDataPathRefusalGeneration": "lifecycle-scoped data-path latch",
        "latchedChainedLifecycleEvidenceID": "lifecycle-scoped data-path latch",
        "tunnelDataPathLatchEpoch": "lifecycle-scoped data-path latch",
        "lastLoggedDeviceDNSCaptureCount": "log throttle",
        "lastLoggedDeviceDNSCaptureReason": "log throttle",
        "suppressedDeviceDNSCaptureLogCount": "log throttle",
        "lastSelfReconnectPathSkipLogAt": "log throttle",
        "qaVerifiedFamily": "QA only",
        "chainedRecoveryWindowStartedAtMillis": "QA recovery-window measurement",
        "chainedRecoveryWindowReason": "QA recovery-window measurement",
        "chainedRecoveryWindowBaselineAnswered": "QA recovery-window measurement",
        "chainedRecoveryWindowBaselineUnanswered": "QA recovery-window measurement",
        "chainedRecoveryFirstAnswerAtMillis": "QA recovery-window measurement",
        "chainedRecoveryUnansweredBeforeFirstAnswer": "QA recovery-window measurement",
        "chainedRecoveryUnansweredAtPreviousSample": "QA recovery-window measurement",
        "chainedRecoveryWindowSerial": "QA recovery-window measurement",
    ]

    private static let evidenceWords = [
        "epoch", "probe", "grant", "evidence", "verif", "retry", "backoff", "capture", "path", "answer",
        "handoff", "interface", "serial", "token", "deadline", "hold", "window", "cooldown", "observ",
    ]

    /// Instance stored `var`s of the provider class, read from its declaration file.
    private func providerStoredProperties() throws -> [String] {
        let lines = try readSource(.packetTunnelProviderCore).components(separatedBy: "\n")
        let start = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("final class PacketTunnelProvider") })
        let end = try XCTUnwrap(lines[start...].firstIndex { $0 == "}" })
        let modifiers: Set<String> = ["private", "fileprivate", "internal", "lazy", "weak",
                                      "nonisolated(unsafe)", "private(set)"]
        var names: [String] = []
        for line in lines[start..<end] where line.hasPrefix("    ") && !line.hasPrefix("     ") {
            let tokens = line.split(separator: " ").map(String.init)
            guard let keyword = tokens.firstIndex(of: "var"), keyword + 1 < tokens.count,
                  tokens[..<keyword].allSatisfy({ modifiers.contains($0) }) else { continue }
            names.append(String(tokens[keyword + 1].prefix { $0.isLetter || $0.isNumber || $0 == "_" }))
        }
        return names
    }

    private func pathCallback() throws -> String {
        try sourceBlock(in: readSource(.packetTunnelProviderNetworkPath),
            startingAt: "monitor.pathUpdateHandler =", endingBefore: "monitor.start(queue:")
    }

    private func properties(_ names: [String], referencedIn block: String) -> [String] {
        names.filter { name in
            block.components(separatedBy: "self.\(name)").dropFirst().contains { rest in
                rest.first.map { !($0.isLetter || $0.isNumber || $0 == "_") } ?? true
            }
        }
    }

    func testThePathCallbackHandlesExactlyTheRegisteredEvidence() throws {
        let callback = try pathCallback()
        XCTAssertTrue(callback.contains("let change = PathCallbackChange(\n"
            + "                previousKind: self.resolverTierObservedPathKind, nextKind: update.kind,\n"
            + "                previousSatisfied: self.latestMonitoredPathIsSatisfied, nextSatisfied: update.isSatisfied,\n"
            + "                previousIndex: self.latestPhysicalInterfaceIndex, nextIndex: nextPhysicalIndex)"))
        XCTAssertEqual(callback.components(separatedBy: "PathCallbackChange(").count, 2,
            "the callback classifies once")

        for evidence in PathScopedEvidence.allCases {
            let sites = try XCTUnwrap(Self.sites[evidence], "\(evidence) has no site in the path callback")
            for site in sites {
                XCTAssertTrue(callback.contains(site), "\(evidence) is registered but not handled: \(site)")
            }
        }

        let stored = try providerStoredProperties()
        XCTAssertGreaterThan(stored.count, 150, "the stored-property reader lost the class")
        for name in properties(stored, referencedIn: callback) {
            XCTAssertTrue(Self.owners[name] != nil || Self.plumbing[name] != nil, """
                the path callback touches `\(name)`, which no PathScopedEvidence entry owns. Add it to \
                an entry (or a new one with a lifetime), or to `plumbing` if the callback only reads it.
                """)
        }
        // No conditional retirement outside the registry: every keep-or-retire choice asks it.
        XCTAssertFalse(callback.contains("sameCellularRoute"))
        XCTAssertFalse(callback.contains("previousRouteEpoch"))
    }

    /// Repeated callbacks arrive every few seconds. If each one restarted the bound, an answer
    /// could stay unproven and healthy for as long as the callbacks kept coming.
    func testAnUnprovenAnswerIsBoundedFromItsFirstCallback() throws {
        let callback = try pathCallback()
        XCTAssertTrue(callback.contains("let onProbation = !keepAnswer && self.tunnelAnswerContext != nil\n"
            + "                && self.dnsServiceEvidence.staysOnProbation(after: change, sameBinding: sameBinding)"))
        XCTAssertTrue(callback.contains("if onProbation, self.tunnelAnswerProbationSince == nil {\n"
            + "                self.tunnelAnswerProbationSince = Date()"))
        XCTAssertEqual(callback.components(separatedBy: "self.tunnelAnswerProbationSince = ").count, 2,
            "the callback starts the bound in one place and never moves it")
        // Retirement clears it with the answer, in the evidence's own observer.
        let core = try readSource(.packetTunnelProviderCore)
        let observer = try sourceBlock(in: core, startingAt: "var dnsServiceEvidence: DNSServiceEvidence = .checking {",
            endingBefore: "var committedRecoveryGeneration")
        XCTAssertTrue(sourceContainsInOrder(["if !dnsServiceEvidence.isTunnelAnswer {", "tunnelAnswerContext = nil",
            "if tunnelAnswerProbationSince != nil {", "tunnelAnswerProbationSince = nil"], in: observer))
        let inputs = try sourceBlock(in: readPacketTunnelProviderSource(),
            startingAt: "func recoveryInputs(now: Date", endingBefore: "func recoveryDecision(now: Date")
        XCTAssertTrue(inputs.contains("inputs.tunnelAnswerProbationSince = tunnelAnswerProbationSince"))
    }

    func testEvidenceLikeProviderStateIsRegisteredOrExemptWithAReason() throws {
        let stored = try providerStoredProperties()
        let known = Set(stored)
        for name in stored where Self.evidenceWords.contains(where: { name.lowercased().contains($0) }) {
            XCTAssertTrue(Self.owners[name] != nil || Self.plumbing[name] != nil || Self.exempt[name] != nil, """
                `\(name)` looks like evidence about the network or a deadline derived from it. Decide \
                what a path callback must do with it: retire it in the callback and register it under a \
                PathScopedEvidence entry, or add it to `exempt` with the reason it may be left alone.
                """)
        }
        for name in Array(Self.owners.keys) + Array(Self.plumbing.keys) + Array(Self.exempt.keys) {
            XCTAssertTrue(known.contains(name), "`\(name)` is listed here but is no longer provider state")
        }
        let callback = try pathCallback()
        for name in properties(stored, referencedIn: callback) {
            XCTAssertNil(Self.exempt[name], "`\(name)` is exempt but the path callback now touches it")
        }
    }
}
