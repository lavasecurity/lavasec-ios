import XCTest

final class ProviderGapSourceTests: XCTestCase {
    /// The stamp is written at the single cancellation site, so no restart or mode change can
    /// skip it, and it is logged where a start becomes ready, never at entry.
    func testEveryCommittedCancelLeavesAStampTheNextReadyStartLogs() throws {
        let source = try readPacketTunnelProviderSource()
        let commit = try sourceBlock(in: source, startingAt: "func commitRecovery(", endingBefore: "func commitModeTransition(")
        let stamp = try XCTUnwrap(commit.range(of: "forKey: LavaSecAppGroup.providerGapStampDefaultsKeyName)"))
        let cancel = try XCTUnwrap(commit.range(of: "cancelTunnelWithError(nil)"))
        XCTAssertLessThan(stamp.lowerBound, cancel.lowerBound, "the stamp must be written before the cancel is issued")
        XCTAssertTrue(commit.contains("uptimeSeconds: ProcessInfo.processInfo.systemUptime, reason: \"\\(expected)\","))
        XCTAssertTrue(commit.contains("bootID: ProviderGapStamp.currentBootID).storedValue,"),
            "uptime readings from two boots are not comparable, so the stamp names its boot")

        XCTAssertEqual(source.components(separatedBy: "Self.logProviderGapIfStamped()").count - 1, 2,
            "both ready points log the gap: the ordinary start and the pre-unlock flush")
        XCTAssertTrue(source.contains(
            "Self.closeDanglingSelfReconnectGapIfNeeded()\n                    Self.logProviderGapIfStamped()\n"
                + "                    LavaSecDeviceDebugLog.append(component: \"tunnel\", event: \"startTunnel-ready\")"))
        let log = try sourceBlock(in: source, startingAt: "static func logProviderGapIfStamped() {",
            endingBefore: "static func closeDanglingSelfReconnectGapIfNeeded(")
        XCTAssertTrue(log.contains("defaults.removeObject(forKey: LavaSecAppGroup.providerGapStampDefaultsKeyName)"),
            "a stamp is logged once")
        XCTAssertTrue(log.contains("nowBootID: ProviderGapStamp.currentBootID)"))
    }

    /// The Device DNS restart is decided without the internet check. Its log line carries the
    /// check's state so a field log can count restarts taken before the network was proven up.
    func testDeviceDNSRestartDecisionsLogTheInternetCheckState() throws {
        let source = try readPacketTunnelProviderSource()
        let evaluate = try sourceBlock(in: source, startingAt: "func evaluateDeviceDNSTierRecapture(",
            endingBefore: "func deviceDNSTierRecaptureIsEligible(")
        XCTAssertTrue(evaluate.contains("\"internetState\": health.internetPath?.state.rawValue ?? \"none\","))
    }
}
