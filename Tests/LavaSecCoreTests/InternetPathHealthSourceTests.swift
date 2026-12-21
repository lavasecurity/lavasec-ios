import XCTest

final class InternetPathHealthSourceTests: XCTestCase {
    func testConnectingReadsOnlyTheSharedPendingClaimAndRechecksSilentRenewals() throws {
        let source = sourceCodeOnly(try readSource(.appViewModelChainedConnectLifecycle))
        let pending = try sourceBlock(in: source,
            startingAt: "if manager?.connection.status == .connecting",
            endingBefore: "providerStatusStartupObservedAt = nil")
        XCTAssertTrue(pending.contains("providerStatusOwnsPresentation = false"))
        XCTAssertTrue(pending.contains("candidate?.pendingStartupStatus(clock: clock,"))
        XCTAssertTrue(pending.contains("if chainedObservationActive {"))
        XCTAssertTrue(pending.contains("providerStatusPresentation == nil ? ProtectionStatusPublication.heartbeatSeconds"))
        XCTAssertTrue(pending.contains("self.refreshProviderStatusPublication()"))
        XCTAssertFalse(pending.contains("startVPNTunnel"))
    }

    func testDNSOnlyLifecycleOwnsTheSameHeartbeatAndPublicationAsChainedMode() throws {
        let source = sourceCodeOnly(try readPacketTunnelProviderSource())
        let heartbeat = try sourceBlock(in: source, startingAt: "func startProtectionStatusHeartbeat()",
            endingBefore: "func publishProtectionStatus(")
        XCTAssertTrue(heartbeat.contains("guard tunnelLifecycleIsActive else"))
        XCTAssertFalse(heartbeat.contains("latchedChainedLifecycleEvidenceID"))
        XCTAssertTrue(heartbeat.contains("self.sampleInternetPathHealthIfDue()"))
        let reset = try sourceBlock(in: source, startingAt: "func resetHealth()",
            endingBefore: "func startPathMonitor(")
        XCTAssertFalse(reset.contains("latchedChainedLifecycleEvidenceID"))
        XCTAssertTrue(reset.contains("self.startProtectionStatusHeartbeat()"))
        let lifecycle = try sourceBlock(in: source, startingAt: "private func beginTunnelLifecycle(",
            endingBefore: "private func invalidateTunnelLifecycle(")
        XCTAssertTrue(lifecycle.contains("self.protectionStatusLifecycleID = UUID().uuidString"))
        XCTAssertTrue(source.contains("providerLifecycleID: protectionStatusLifecycleID"))
        XCTAssertTrue(source.contains("var evidence = self.currentProtectionStatusEvidence()"))
        XCTAssertTrue(source.contains("let lifecycleID = dnsStateQueue.sync { protectionStatusLifecycleID }"))
    }

    func testDNSOnlyLivePublicationRetainsCanonicalOwnershipWithoutChainedMetadata() throws {
        let source = sourceCodeOnly(try readSource(.appViewModelChainedConnectLifecycle))
        XCTAssertTrue(source.contains("if observation == .dnsOnly, reply.statusPublication == nil"))
        XCTAssertTrue(source.contains("let usesPublicationIdentity = observation == .dnsOnly"))
        XCTAssertTrue(source.contains("providerStatusKnownDNSOnlyConnectedAt = observation == .dnsOnly"))
        XCTAssertTrue(source.contains("providerStatusKnownDNSOnlyConnectedAt == connectedAt, !providerStatusOwnsPresentation"))
        XCTAssertTrue(source.contains("providerStatusKnownDNSOnlyConnectedAt != connectedAt,"))
        let expiry = try sourceBlock(in: source, startingAt: "providerStatusExpiryTask = Task",
            endingBefore: "private func scheduleChainedObservationDeadline()")
        XCTAssertTrue(expiry.contains("self.refreshProviderStatusPublication()"))
    }

    func testOnlyAnUnchangedCellularRouteCarriesInternetVerification() throws {
        let source = try readPacketTunnelProviderSource()
        // Which callbacks count as the same cellular route is PathScopedEvidenceTests' subject.
        XCTAssertTrue(source.contains(
            "let keepsVerification = PathScopedEvidence.internetVerification.survives(change)\n"))
        XCTAssertTrue(source.contains("keepingVerificationAt: keepsVerification ? Date() : nil)"))
        XCTAssertEqual(source.components(separatedBy: "keepingVerificationAt:").count, 2,
            "no other reset site may carry verification")
    }

    func testACarriedCellularCallbackOffersRecoveryThroughTheMeter() throws {
        let source = try readPacketTunnelProviderSource()
        XCTAssertTrue(source.contains("let recoveryOfferHeld = latchedDataPathRefusal == .chainedSurrendered\n"))
        XCTAssertTrue(source.contains("&& !internetPathHealthMonitor.pathCallbackMayOfferRecovery("))
        let held = try XCTUnwrap(source.range(of: "if recoveryOfferHeld {\n                pumpChainedHandoffRecoveryIfIdle()\n"))
        let attempt = try XCTUnwrap(source.range(
            of: "} else if attemptChainedSurrenderAutoRecoveryIfNeeded(completeAbortedOnly: isInitialPathUpdate) {"))
        XCTAssertLessThan(held.lowerBound, attempt.lowerBound)
        XCTAssertEqual(source.components(separatedBy: "pathCallbackMayOfferRecovery(").count, 2,
            "only the path-update site spends the meter")
    }

    func testProviderUsesAuthorityAndCurrentEvidenceAtEveryRecoveryCommitBoundary() throws {
        let source = try readPacketTunnelProviderSource()
        let sampling = try sourceBlock(in: source, startingAt: "func sampleInternetPathHealthIfDue()",
            endingBefore: "func stopInternetPathHealth()")
        XCTAssertTrue(sampling.contains("dnsHealthAuthority().physicalInterfaceHealthProbesMayRun"))
        XCTAssertTrue(sampling.contains("self.internetPathHealthMonitor.complete(token"))
        XCTAssertTrue(sampling.contains("if self.internetPathHealthMonitor.hasNewVerification { self.attemptChainedSurrenderAutoRecoveryIfNeeded() }"))
        let recovery = try sourceBlock(in: source,
            startingAt: "func attemptChainedSurrenderAutoRecoveryIfNeeded(completeAbortedOnly:",
            endingBefore: "func reapplyTunnelNetworkSettings(")
        XCTAssertTrue(recovery.contains("guard chainedAutoRecoveryRemainsViable(stamp) else { return false }"))
        XCTAssertTrue(recovery.contains("isStillWanted: { self.chainedAutoRecoveryRemainsViable(stamp) }"))
        XCTAssertTrue(recovery.contains("self.chainedAutoRecoveryRemainsViable(stamp)\n                else"))
    }
}
