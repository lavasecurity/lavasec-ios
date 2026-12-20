import XCTest
@testable import LavaSecKit

final class InternetPathHealthTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 10_000)

    func testSatisfiedWiFiAndSuccessfulLocalDNSDoNotVerifyInternet() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 1)
        var health = TunnelHealthSnapshot(networkKind: .wifi, upstreamSuccessCount: 100,
            networkPathIsSatisfied: true)
        health.internetPath = monitor.snapshot
        let assessment = ConnectivityHealthSupervisor().assess(
            for: .init(isConnected: true, health: health),
            authority: .init(chainedIsLatched: false), now: date)
        XCTAssertEqual(assessment.verdict(for: .internetPath), .degraded("internet-unverified"))
        XCTAssertEqual(assessment.recommendedAction, .turnOff)
        XCTAssertFalse(ChainedSurrenderAutoRecoveryPolicy.hasVerifiedInternet(
            health.internetPath, pathEpoch: 1, pathIsSatisfied: true, now: date))
    }

    func testAuthorizationLossAndRestorationOnTheSameSatisfiedPath() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 7)
        let first = try XCTUnwrap(monitor.begin(now: 0, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(first, verified: true, now: 1, date: date))
        XCTAssertTrue(monitor.snapshot?.isVerified(now: date) == true)
        let revoked = try XCTUnwrap(monitor.begin(now: 301, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(revoked, verified: false, now: 302, date: date.addingTimeInterval(301)))
        XCTAssertFalse(monitor.snapshot?.isVerified(now: date.addingTimeInterval(301)) == true)
        XCTAssertNil(monitor.begin(now: 303, permitsPhysicalProbe: true))
        let restored = try XCTUnwrap(monitor.begin(now: 332, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(restored, verified: true, now: 333, date: date.addingTimeInterval(332)))
        XCTAssertTrue(ChainedSurrenderAutoRecoveryPolicy.hasVerifiedInternet(
            monitor.snapshot, pathEpoch: 7, pathIsSatisfied: true, now: date.addingTimeInterval(332)))
        XCTAssertFalse(ChainedSurrenderAutoRecoveryPolicy.hasVerifiedInternet(
            monitor.snapshot, pathEpoch: 8, pathIsSatisfied: true, now: date.addingTimeInterval(332)))
        XCTAssertFalse(ChainedSurrenderAutoRecoveryPolicy.hasVerifiedInternet(
            monitor.snapshot, pathEpoch: 7, pathIsSatisfied: false, now: date.addingTimeInterval(332)))
    }

    func testRepeatedCellularCallbackCarriesVerificationWithoutNewEvidence() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 1)
        let first = try XCTUnwrap(monitor.begin(now: 0, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(first, verified: true, now: 1, date: date))
        XCTAssertTrue(monitor.hasNewVerification)

        // A sample is in flight when the repeated callback arrives.
        let stale = try XCTUnwrap(monitor.begin(now: 301, permitsPhysicalProbe: true))
        monitor.reset(pathEpoch: 2, preserveFailureBackoff: true,
            keepingVerificationAt: date.addingTimeInterval(301))
        XCTAssertEqual(monitor.snapshot, .init(state: .verified, pathEpoch: 2, checkedAt: date))
        XCTAssertFalse(monitor.hasNewVerification)
        XCTAssertTrue(ChainedSurrenderAutoRecoveryPolicy.hasVerifiedInternet(
            monitor.snapshot, pathEpoch: 2, pathIsSatisfied: true, now: date.addingTimeInterval(301)))
        XCTAssertFalse(monitor.complete(stale, verified: true, now: 302, date: date.addingTimeInterval(302)),
            "the carried epoch must still fence work started on the old one")

        // Re-verifying the carried result is steady evidence, not a new recovery edge.
        let again = try XCTUnwrap(monitor.begin(now: 306, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(again, verified: true, now: 307, date: date.addingTimeInterval(307)))
        XCTAssertFalse(monitor.hasNewVerification)
    }

    func testCarriedVerificationKeepsItsOwnExpiryAndOtherStatesStillReset() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 1)
        let first = try XCTUnwrap(monitor.begin(now: 0, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(first, verified: true, now: 1, date: date))

        // Carrying does not extend the 360-second life of the original check.
        monitor.reset(pathEpoch: 2, keepingVerificationAt: date.addingTimeInterval(359))
        XCTAssertEqual(monitor.snapshot?.checkedAt, date)
        monitor.reset(pathEpoch: 3, keepingVerificationAt: date.addingTimeInterval(360))
        XCTAssertEqual(monitor.snapshot, .init(state: .checking, pathEpoch: 3, checkedAt: nil))

        // Without a date, and for any state but verified, the reset is the old one.
        let second = try XCTUnwrap(monitor.begin(now: 400, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(second, verified: true, now: 401, date: date.addingTimeInterval(401)))
        monitor.reset(pathEpoch: 4)
        XCTAssertEqual(monitor.snapshot?.state, .checking)
        let third = try XCTUnwrap(monitor.begin(now: 406, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(third, verified: false, now: 407, date: date.addingTimeInterval(407)))
        monitor.reset(pathEpoch: 5, keepingVerificationAt: date.addingTimeInterval(408))
        XCTAssertEqual(monitor.snapshot?.state, .checking)
    }

    func testCarriedCallbacksOfferRecoveryOncePerMinute() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 1)
        XCTAssertTrue(monitor.pathCallbackMayOfferRecovery(now: 0), "A reset to checking is gated by the check itself.")
        XCTAssertTrue(monitor.pathCallbackMayOfferRecovery(now: 0))
        let first = try XCTUnwrap(monitor.begin(now: 0, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(first, verified: true, now: 1, date: date))

        // 2026-12-19 field export: one callback about every 4.5 seconds on one live bearer.
        var offers = 0
        for step in 0..<40 {
            let elapsed = 2 + Double(step) * 4.5
            monitor.reset(pathEpoch: UInt64(2 + step), keepingVerificationAt: date.addingTimeInterval(elapsed))
            if monitor.pathCallbackMayOfferRecovery(now: elapsed) { offers += 1 }
        }
        XCTAssertEqual(offers, 3, "177.5 seconds of carried callbacks offer at 2, 65 and 128 seconds.")

        // A real route change resets to checking and clears the meter for the next carry.
        monitor.reset(pathEpoch: 100)
        XCTAssertTrue(monitor.pathCallbackMayOfferRecovery(now: 180))
        let second = try XCTUnwrap(monitor.begin(now: 180, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(second, verified: true, now: 181, date: date.addingTimeInterval(181)))
        monitor.reset(pathEpoch: 101, keepingVerificationAt: date.addingTimeInterval(182))
        XCTAssertTrue(monitor.pathCallbackMayOfferRecovery(now: 182))
        XCTAssertFalse(monitor.pathCallbackMayOfferRecovery(now: 183))
    }

    func testEquivalentPathKeepsFailedProbeBackoffButFencesOldResults() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 1)
        let first = try XCTUnwrap(monitor.begin(now: 0, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(first, verified: false, now: 1, date: date))
        monitor.reset(pathEpoch: 2, preserveFailureBackoff: true)
        XCTAssertNil(monitor.begin(now: 8, permitsPhysicalProbe: true))
        XCTAssertNotNil(monitor.begin(now: 31, permitsPhysicalProbe: true))
        XCTAssertFalse(monitor.complete(first, verified: true, now: 32, date: date))
    }

    func testOldPathAndStoppedCompletionsCannotAuthorizeRecovery() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 1)
        let old = try XCTUnwrap(monitor.begin(now: 0, permitsPhysicalProbe: true))
        monitor.reset(pathEpoch: 2)
        XCTAssertFalse(monitor.complete(old, verified: true, now: 1, date: date))
        XCTAssertNil(monitor.begin(now: 1, permitsPhysicalProbe: true), "path callbacks cannot create a probe storm")
        let current = try XCTUnwrap(monitor.begin(now: 5, permitsPhysicalProbe: true))
        monitor.stop()
        XCTAssertFalse(monitor.complete(current, verified: true, now: 6, date: date))
        XCTAssertNil(monitor.snapshot)
        XCTAssertNil(monitor.begin(now: 10, permitsPhysicalProbe: true))
    }

    func testSteadyHealthyChecksDoNotRestartTheRecoveryLoop() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 1)
        let first = try XCTUnwrap(monitor.begin(now: 0, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(first, verified: true, now: 0, date: date))
        XCTAssertTrue(monitor.hasNewVerification)
        let steady = try XCTUnwrap(monitor.begin(now: 300, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(steady, verified: true, now: 300, date: date.addingTimeInterval(300)))
        XCTAssertFalse(monitor.hasNewVerification)
        let failed = try XCTUnwrap(monitor.begin(now: 600, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(failed, verified: false, now: 600, date: date.addingTimeInterval(600)))
        XCTAssertFalse(monitor.hasNewVerification)
        let restored = try XCTUnwrap(monitor.begin(now: 630, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(restored, verified: true, now: 630, date: date.addingTimeInterval(630)))
        XCTAssertTrue(monitor.hasNewVerification)
    }

    func testLongPreparationCanRecoverWithFreshEvidenceAfterVerificationEdgeWasConsumed() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 7)
        for time in stride(from: 0.0, through: 1_800, by: 300) {
            let token = try XCTUnwrap(monitor.begin(now: time, permitsPhysicalProbe: true))
            XCTAssertTrue(monitor.complete(token, verified: true, now: time, date: date.addingTimeInterval(time)))
        }
        XCTAssertFalse(monitor.hasNewVerification, "Steady checks must not repeatedly restart recovery.")
        XCTAssertTrue(ChainedSurrenderAutoRecoveryPolicy.hasVerifiedInternet(monitor.snapshot,
            pathEpoch: 7, pathIsSatisfied: true, now: date.addingTimeInterval(1_805)),
            "The one startup-completion admission must evaluate fresh evidence, not only a new edge.")
        XCTAssertFalse(ChainedSurrenderAutoRecoveryPolicy.hasVerifiedInternet(monitor.snapshot,
            pathEpoch: 8, pathIsSatisfied: true, now: date.addingTimeInterval(1_805)))
        XCTAssertFalse(ChainedSurrenderAutoRecoveryPolicy.hasVerifiedInternet(monitor.snapshot,
            pathEpoch: 7, pathIsSatisfied: true, now: date.addingTimeInterval(2_160)))
        let failure = try XCTUnwrap(monitor.begin(now: 2_100, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(failure, verified: false, now: 2_101, date: date.addingTimeInterval(2_101)))
        XCTAssertFalse(ChainedSurrenderAutoRecoveryPolicy.hasVerifiedInternet(monitor.snapshot,
            pathEpoch: 7, pathIsSatisfied: true, now: date.addingTimeInterval(2_102)))
    }

    func testProbePermissionConcurrencyBackoffAndFreshness() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 1)
        XCTAssertNil(monitor.begin(now: 0, permitsPhysicalProbe: false))
        let first = try XCTUnwrap(monitor.begin(now: 0, permitsPhysicalProbe: true))
        XCTAssertNil(monitor.begin(now: 1, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(first, verified: false, now: 2, date: date))
        XCTAssertFalse(monitor.complete(first, verified: true, now: 3, date: date))
        var now: Double = 32
        for wait: Double in [60, 120, 240, 300, 300] {
            let token = try XCTUnwrap(monitor.begin(now: now, permitsPhysicalProbe: true))
            XCTAssertTrue(monitor.complete(token, verified: false, now: now, date: date))
            XCTAssertNil(monitor.begin(now: now + wait - 1, permitsPhysicalProbe: true))
            now += wait
        }
        let recovered = try XCTUnwrap(monitor.begin(now: now, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(recovered, verified: true, now: now, date: date))
        XCTAssertTrue(monitor.snapshot?.isVerified(now: date.addingTimeInterval(359)) == true)
        XCTAssertFalse(monitor.snapshot?.isVerified(now: date.addingTimeInterval(360)) == true)
        XCTAssertFalse(monitor.snapshot?.isVerified(now: date.addingTimeInterval(-1)) == true)
    }

    func testInternetEvidenceRoundTripsAndDoesNotJudgeAChainedPath() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 2)
        var health = TunnelHealthSnapshot()
        health.internetPath = monitor.snapshot
        let restored = try JSONDecoder().decode(TunnelHealthSnapshot.self, from: JSONEncoder().encode(health))
        XCTAssertEqual(restored.internetPath, health.internetPath)
        let assessment = ConnectivityHealthSupervisor().assess(for: .init(isConnected: true, health: health),
            authority: .init(chainedIsLatched: true), now: date)
        XCTAssertEqual(assessment.verdict(for: .internetPath), .healthy)
    }

    func testCanonicalPublicationAndReadOnlyStatusAgreeWithoutErasingDNSRepair() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 1)
        var health = TunnelHealthSnapshot(startedAt: date)
        health.internetPath = monitor.snapshot
        let evidence = ProtectionStatusEvidence(sampledAt: date, lifecycleIsActive: true,
            health: health, pauseUntil: nil, isChained: false, sessionGeneration: nil,
            forwardedBytes: nil, providerLifecycleID: "provider-A")
        var publisher = ProtectionStatusPublisher()
        let publication = try XCTUnwrap(publisher.observe(evidence, clock: .init(date: date,
            bootSessionID: "boot-A", continuousNanoseconds: 10_000_000_000)))
        XCTAssertEqual(publication.status, .internetUnverified)
        XCTAssertEqual(evidence.status(now: date, chainedFailure: true), .internetUnverified)
        XCTAssertFalse(publication.status.recommendsReconnect)
        XCTAssertTrue(GuardStatusPresentation(status: publication.status).allowsPause)
        let event = NetworkActivityEvent.protectionStatusChanged(publication.status)
        XCTAssertEqual(try JSONDecoder().decode(NetworkActivityEvent.self, from: JSONEncoder().encode(event)), event)
        for severity: ProtectionConnectivitySeverity in [.networkUnavailable, .needsReconnect, .dnsSlow] {
            XCTAssertEqual(ProtectionStatus.resolve(lifecycle: .connected, internetUnverified: true,
                connectivity: severity), .connected(severity))
        }
    }

    func testSurrenderRemainsVisibleAfterInternetReturnsUntilTheChainRecovers() throws {
        var monitor = InternetPathHealthMonitor()
        monitor.reset(pathEpoch: 1)
        let token = try XCTUnwrap(monitor.begin(now: 0, permitsPhysicalProbe: true))
        XCTAssertTrue(monitor.complete(token, verified: true, now: 1, date: date))
        var health = TunnelHealthSnapshot(startedAt: date)
        health.internetPath = monitor.snapshot
        let evidence = ProtectionStatusEvidence(sampledAt: date, lifecycleIsActive: true,
            health: health, pauseUntil: nil, isChained: false, sessionGeneration: nil,
            forwardedBytes: nil, providerLifecycleID: "provider-A", chainedFailure: true)
        var publisher = ProtectionStatusPublisher()
        XCTAssertEqual(publisher.observe(evidence, clock: .init(date: date, bootSessionID: "boot-A",
            continuousNanoseconds: 10_000_000_000))?.status, .chainingFailed)
        XCTAssertEqual(evidence.status(now: date), .chainingFailed)
    }

}
