import XCTest
@testable import LavaSecKit

final class ProtectionStatusPublicationTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 10_000)
    private func clock(_ seconds: Double, boot: String = "boot-A") -> ProtectionStatusPublicationClock.Sample {
        .init(date: date.addingTimeInterval(seconds), bootSessionID: boot,
              continuousNanoseconds: UInt64(seconds * 1_000_000_000))
    }
    private func evidence(_ seconds: Double, bytes: UInt64 = 8, ready: Bool = true,
                          epoch: UInt64 = 1, transport: UInt64 = 1, baseline: UInt64 = 0,
                          condition: ChainedRuntimeCondition = .normal, online: Bool = true,
                          active: Bool = true, id: String = "provider-A") -> ProtectionStatusEvidence {
        .init(sampledAt: date.addingTimeInterval(seconds), lifecycleIsActive: active,
              health: .init(startedAt: date, networkPathIsSatisfied: online), pauseUntil: nil,
              isChained: true, sessionGeneration: 1, forwardedBytes: bytes,
              transportGeneration: transport, setupReady: ready, providerLifecycleID: id,
              verificationEpoch: epoch, forwardingBaseline: baseline, runtimeCondition: condition)
    }
    func testPendingStartupCannotClaimFilteringOrInternetFailureInEitherMode() throws {
        for chained in [false, true] {
            var publisher = ProtectionStatusPublisher()
            var health = TunnelHealthSnapshot(startedAt: date)
            health.internetPath = .init(state: .checking, pathEpoch: 1, checkedAt: nil)
            for phase: ProtectionStartupPhase in [.starting, .discoveringDNSRoutes, .waitingForDNSRoutes, .installingRoutes] {
                let input = ProtectionStatusEvidence(sampledAt: date.addingTimeInterval(1), lifecycleIsActive: true,
                    health: health, pauseUntil: date.addingTimeInterval(100), isChained: chained,
                    sessionGeneration: 1, forwardedBytes: 100, setupReady: true, providerLifecycleID: "provider-A",
                    chainedFailure: true, startupPhase: phase)
                XCTAssertEqual(input.status(now: date.addingTimeInterval(1)), phase.status)
                let value = try XCTUnwrap(publisher.observe(input, clock: clock(1)))
                XCTAssertEqual(value.status, phase.status)
                XCTAssertFalse(GuardStatusPresentation(status: value.status).allowsPause)
            }
        }
    }

    func testWorkingInternetCannotApproveBlockedRoutePreparation() throws {
        var health = TunnelHealthSnapshot(startedAt: date, networkPathIsSatisfied: true)
        health.internetPath = .init(state: .verified, pathEpoch: 1, checkedAt: date)
        var publisher = ProtectionStatusPublisher()
        let input = ProtectionStatusEvidence(sampledAt: date.addingTimeInterval(1), lifecycleIsActive: true,
            health: health, pauseUntil: nil, isChained: false, sessionGeneration: nil, forwardedBytes: nil,
            providerLifecycleID: "provider-A", startupPhase: .blockedDNSRoutes)
        let publication = try XCTUnwrap(publisher.observe(input, clock: clock(1), inputs: .init()))
        XCTAssertEqual(publication.status, .networkSetupBlocked)
        XCTAssertEqual(publication.pendingStartupStatus(clock: clock(2), notBefore: date), .networkSetupBlocked)
        XCTAssertNil(publication.pendingStartupStatus(clock: clock(11), notBefore: date))
        XCTAssertNil(publication.pendingStartupStatus(clock: clock(2, boot: "replacement"), notBefore: date))
        XCTAssertTrue(publication.status.recommendsReconnect)
        XCTAssertFalse(GuardStatusPresentation(status: publication.status).allowsPause)
    }

    func testWakeAfterLeaseExpiryCanReadUnchangedStatusBeforeNextHeartbeat() throws {
        var publisher = ProtectionStatusPublisher()
        var reader = ProtectionStatusPublicationReader()
        var inputs = ConnectivityRecoveryInputs()
        inputs.service = .served(.tierOne, .device)
        func sample(_ seconds: Double) throws -> ProtectionStatusPublication {
            let observation = ProtectionStatusEvidence(sampledAt: clock(seconds).date, lifecycleIsActive: true,
                health: .init(startedAt: date, networkPathIsSatisfied: true), pauseUntil: nil, isChained: false,
                sessionGeneration: nil, forwardedBytes: nil, providerLifecycleID: "provider-A")
            return try XCTUnwrap(publisher.observe(observation, clock: clock(seconds), inputs: inputs))
        }
        let initial = try sample(1)
        XCTAssertTrue(reader.admit(initial, clock: clock(1), providerLifecycleID: "provider-A", connectedAt: date))
        let wake = ProtectionStatusPublication.leaseSeconds + 2
        XCTAssertEqual(reader.status(clock: clock(wake), providerLifecycleID: "provider-A", connectedAt: date), .unavailable)
        let fresh = try sample(wake)
        XCTAssertEqual(initial.status, fresh.status)
        XCTAssertEqual(initial.recovery, fresh.recovery)
        XCTAssertTrue(reader.admit(fresh, clock: clock(wake), providerLifecycleID: "provider-A", connectedAt: date))
        XCTAssertEqual(reader.status(clock: clock(wake), providerLifecycleID: "provider-A", connectedAt: date), .connected(.healthy))
        XCTAssertFalse(fresh.displaysReconnect(clock: clock(wake)))
    }

    func testBlockedSetupChangedJustAfterTickRenewsAtNextHeartbeat() throws {
        var publisher = ProtectionStatusPublisher()
        let inputs = ConnectivityRecoveryInputs()
        let tick = ProtectionStatusPublication.heartbeatSeconds
        func blocked(_ t: Double) throws -> ProtectionStatusPublication {
            let input = ProtectionStatusEvidence(sampledAt: date.addingTimeInterval(t), lifecycleIsActive: true,
                health: .init(startedAt: date, networkPathIsSatisfied: true), pauseUntil: nil, isChained: false,
                sessionGeneration: nil, forwardedBytes: nil, providerLifecycleID: "provider-A",
                startupPhase: .blockedDNSRoutes)
            return try XCTUnwrap(publisher.observe(input, clock: clock(t), inputs: inputs))
        }
        let beforeTap = try blocked(0.1)
        let tap = date.addingTimeInterval(0.2)
        XCTAssertNil(beforeTap.pendingStartupStatus(clock: clock(tick), notBefore: tap))
        let renewed = try blocked(tick)
        XCTAssertTrue(renewed.continuesReconnect(beforeTap))
        XCTAssertEqual(renewed.pendingStartupStatus(clock: clock(tick + 0.1), notBefore: tap), .networkSetupBlocked)
        XCTAssertTrue(renewed.displaysReconnect(clock: clock(tick + 0.1)))
    }

    func testOnlyFreshNegativeStartupCanDisplayBeforeConnectedIdentityProof() throws {
        var publisher = ProtectionStatusPublisher()
        let input = ProtectionStatusEvidence(sampledAt: date.addingTimeInterval(1), lifecycleIsActive: true,
            health: .init(startedAt: date), pauseUntil: nil, isChained: false,
            sessionGeneration: nil, forwardedBytes: nil, providerLifecycleID: "provider-A",
            startupPhase: .waitingForDNSRoutes)
        let publication = try XCTUnwrap(publisher.observe(input, clock: clock(1)))
        XCTAssertEqual(publication.pendingStartupStatus(clock: clock(2), notBefore: date), .networkSetupPending)
        XCTAssertNil(publication.pendingStartupStatus(clock: clock(11), notBefore: date))
        XCTAssertNil(publication.pendingStartupStatus(clock: clock(2, boot: "new-boot"), notBefore: date))
        XCTAssertNil(publication.pendingStartupStatus(clock: clock(2), notBefore: date.addingTimeInterval(2)))
        XCTAssertNil(publication.pendingStartupStatus(clock: clock(0), notBefore: date))
        let positive = try XCTUnwrap(publisher.observe(evidence(2), clock: clock(2)))
        XCTAssertNil(positive.pendingStartupStatus(clock: clock(3), notBefore: date))
    }

    func testProviderKeepsIdleProofWhileAppIsAwayAndPendingTrafficDoesNotEraseSetup() throws {
        var publisher = ProtectionStatusPublisher()
        var publication = try XCTUnwrap(publisher.observe(evidence(1), clock: clock(1)))
        for second in stride(from: 6.0, through: 3601.0, by: 5) {
            publication = try XCTUnwrap(publisher.observe(evidence(second, ready: false), clock: clock(second)))
        }
        XCTAssertEqual(publication.status, .connected(.healthy))
        XCTAssertTrue(publication.isValid(clock: clock(3602), providerLifecycleID: "provider-A", connectedAt: date))
        var setup = ProtectionStatusPublisher()
        _ = setup.observe(evidence(1, bytes: 0), clock: clock(1))
        XCTAssertEqual(setup.observe(evidence(30, bytes: 0, ready: false), clock: clock(30))?.status, .tunnelReady)
    }
    /// A repeated Wi-Fi callback leaves the answer unproven. Status holds while the check runs,
    /// and repeated callbacks cannot stretch that past the bound.
    func testAnUnprovenAnswerHoldsItsStatusOnlyUntilTheBound() throws {
        var publisher = ProtectionStatusPublisher()
        var inputs = ConnectivityRecoveryInputs()
        func publish(_ t: Double) throws -> ProtectionStatusPublication {
            try XCTUnwrap(publisher.observe(evidence(t), clock: clock(t), inputs: inputs))
        }
        let limit = ConnectivityHealthSupervisor.tunnelAnswerProbationSeconds
        inputs.service = .served(.tierZero, .upstream)
        inputs.tunnelAnswerContext = TunnelDNSContext(evidence(1))
        XCTAssertEqual(try publish(1).status, .connected(.healthy))
        inputs.tunnelAnswerProbationSince = date.addingTimeInterval(2)
        for second in [2.0, 5, 2 + limit - 0.5] {
            inputs.scope = UUID() // more callbacks on the same network
            let report = try publish(second)
            XCTAssertEqual(report.status, .connected(.healthy), "\(second)")
            XCTAssertEqual(report.recovery?.step, .verifyTunnelDNS, "\(second)")
        }
        XCTAssertEqual(try publish(2 + limit).status, .rechecking)
        // The check answered: back to an ordinary healthy answer with nothing pending.
        inputs.tunnelAnswerProbationSince = nil
        inputs.service = .verified(.tierZero, .upstream)
        let verified = try publish(3 + limit)
        XCTAssertEqual(verified.status, .connected(.healthy))
        XCTAssertNil(verified.recovery?.owner)
    }

    func testIdleRoamDoesNotWaitForClientTrafficOrRenewCheckingForever() throws {
        var publisher = ProtectionStatusPublisher()
        var inputs = ConnectivityRecoveryInputs()
        func publish(_ t: Double) throws -> ProtectionStatusPublication {
            try XCTUnwrap(publisher.observe(evidence(t), clock: clock(t), inputs: inputs))
        }
        inputs.service = .served(.tierZero, .upstream)
        inputs.tunnelAnswerContext = TunnelDNSContext(evidence(1))
        XCTAssertEqual(try publish(1).status, .connected(.healthy))
        inputs = .init() // Wi-Fi to cellular, existing streams but no fresh client DNS.
        let checking = try publish(2)
        XCTAssertEqual(checking.status, .rechecking)
        XCTAssertEqual(checking.recovery?.step, .verifyTunnelDNS)
        XCTAssertEqual(try publish(11.999).status, .rechecking)
        for second in [12.0, 17, 22, 27] {
            inputs.scope = UUID() // Repeated path notifications cannot restart the UI deadline.
            let report = try publish(second)
            XCTAssertEqual(report.status, .unavailable)
            XCTAssertEqual(report.recovery?.owner, .lava)
            XCTAssertFalse(report.displaysReconnect(clock: clock(second)))
        }
        inputs.service = .verified(.tierZero, .upstream)
        inputs.tunnelAnswerContext = TunnelDNSContext(evidence(28))
        XCTAssertEqual(try publish(28).status, .connected(.healthy))
        inputs = .init()
        XCTAssertEqual(try publish(29).status, .rechecking)
        inputs.pathSatisfied = false
        XCTAssertEqual(try publish(30).status, .connected(.networkUnavailable))
    }

    func testDNSOnlySleepDoesNotSpendActiveCheckingWindowOrRenewExpiredLease() throws {
        var publisher = ProtectionStatusPublisher()
        let inputs = ConnectivityRecoveryInputs()
        func sample(_ t: Double) throws -> ProtectionStatusPublication {
            let dns = ProtectionStatusEvidence(sampledAt: clock(t).date, lifecycleIsActive: true,
                health: .init(startedAt: date, networkPathIsSatisfied: true), pauseUntil: nil, isChained: false,
                sessionGeneration: nil, forwardedBytes: nil, providerLifecycleID: "dns")
            return try XCTUnwrap(publisher.observe(dns, clock: clock(t), inputs: inputs))
        }
        let sleeping = try sample(1)
        XCTAssertEqual(sleeping.status, .rechecking)
        publisher.suspendChecking() // The next observation can precede or replace an explicit wake.
        let woke = try sample(300)
        XCTAssertEqual(woke.revision, sleeping.revision + 1)
        XCTAssertTrue(woke.isValid(clock: clock(309), providerLifecycleID: "dns", connectedAt: date))
        XCTAssertFalse(woke.isValid(clock: clock(310), providerLifecycleID: "dns", connectedAt: date))
        XCTAssertEqual(woke.status, .rechecking)
        XCTAssertEqual(try sample(309).status, .rechecking)
        XCTAssertEqual(try sample(310).status, .unavailable)
    }

    func testLookupCannotBorrowSuccessorTransportAtCompletion() throws {
        var publisher = ProtectionStatusPublisher()
        var inputs = ConnectivityRecoveryInputs()
        let original = try XCTUnwrap(publisher.observe(evidence(1), clock: clock(1), inputs: inputs))
        let admitted = try XCTUnwrap(TunnelDNSContext(original))
        inputs.service = .served(.tierZero, .upstream)
        inputs.tunnelAnswerContext = admitted
        let first = try XCTUnwrap(publisher.observe(evidence(2), clock: clock(2), inputs: inputs))
        XCTAssertEqual(first.status, .connected(.healthy))
        let changed = try XCTUnwrap(publisher.observe(evidence(3, transport: 2), clock: clock(3), inputs: inputs))
        XCTAssertNotEqual(TunnelDNSContext(changed), admitted)
        XCTAssertEqual(changed.status, .rechecking)
        XCTAssertEqual(changed.recovery?.service, .checking)
        XCTAssertEqual(changed.recovery?.step, .verifyTunnelDNS)
        inputs.tunnelAnswerContext = TunnelDNSContext(changed)
        inputs.service = .verified(.tierZero, .upstream)
        let fresh = try XCTUnwrap(publisher.observe(evidence(4, bytes: 10, transport: 2), clock: clock(4), inputs: inputs))
        XCTAssertEqual(fresh.status, .connected(.healthy))
    }

    func testRevalidationWaitIsBoundedAndDNSAloneCannotConfirmForwarding() throws {
        var publisher = ProtectionStatusPublisher()
        var inputs = ConnectivityRecoveryInputs()
        func sample(_ t: Double, _ condition: ChainedRuntimeCondition, bytes: UInt64 = 8) -> ProtectionStatus? {
            publisher.observe(evidence(t, bytes: bytes, epoch: 2, baseline: 8, condition: condition),
                              clock: clock(t), inputs: inputs)?.status
        }
        XCTAssertEqual(sample(1, .suspended), .rechecking)
        XCTAssertEqual(sample(400, .revalidating), .rechecking)
        inputs.service = .verified(.tierZero, .upstream)
        inputs.tunnelAnswerContext = TunnelDNSContext(evidence(401, epoch: 2))
        XCTAssertEqual(sample(401, .revalidating), .rechecking)
        XCTAssertEqual(sample(410, .revalidating), .unavailable)
        XCTAssertEqual(sample(411, .normal), .tunnelReady)
        XCTAssertEqual(sample(412, .normal, bytes: 9), .connected(.healthy))
    }

    func testKnownNegativeEvidenceImmediatelyReplacesHealthyPublication() throws {
        for (condition, expected): (ChainedRuntimeCondition, ProtectionStatus) in [
            (.recovering, .vpnRecovering), (.offline, .connected(.networkUnavailable)),
            (.suspended, .rechecking), (.revalidating, .rechecking), (.retired, .unavailable)
        ] {
            var publisher = ProtectionStatusPublisher()
            _ = publisher.observe(evidence(1), clock: clock(1))
            XCTAssertEqual(publisher.observe(evidence(1.1, condition: condition), clock: clock(1.1))?.status, expected)
        }
        var publisher = ProtectionStatusPublisher()
        _ = publisher.observe(evidence(1), clock: clock(1))
        XCTAssertEqual(publisher.observe(evidence(1.1, online: false), clock: clock(1.1))?.status,
                       .connected(.networkUnavailable))
        XCTAssertEqual(publisher.observe(evidence(1.2, active: false), clock: clock(1.2))?.status, .unavailable)
    }

    func testDNSOnlyPublicationCarriesInternetFailureAndUsesTheSameLeaseAndIncarnationFence() throws {
        var publisher = ProtectionStatusPublisher()
        func evidence(_ second: Double, verified: Bool) -> ProtectionStatusEvidence {
            var health = TunnelHealthSnapshot(startedAt: date, networkPathIsSatisfied: true)
            health.internetPath = .init(state: verified ? .verified : .unverified, pathEpoch: 1,
                checkedAt: date.addingTimeInterval(second))
            return .init(sampledAt: date.addingTimeInterval(second), lifecycleIsActive: true, health: health,
                pauseUntil: nil, isChained: false, sessionGeneration: nil, forwardedBytes: nil,
                providerLifecycleID: "dns-provider")
        }
        let publication = try XCTUnwrap(publisher.observe(evidence(1, verified: false), clock: clock(1)))
        XCTAssertEqual(publication.status, .internetUnverified)
        let reply = ChainedHandshakeStatus(isChained: false, hasHandshake: false, everHandshaked: false,
            statusPublication: publication)
        XCTAssertNil(reply.providerLifecycleID, "DNS-only must not invent chained runtime evidence")
        XCTAssertEqual(ChainedHandshakeStatus.decode(reply.encoded())?.statusPublication, publication)
        var reader = ProtectionStatusPublicationReader()
        XCTAssertTrue(reader.admit(publication, clock: clock(2), providerLifecycleID: "dns-provider", connectedAt: date))
        XCTAssertEqual(reader.status(clock: clock(2), providerLifecycleID: "dns-provider", connectedAt: date), .internetUnverified)
        XCTAssertEqual(reader.status(clock: clock(11), providerLifecycleID: "dns-provider", connectedAt: date), .unavailable)
        XCTAssertEqual(reader.status(clock: clock(2), providerLifecycleID: "new-provider", connectedAt: date), .unavailable)
        let recovered = try XCTUnwrap(publisher.observe(evidence(12, verified: true), clock: clock(12)))
        XCTAssertEqual(recovered.status, .connected(.healthy))
        XCTAssertTrue(reader.admit(recovered, clock: clock(12), providerLifecycleID: "dns-provider", connectedAt: date))
        XCTAssertFalse(reader.admit(publication, clock: clock(12), providerLifecycleID: "dns-provider", connectedAt: date))
        // No semantic-change nudge is needed: the app consumes the file's renewal at its old deadline.
        let renewal = try XCTUnwrap(publisher.observe(evidence(17, verified: true), clock: clock(17)))
        XCTAssertTrue(reader.admit(renewal, clock: clock(22), providerLifecycleID: "dns-provider", connectedAt: date))
        XCTAssertEqual(reader.status(clock: clock(22), providerLifecycleID: "dns-provider", connectedAt: date), .connected(.healthy))
        XCTAssertFalse(reader.admit(nil, clock: clock(27), providerLifecycleID: "dns-provider", connectedAt: date))
        XCTAssertEqual(reader.status(clock: clock(27), providerLifecycleID: "dns-provider", connectedAt: date), .unavailable)
    }
    func testWakeAndTransportEpochCannotBorrowOldForwardingProof() throws {
        var publisher = ProtectionStatusPublisher()
        _ = publisher.observe(evidence(1, bytes: 100), clock: clock(1))
        let woke = try XCTUnwrap(publisher.observe(evidence(2, bytes: 100, ready: false, epoch: 2, baseline: 100), clock: clock(2)))
        XCTAssertNotEqual(woke.status, .connected(.healthy))
        XCTAssertEqual(publisher.observe(evidence(3, bytes: 101, ready: false, epoch: 2, baseline: 100), clock: clock(3))?.status,
                       .connected(.healthy))
        let moved = try XCTUnwrap(publisher.observe(evidence(4, bytes: 0, ready: false, epoch: 2, transport: 2), clock: clock(4)))
        XCTAssertNotEqual(moved.status, .connected(.healthy))
    }
    func testLeaseIncludesSleepAndRejectsRebootFutureTimeAndNewConnectedSession() throws {
        var publisher = ProtectionStatusPublisher()
        let publication = try XCTUnwrap(publisher.observe(evidence(1), clock: clock(1)))
        XCTAssertTrue(publication.isValid(clock: clock(10.999), providerLifecycleID: "provider-A", connectedAt: date))
        for sample in [clock(11), clock(3600), clock(0), clock(2, boot: "boot-B")] {
            XCTAssertFalse(publication.isValid(clock: sample, providerLifecycleID: "provider-A", connectedAt: date))
        }
        XCTAssertFalse(publication.isValid(clock: clock(2), providerLifecycleID: "provider-B", connectedAt: date))
        XCTAssertFalse(publication.isValid(clock: clock(2), providerLifecycleID: "provider-A", connectedAt: date.addingTimeInterval(1.5)))
        let rollback = ProtectionStatusPublicationClock.Sample(date: date.addingTimeInterval(-3600),
            bootSessionID: "boot-A", continuousNanoseconds: 11_000_000_000)
        XCTAssertFalse(publication.isValid(clock: rollback, providerLifecycleID: "provider-A", connectedAt: date))
    }
    func testStartupPublicationBeforeNEConnectedDateNeedsFencedLiveProofToTakeOwnership() throws {
        var publisher = ProtectionStatusPublisher()
        let startup = try XCTUnwrap(publisher.observe(evidence(1), clock: clock(1)))
        let connectedAt = date.addingTimeInterval(1.01)
        var reader = ProtectionStatusPublicationReader()
        XCTAssertFalse(reader.admit(startup, clock: clock(1.02), providerLifecycleID: nil, connectedAt: connectedAt))
        XCTAssertFalse(reader.admit(startup, clock: clock(1.03), providerLifecycleID: "provider-A", connectedAt: connectedAt))
        XCTAssertNil(reader.publication, "unadmitted startup files cannot own the operational surface")
        let proof = ProtectionStatusPublicationConnectionProof(publication: startup,
            connectedAt: connectedAt, verifiedAt: clock(1.04))
        XCTAssertTrue(reader.admit(startup, clock: clock(1.04), providerLifecycleID: "provider-A",
            connectedAt: connectedAt, connectionProof: proof))
        XCTAssertEqual(reader.status(clock: clock(1.04), providerLifecycleID: "provider-A",
            connectedAt: connectedAt, connectionProof: proof), .connected(.healthy))
        XCTAssertEqual(reader.status(clock: clock(11), providerLifecycleID: "provider-A",
            connectedAt: connectedAt, connectionProof: proof), .unavailable, "startup proof never renews the lease")
    }
    func testDelayedReplyCannotOverwriteFailureAndMissingRepliesDoNotRenewLease() throws {
        var publisher = ProtectionStatusPublisher()
        let healthy = try XCTUnwrap(publisher.observe(evidence(1), clock: clock(1)))
        let failure = try XCTUnwrap(publisher.observe(evidence(2, online: false), clock: clock(2)))
        var reader = ProtectionStatusPublicationReader()
        XCTAssertTrue(reader.admit(failure, clock: clock(2), providerLifecycleID: "provider-A", connectedAt: date))
        XCTAssertFalse(reader.admit(healthy, clock: clock(3), providerLifecycleID: "provider-A", connectedAt: date))
        XCTAssertEqual(reader.status(clock: clock(3), providerLifecycleID: "provider-A", connectedAt: date), failure.status)
        for second in [4.0, 6, 9, 12] {
            XCTAssertFalse(reader.admit(nil, clock: clock(second), providerLifecycleID: "provider-A", connectedAt: date))
        }
        XCTAssertEqual(reader.status(clock: clock(12), providerLifecycleID: "provider-A", connectedAt: date), .unavailable)
        XCTAssertEqual(reader.status(clock: clock(3), providerLifecycleID: "provider-B", connectedAt: date), .unavailable)
        let roundTrip = try JSONDecoder().decode(ProtectionStatusPublication.self, from: JSONEncoder().encode(failure))
        XCTAssertEqual(roundTrip, failure)
        let wire = ChainedHandshakeStatus(isChained: true, hasHandshake: true, everHandshaked: true,
            statusPublication: failure)
        XCTAssertEqual(ChainedHandshakeStatus.decode(wire.encoded())?.statusPublication, failure)
        var shortcutEvidence = evidence(2, online: false)
        shortcutEvidence.statusPublication = failure
        XCTAssertEqual(try JSONDecoder().decode(ProtectionStatusEvidence.self,
            from: JSONEncoder().encode(shortcutEvidence)).statusPublication, failure)
    }

    func testCounterRegressionCannotRetainConfirmationAndUnreadableClockCannotPublish() throws {
        var publisher = ProtectionStatusPublisher()
        _ = publisher.observe(evidence(1, bytes: 100), clock: clock(1))
        let regressed = try XCTUnwrap(publisher.observe(evidence(2, bytes: 5, ready: false), clock: clock(2)))
        let idle = try XCTUnwrap(publisher.observe(evidence(3, bytes: 5, ready: false), clock: clock(3)))
        XCTAssertNotEqual(regressed.status, .connected(.healthy))
        XCTAssertNotEqual(idle.status, .connected(.healthy))
        XCTAssertEqual(publisher.observe(evidence(4, bytes: 6, ready: false), clock: clock(4))?.status,
                       .connected(.healthy))
        XCTAssertNil(publisher.observe(evidence(5), clock: .init(date: date, bootSessionID: nil,
            continuousNanoseconds: 5_000_000_000)))
    }

    func testForeignPublicationOnlyChallengesOlderIdentityProofInTheSameLiveClockDomain() throws {
        var publisher = ProtectionStatusPublisher()
        let publication = try XCTUnwrap(publisher.observe(evidence(2), clock: clock(2)))
        XCTAssertTrue(publication.requiresIdentityRevalidation(providerLifecycleID: "provider-B", verifiedAt: clock(1), clock: clock(3)))
        XCTAssertTrue(publication.requiresIdentityRevalidation(providerLifecycleID: nil, verifiedAt: nil, clock: clock(3)))
        XCTAssertFalse(publication.requiresIdentityRevalidation(providerLifecycleID: "provider-B", verifiedAt: clock(3), clock: clock(4)))
        XCTAssertFalse(publication.requiresIdentityRevalidation(providerLifecycleID: "provider-A", verifiedAt: nil, clock: clock(3)))
        XCTAssertFalse(publication.requiresIdentityRevalidation(providerLifecycleID: "provider-B", verifiedAt: clock(1), clock: clock(12)))
        XCTAssertFalse(publication.requiresIdentityRevalidation(providerLifecycleID: "provider-B", verifiedAt: nil, clock: clock(3, boot: "boot-B")))
    }

    func testLiveConnectionProofSurvivesWallClockRollbackWithoutBypassingIdentityOrLease() throws {
        var publisher = ProtectionStatusPublisher()
        _ = publisher.observe(evidence(1), clock: clock(1))
        let rollback = ProtectionStatusPublicationClock.Sample(date: date.addingTimeInterval(-3600),
            bootSessionID: "boot-A", continuousNanoseconds: 2_000_000_000)
        let publication = try XCTUnwrap(publisher.observe(evidence(2), clock: rollback))
        let proof = ProtectionStatusPublicationConnectionProof(publication: publication, connectedAt: date, verifiedAt: clock(1))
        var reader = ProtectionStatusPublicationReader()
        XCTAssertFalse(reader.admit(publication, clock: rollback, providerLifecycleID: "provider-A", connectedAt: date))
        XCTAssertTrue(reader.admit(publication, clock: rollback, providerLifecycleID: "provider-A", connectedAt: date,
            connectionProof: proof))
        XCTAssertEqual(reader.status(clock: rollback, providerLifecycleID: "provider-A", connectedAt: date,
            connectionProof: proof), publication.status)
        XCTAssertFalse(publication.isValid(clock: rollback, providerLifecycleID: "provider-B", connectedAt: date,
            connectionProof: proof))
        XCTAssertFalse(publication.isValid(clock: clock(12), providerLifecycleID: "provider-A", connectedAt: date,
            connectionProof: proof))
        XCTAssertFalse(publication.isValid(clock: clock(3, boot: "boot-B"), providerLifecycleID: "provider-A", connectedAt: date,
            connectionProof: proof))
        XCTAssertFalse(publication.isValid(clock: rollback, providerLifecycleID: "provider-A", connectedAt: nil,
            connectionProof: proof))
        XCTAssertFalse(rollback.isAtOrAfter(clock(3)))
        XCTAssertTrue(rollback.isAtOrAfter(clock(1)))
        XCTAssertFalse(rollback.isAtOrAfter(clock(1, boot: "boot-B")))
    }

    func testFencedLiveReplyBridgesChangedBootTimeFallbackOnlyForItsProviderAndObserverBoot() throws {
        var publisher = ProtectionStatusPublisher()
        let publication = try XCTUnwrap(publisher.observe(evidence(2), clock: clock(2)))
        let appClock = clock(3, boot: "boot-time-after-edit")
        let proof = ProtectionStatusPublicationConnectionProof(publication: publication, connectedAt: date, verifiedAt: appClock)
        var reader = ProtectionStatusPublicationReader()
        XCTAssertFalse(reader.admit(publication, clock: appClock, providerLifecycleID: "provider-A", connectedAt: date))
        XCTAssertTrue(reader.admit(publication, clock: appClock, providerLifecycleID: "provider-A", connectedAt: date,
            connectionProof: proof))
        XCTAssertEqual(publication.remainingLease(clock: appClock, connectionProof: proof), 9)
        XCTAssertEqual(reader.status(clock: appClock, providerLifecycleID: "provider-A", connectedAt: date,
            connectionProof: proof), .connected(.healthy))
        XCTAssertEqual(reader.status(clock: appClock, providerLifecycleID: "provider-A", connectedAt: date.addingTimeInterval(0.5),
            connectionProof: proof), .unavailable)
        XCTAssertEqual(reader.status(clock: clock(12, boot: "boot-time-after-edit"), providerLifecycleID: "provider-A", connectedAt: date,
            connectionProof: proof), .unavailable)
        XCTAssertEqual(reader.status(clock: clock(4, boot: "new-boot"), providerLifecycleID: "provider-A", connectedAt: date,
            connectionProof: proof), .unavailable)
        var replacement = ProtectionStatusPublisher()
        let foreign = try XCTUnwrap(replacement.observe(evidence(4, id: "provider-B"), clock: clock(4)))
        XCTAssertFalse(foreign.isValid(clock: clock(5, boot: "boot-time-after-edit"), providerLifecycleID: "provider-B", connectedAt: date,
            connectionProof: proof))
        XCTAssertTrue(foreign.requiresIdentityRevalidation(providerLifecycleID: "provider-A", verifiedAt: appClock,
            clock: clock(5, boot: "boot-time-after-edit"), connectionProof: proof))
        let failure = try XCTUnwrap(publisher.observe(evidence(5, online: false), clock: clock(5)))
        XCTAssertTrue(reader.admit(failure, clock: clock(6, boot: "boot-time-after-edit"), providerLifecycleID: "provider-A", connectedAt: date,
            connectionProof: proof))
        XCTAssertFalse(reader.admit(publication, clock: clock(6, boot: "boot-time-after-edit"), providerLifecycleID: "provider-A", connectedAt: date,
            connectionProof: proof))
        XCTAssertEqual(reader.status(clock: clock(6, boot: "boot-time-after-edit"), providerLifecycleID: "provider-A", connectedAt: date,
            connectionProof: proof), .connected(.networkUnavailable))
    }

    func testEstablishmentTimeoutUsesContinuousElapsedTimeAcrossWallClockJumps() throws {
        var publisher = ProtectionStatusPublisher()
        XCTAssertEqual(try XCTUnwrap(publisher.observe(evidence(1, bytes: 0, ready: false), clock: clock(1))).status, .establishing)
        for (second, jump) in [(2.0, 3600.0), (3.0, -3600.0)] {
            let changedClock = ProtectionStatusPublicationClock.Sample(date: date.addingTimeInterval(jump),
                bootSessionID: "boot-A", continuousNanoseconds: UInt64(second * 1_000_000_000))
            XCTAssertEqual(try XCTUnwrap(publisher.observe(evidence(second, bytes: 0, ready: false), clock: changedClock)).status, .establishing)
        }
        let expiredAt = 1 + ChainedConnectLifecyclePolicy.establishmentTimeoutSeconds
        let unchangedWallClock = ProtectionStatusPublicationClock.Sample(date: date,
            bootSessionID: "boot-A", continuousNanoseconds: UInt64(expiredAt * 1_000_000_000))
        XCTAssertEqual(try XCTUnwrap(publisher.observe(evidence(expiredAt, bytes: 0, ready: false), clock: unchangedWallClock)).status, .vpnUnconfirmed)
    }
}

// The lifecycle and lease fixtures model a serving DNS route unless a test explicitly
// supplies different inputs. Production must always provide its observed recovery facts.
extension ProtectionStatusPublisher {
    mutating func observe(_ evidence: ProtectionStatusEvidence,
                          clock: ProtectionStatusPublicationClock.Sample) -> ProtectionStatusPublication? {
        var facts = ConnectivityRecoveryInputs()
        facts.service = evidence.isChained ? .served(.tierZero, .upstream) : .served(.tierOne, .fixed)
        facts.tunnelAnswerContext = TunnelDNSContext(evidence)
        return observe(evidence, clock: clock, inputs: facts)
    }
}
