import XCTest

final class EvidenceStampSourceTests: XCTestCase {
    /// The surrender recovery hops to a global queue for a Keychain write and a socket probe.
    /// It captures one stamp on the DNS queue and every later fence compares that stamp, so no
    /// site in it can compare the lifecycle and forget the path, or the reverse.
    func testTheRecoveryTaskFencesOnOneStamp() throws {
        let source = try readSource(.packetTunnelProviderNetworkPath)
        let recovery = try sourceBlock(in: source,
            startingAt: "private func chainedAutoRecoveryRemainsViable(_ stamp: EvidenceStamp) -> Bool {",
            endingBefore: "func retryDeferredRecoveryIfNeeded() {")
        XCTAssertTrue(recovery.contains("let stamp = liveEvidenceStamp\n        let generation = stamp.lifecycle\n"))
        XCTAssertTrue(recovery.contains(
            "EvidenceStamp(lifecycle: tunnelLifecycleGeneration, pathEpoch: UInt64(dnsFallbackPathEpoch))"))
        XCTAssertEqual(recovery.components(separatedBy: "chainedAutoRecoveryRemainsViable(stamp)").count - 1, 3,
            "admission, the store write and the final cancel each revalidate the same stamp")
        XCTAssertEqual(recovery.components(separatedBy: "dnsFallbackPathEpoch").count - 1, 1,
            "the path epoch is read once, into the stamp; no site compares it by hand")
        XCTAssertFalse(recovery.contains("pathEpoch: pathEpoch"))
    }

    /// An internet check answers off-queue. Its completion compares the stamp it started under,
    /// so a result from an earlier lifecycle or path never reaches the monitor, the published
    /// health or the recovery offer. The monitor's token still fences a superseded probe.
    func testTheInternetCheckResultIsFencedOnItsStamp() throws {
        let source = try readSource(.packetTunnelProviderNetworkPath)
        let sampling = try sourceBlock(in: source, startingAt: "func sampleInternetPathHealthIfDue()",
            endingBefore: "func resumeChainedRecoveryAfterPreparation()")
        XCTAssertTrue(sourceContainsInOrder([
            "let stamp = liveEvidenceStamp\n",
            "guard let self, stamp.isCurrent(against: self.liveEvidenceStamp),",
            "guard self.internetPathHealthMonitor.complete(token, verified: verified,",
            "self.health.internetPath = self.internetPathHealthMonitor.snapshot",
        ], in: sampling))
        XCTAssertFalse(sampling.contains("tunnelLifecycleGeneration"))
        XCTAssertFalse(sampling.contains("dnsFallbackPathEpoch"))
    }
}
