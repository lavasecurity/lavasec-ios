import XCTest

final class DNSFallbackProviderScopeSourceTests: XCTestCase {
    func testHistoryReceiptsUseOriginalIntakeTimeAfterApplyingClearRequests() throws {
        let source = try readPacketTunnelProviderSource()
        let dispatch = try sourceBlock(in: source, startingAt: "private func dispatchForwardResolution(",
                                       endingBefore: "private func attemptForwardResolution(")
        XCTAssertTrue(dispatch.containsInOrder([
            "discard:", "guard lifetime.runtimeIsCurrent else", "self.applyDiagnosticsControlIfNeeded()",
            "self.diagnostics.recordDNSFallback(DNSFallbackIncident(", "timestamp: diagnosticStartedAt"
        ]))
        XCTAssertTrue(dispatch.contains("reason: expired ? .deadlineExpired : .localUnavailable"))
        let receipts = try sourceBlock(in: source, startingAt: "func recordDNSFallbackDecisions(",
                                       endingBefore: "// MARK: - Canonical tier evidence")
        XCTAssertTrue(receipts.containsInOrder([
            "self.applyDiagnosticsControlIfNeeded()", "self.diagnostics.recordDNSFallback(DNSFallbackIncident(",
            "timestamp: startedAt"
        ]))
        XCTAssertTrue(receipts.contains("evidence.tier == result.selectedResponseTier"))
        XCTAssertTrue(receipts.contains("attempted: evidence.executionAttempted"))
        XCTAssertTrue(receipts.contains("packetSent: evidence.attemptCount > 0"))
        XCTAssertTrue(receipts.contains("DNSFallbackResponse.classify(negative, matching: query).kind == .negative"))
        XCTAssertTrue(receipts.contains("question.rawRecordType == 1 || question.rawRecordType == 28"))
    }

    func testEveryDeliveredPathInvalidatesFallbackScopeIndependentlyOfHealth() throws {
        let source = try readPacketTunnelProviderSource()
        let monitor = try sourceBlock(in: source, startingAt: "func startPathMonitor(",
                                      endingBefore: "/// Feeds one path observation")
        XCTAssertTrue(monitor.containsInOrder([
            "monitor.pathUpdateHandler =", "let nextPhysicalIndex =", "self.dnsFallbackPathEpoch += 1",
            "self.resetResolverTierEvidence(keepingTunnelAnswer: keepAnswer || onProbation)", "self.invalidateInFlightSmokeProbes()",
            "if !PathScopedEvidence.routeBackoff.survives(change) {", "self.resolverBackoffPathEpoch += 1",
            "self.deviceDNSCaptureProvenance.observePath(", "epoch: self.dnsFallbackPathEpoch"
        ]))
        let capture = try sourceBlock(in: source, startingAt: "func currentDNSFallbackQueryContext()",
                                      endingBefore: "func refreshDeviceDNSResolverAddresses(")
        XCTAssertTrue(capture.contains("deviceDNSCaptureProvenance.isCurrent(pathEpoch: dnsFallbackPathEpoch)"))
        XCTAssertTrue(capture.contains("|path:\\(dnsFallbackPathEpoch)"))
        XCTAssertTrue(capture.contains("deviceDNSResolverAddresses.sorted().joined(separator:"))
        XCTAssertTrue(capture.contains("|latch:\\(tunnelDataPathLatchEpoch)"))
        XCTAssertFalse(capture.contains("deviceDNSCaptureProvenance.isCurrent(pathEpoch: resolverBackoffPathEpoch)"))
        XCTAssertTrue(capture.contains("configuration.dnsResolutionSelections.contains"))
        XCTAssertTrue(capture.contains("$0.isEnabled && $0.resolver?.transport == .deviceDNS"))
        XCTAssertFalse(capture.contains("let deviceIsEnabled = plan.hasEnabledDeviceDNSTier"))
    }

    func testUsableCaptureWritesUseFallbackEpochAndCannotRebindMaskedReads() throws {
        let source = try readPacketTunnelProviderSource()
        XCTAssertTrue(source.contains("hasUsableAddresses: !addresses.isEmpty, pathEpoch: self.dnsFallbackPathEpoch"))
        XCTAssertTrue(source.contains("hasUsableAddresses: !addresses.isEmpty, pathEpoch: dnsFallbackPathEpoch"))
        XCTAssertTrue(source.contains("hasUsableAddresses: !captured.isEmpty, pathEpoch: dnsFallbackPathEpoch"))
        XCTAssertFalse(source.contains("hasUsableAddresses: !captured.isEmpty, pathEpoch: resolverBackoffPathEpoch"))
    }

    func testCapturedExecutionContextIsCheckedBeforeCacheAndCoalescing() throws {
        let source = try readPacketTunnelProviderSource()
        let forward = try sourceBlock(in: source, startingAt: "func forward(",
                                      endingBefore: "private func dispatchForwardResolution(")
        XCTAssertTrue(forward.contains("let admittedPathEpoch = currentDNSFallbackPathEpoch()"))
        XCTAssertTrue(forward.containsInOrder([
            "let capturedExecutionContextIdentity = resolverConfiguration.executionContextIdentity",
            "capturedExecutionContextIdentity == currentDNSFallbackCacheIdentity()",
            "guard contextWasCurrent else", "resetResolverRuntimeStateIfNeeded(identifier:",
            "let admit =", "guard contextIsCurrent() else", "self.dnsResponseCache.cachedResponse(",
            "self.inFlightQueryCoalescer.enqueue("
        ]))
        XCTAssertTrue(forward.contains("self.currentDNSFallbackPathEpoch() == admittedPathEpoch"))
        XCTAssertTrue(forward.contains("resolverConfiguration.executionContextIdentity == self.currentDNSFallbackCacheIdentity()"))
    }

    func testOrdinaryDeviceExecutionKeepsSelectedPlanWhilePortalPermissionReceivesFreshCaptureFacts() throws {
        let source = try readPacketTunnelProviderSource()
        let execute = try sourceBlock(in: source, startingAt: "private func resolveUpstream(",
                                      endingBefore: "private func recordTierOneRungIfPresent(")
        XCTAssertTrue(execute.containsInOrder([
            "let context = currentDNSFallbackQueryContext()", "orchestrator.resolveUpstream(",
            "plan: resolverConfiguration", "context: context"
        ]))
        XCTAssertFalse(execute.contains("excludingDeviceDNSAddresses()"),
                       "ordinary Device service retains the existing preserved-capture recovery path")
        let context = try sourceBlock(in: source, startingAt: "func currentDNSFallbackQueryContext()",
                                      endingBefore: "func currentDNSFallbackCacheIdentity()")
        XCTAssertTrue(context.containsInOrder([
            "hasCurrentDeviceDNSCapture: !capture.isEmpty",
            "deviceDNSCaptureProvenance.isCurrent(pathEpoch: dnsFallbackPathEpoch)"
        ]), "the new portal negative-view rule still requires actual current-network capture ownership")
    }

    func testOrdinaryReplyAndProbeEvidenceCannotPromotePreservedCaptureToFresh() throws {
        let source = try readPacketTunnelProviderSource()
        let replies = try sourceBlock(in: source, startingAt: "func recordResolverTierReply(",
                                      endingBefore: "func recordResolverTierEvidence(")
        XCTAssertFalse(replies.contains("deviceDNSCaptureProvenance"))
        let probes = try sourceBlock(in: source, startingAt: "func scheduleResolverSmokeProbeIfNeeded(",
                                     endingBefore: "private func appendResolverHealthDeviceLog(")
        XCTAssertFalse(probes.contains("deviceDNSCaptureProvenance"),
                       "a resolver reply is service evidence and does not establish fresh system capture ownership")
    }
}

private extension String {
    func containsInOrder(_ needles: [String]) -> Bool {
        var searchRange = startIndex..<endIndex
        for needle in needles {
            guard let range = range(of: needle, range: searchRange) else { return false }
            searchRange = range.upperBound..<endIndex
        }
        return true
    }
}
