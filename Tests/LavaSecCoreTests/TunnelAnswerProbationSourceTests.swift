import XCTest

@testable import LavaSecKit

/// Pins the provider wiring that ends an unproven tunnel answer's probation. The decision
/// itself is `ConnectivityHealthSupervisor.decide`, tested in `ConnectivityRecoveryTests`.
final class TunnelAnswerProbationSourceTests: XCTestCase {
    private func check() throws -> String {
        try sourceBlock(in: readPacketTunnelProviderSource(),
            startingAt: "func requestChainedDNSCheckIfDue()", endingBefore: "func scheduleResolverSmokeProbeIfNeeded")
    }

    /// The idle check normally confirms only a missing answer. On probation it must also be
    /// allowed to confirm the answer that is still in use, or the probation could only expire.
    func testTheIdleCheckMayConfirmAnUnprovenAnswer() throws {
        let block = try check()
        XCTAssertTrue(block.contains("token != nil || decision.service == .checking\n"
            + "                            || self.tunnelAnswerProbationSince != nil else { return }"))
        XCTAssertTrue(sourceContainsInOrder([
            "self.endTunnelAnswerProbation(outcome: \"verified\")",
            "self.dnsServiceEvidence = .verified(.tierZero, .upstream)",
        ], in: block))
    }

    /// A current check that found no usable DNS is the disproof. The answer is retired then,
    /// without waiting for the bound, and never by a check that path churn fenced out.
    func testAnUnansweredCheckRetiresAnUnprovenAnswer() throws {
        let block = try check()
        XCTAssertTrue(sourceContainsInOrder([
            "guard token == nil, !answered else { return }",
            "guard lifetime.runtimeIsCurrent else { return }",
            "self.tunnelVerification.unanswered(serial)",
            "if self.tunnelAnswerProbationSince != nil {",
            "self.endTunnelAnswerProbation(outcome: \"unanswered\")",
            "self.dnsServiceEvidence = .checking",
            "self.publishProtectionStatus()",
        ], in: block))
    }

    /// A client answer over T0 proves the path as well as the idle check does.
    func testAClientTunnelAnswerEndsTheProbation() throws {
        let block = try sourceBlock(in: readPacketTunnelProviderSource(),
            startingAt: "func recordResolverTierEvidence(", endingBefore: "func resolverTierEvidenceIsCurrent")
        XCTAssertTrue(sourceContainsInOrder([
            "tunnelAnswerContext = tunnelContext",
            "tunnelVerification.answered()",
            "endTunnelAnswerProbation(outcome: \"answered\")",
        ], in: block))
    }
}
