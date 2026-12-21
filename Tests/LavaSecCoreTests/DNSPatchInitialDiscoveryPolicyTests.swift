import XCTest
@testable import LavaSecKit

final class DNSPatchInitialDiscoveryPolicyTests: XCTestCase {
    func testRepeatedEquivalentPathsPreserveEvaluationButAChangedPathFencesIt() {
        var gate = DNSPatchPathObservationGate<Int>()
        var policy = DNSPatchInitialDiscoveryPolicy()
        XCTAssertTrue(gate.observe(1, on: .cellular))
        let first = token(policy.pathObserved(.cellular, isSatisfied: true))
        policy.pathObserved(.wifi, isSatisfied: false)
        for _ in 0..<100 { XCTAssertFalse(gate.observe(1, on: .cellular)) }
        XCTAssertEqual(policy.evaluationCompleted(.cellular, token: first, endpointIsAdmitted: true), .complete(.succeeded))

        policy = .init()
        let old = token(policy.pathObserved(.cellular, isSatisfied: true))
        XCTAssertTrue(gate.observe(2, on: .cellular))
        let current = token(policy.pathObserved(.cellular, isSatisfied: true))
        policy.pathObserved(.wifi, isSatisfied: false)
        XCTAssertEqual(policy.evaluationCompleted(.cellular, token: old, endpointIsAdmitted: true), .none)
        XCTAssertEqual(policy.evaluationCompleted(.cellular, token: current, endpointIsAdmitted: true), .complete(.succeeded))
        XCTAssertTrue(gate.observe(2, on: .wifi), "Interfaces have independent observations.")
    }

    private func token(_ action: DNSPatchInitialDiscoveryPolicy.Action) -> UInt64 {
        guard case .evaluate(let token) = action else {
            XCTFail("An active initial path requires a new evaluation token.")
            return 0
        }
        return token
    }

    func testBothInactivePathsSettleWithoutAnEndpoint() {
        var policy = DNSPatchInitialDiscoveryPolicy()
        XCTAssertEqual(policy.pathObserved(.wifi, isSatisfied: false), .none)
        XCTAssertEqual(policy.pathObserved(.cellular, isSatisfied: false), .complete(.succeeded))
    }

    func testAnActivePathMustProduceAnAdmittedEndpointBeforeSettlement() {
        var policy = DNSPatchInitialDiscoveryPolicy()
        let wifi = token(policy.pathObserved(.wifi, isSatisfied: true))
        XCTAssertEqual(policy.pathObserved(.cellular, isSatisfied: false), .none)
        XCTAssertEqual(policy.evaluationCompleted(.wifi, token: wifi, endpointIsAdmitted: true), .complete(.succeeded))
    }

    func testBothActiveInterfacesMustFinishInitialEvaluation() {
        var policy = DNSPatchInitialDiscoveryPolicy()
        let wifi = token(policy.pathObserved(.wifi, isSatisfied: true))
        let cellular = token(policy.pathObserved(.cellular, isSatisfied: true))
        XCTAssertEqual(policy.evaluationCompleted(.wifi, token: wifi, endpointIsAdmitted: true), .none)
        XCTAssertEqual(policy.evaluationCompleted(.cellular, token: cellular, endpointIsAdmitted: true), .complete(.succeeded))
    }

    func testMonitorSilenceConsumesTheOverallDeadlineAndFailsOnce() {
        var policy = DNSPatchInitialDiscoveryPolicy()
        XCTAssertEqual(policy.deadlineDidExpire(), .complete(.failed(.timedOut)))
        XCTAssertEqual(policy.deadlineDidExpire(), .none)
        XCTAssertEqual(policy.pathObserved(.wifi, isSatisfied: true), .none)
    }

    func testPendingConnectionCannotTurnDeadlineExpiryIntoReadiness() {
        var policy = DNSPatchInitialDiscoveryPolicy()
        let wifi = token(policy.pathObserved(.wifi, isSatisfied: true))
        policy.pathObserved(.cellular, isSatisfied: false)
        XCTAssertEqual(policy.deadlineDidExpire(), .complete(.failed(.timedOut)))
        XCTAssertEqual(policy.evaluationCompleted(.wifi, token: wifi, endpointIsAdmitted: true), .none)
    }

    /// Outage of 2026-12-19: Wi-Fi was ready in 6 ms and cellular reported "network is down"
    /// for minutes. Startup waited on cellular and stayed blocked for 138 s and 436 s.
    func testADownInterfaceSettlesAtTheDeadlineOnlyBesideAnAdmittedOne() {
        var policy = DNSPatchInitialDiscoveryPolicy()
        let wifi = token(policy.pathObserved(.wifi, isSatisfied: true))
        _ = token(policy.pathObserved(.cellular, isSatisfied: true))
        XCTAssertEqual(policy.evaluationCompleted(.wifi, token: wifi, endpointIsAdmitted: true), .none,
            "a down interface still gets the whole budget to come up")
        XCTAssertEqual(policy.deadlineDidExpire(networkDown: [.cellular]), .complete(.succeeded))
        XCTAssertEqual(policy.deadlineDidExpire(networkDown: [.cellular]), .none)

        // The same pending evaluation without the system's network-down report still fails.
        policy = .init()
        let ready = token(policy.pathObserved(.wifi, isSatisfied: true))
        _ = token(policy.pathObserved(.cellular, isSatisfied: true))
        _ = policy.evaluationCompleted(.wifi, token: ready, endpointIsAdmitted: true)
        XCTAssertEqual(policy.deadlineDidExpire(networkDown: []), .complete(.failed(.timedOut)))
        // A report about the interface that already settled excuses nothing.
        policy = .init()
        let other = token(policy.pathObserved(.wifi, isSatisfied: true))
        _ = token(policy.pathObserved(.cellular, isSatisfied: true))
        _ = policy.evaluationCompleted(.wifi, token: other, endpointIsAdmitted: true)
        XCTAssertEqual(policy.deadlineDidExpire(networkDown: [.wifi]), .complete(.failed(.timedOut)))
    }

    func testNetworkDownNeverSettlesWithoutAnAdmittedEndpoint() {
        // The only active interface is down: nothing was admitted, so nothing is known.
        var policy = DNSPatchInitialDiscoveryPolicy()
        _ = token(policy.pathObserved(.cellular, isSatisfied: true))
        policy.pathObserved(.wifi, isSatisfied: false)
        XCTAssertEqual(policy.deadlineDidExpire(networkDown: [.cellular]), .complete(.failed(.timedOut)))

        // Both down.
        policy = .init()
        _ = token(policy.pathObserved(.wifi, isSatisfied: true))
        _ = token(policy.pathObserved(.cellular, isSatisfied: true))
        XCTAssertEqual(policy.deadlineDidExpire(networkDown: [.wifi, .cellular]), .complete(.failed(.timedOut)))

        // A monitor that never called back is silence, not a down network.
        policy = .init()
        let wifi = token(policy.pathObserved(.wifi, isSatisfied: true))
        _ = policy.evaluationCompleted(.wifi, token: wifi, endpointIsAdmitted: true)
        XCTAssertEqual(policy.deadlineDidExpire(networkDown: [.cellular]), .complete(.failed(.timedOut)))

        // An admitted interface whose path was replaced is no longer admitted.
        policy = .init()
        let first = token(policy.pathObserved(.wifi, isSatisfied: true))
        _ = token(policy.pathObserved(.cellular, isSatisfied: true))
        _ = policy.evaluationCompleted(.wifi, token: first, endpointIsAdmitted: true)
        _ = token(policy.pathObserved(.wifi, isSatisfied: true))
        XCTAssertEqual(policy.deadlineDidExpire(networkDown: [.cellular]), .complete(.failed(.timedOut)))

        // The roles are symmetric: cellular admitted, Wi-Fi down.
        policy = .init()
        _ = token(policy.pathObserved(.wifi, isSatisfied: true))
        let cellular = token(policy.pathObserved(.cellular, isSatisfied: true))
        _ = policy.evaluationCompleted(.cellular, token: cellular, endpointIsAdmitted: true)
        XCTAssertEqual(policy.deadlineDidExpire(networkDown: [.wifi]), .complete(.succeeded))
    }

    func testFailedOrUnusableReadyEndpointFailsInitialEvaluation() {
        var policy = DNSPatchInitialDiscoveryPolicy()
        let wifi = token(policy.pathObserved(.wifi, isSatisfied: true))
        XCTAssertEqual(policy.evaluationCompleted(.wifi, token: wifi, endpointIsAdmitted: false),
            .complete(.failed(.evaluationFailed)))
        XCTAssertEqual(policy.cancel(), .none)
    }

    func testReplacementPathFencesTheEarlierConnection() {
        var policy = DNSPatchInitialDiscoveryPolicy()
        let old = token(policy.pathObserved(.wifi, isSatisfied: true))
        let replacement = token(policy.pathObserved(.wifi, isSatisfied: true))
        XCTAssertNotEqual(old, replacement)
        policy.pathObserved(.cellular, isSatisfied: false)
        XCTAssertEqual(policy.evaluationCompleted(.wifi, token: old, endpointIsAdmitted: true), .none)
        XCTAssertEqual(policy.evaluationCompleted(.wifi, token: old, endpointIsAdmitted: false), .none)
        XCTAssertEqual(policy.evaluationCompleted(.wifi, token: replacement, endpointIsAdmitted: true), .complete(.succeeded))
    }

    func testAnInactiveTransitionSettlesAndOldConnectionCannotUndoIt() {
        var policy = DNSPatchInitialDiscoveryPolicy()
        let wifi = token(policy.pathObserved(.wifi, isSatisfied: true))
        XCTAssertEqual(policy.pathObserved(.wifi, isSatisfied: false), .none)
        XCTAssertEqual(policy.pathObserved(.cellular, isSatisfied: false), .complete(.succeeded))
        XCTAssertEqual(policy.evaluationCompleted(.wifi, token: wifi, endpointIsAdmitted: false), .none)
    }

    func testASettledInterfaceThatChangesWhileTheOtherWaitsNeedsFreshEvaluation() {
        var policy = DNSPatchInitialDiscoveryPolicy()
        policy.pathObserved(.wifi, isSatisfied: false)
        let wifi = token(policy.pathObserved(.wifi, isSatisfied: true))
        XCTAssertEqual(policy.pathObserved(.cellular, isSatisfied: false), .none)
        XCTAssertEqual(policy.evaluationCompleted(.wifi, token: wifi, endpointIsAdmitted: true), .complete(.succeeded))
    }

    func testCancelBeforeOrDuringEvaluationCompletesOnlyOnce() {
        for didBeginEvaluation in [false, true] {
            var policy = DNSPatchInitialDiscoveryPolicy()
            let wifi = didBeginEvaluation ? token(policy.pathObserved(.wifi, isSatisfied: true)) : 0
            XCTAssertEqual(policy.cancel(), .complete(.failed(.cancelled)))
            XCTAssertEqual(policy.cancel(), .none)
            XCTAssertEqual(policy.deadlineDidExpire(), .none)
            XCTAssertEqual(policy.evaluationCompleted(.wifi, token: wifi, endpointIsAdmitted: true), .none)
        }
    }

    func testSuccessCannotBeDeliveredAgainByDeadlineOrCancellation() {
        var policy = DNSPatchInitialDiscoveryPolicy()
        policy.pathObserved(.wifi, isSatisfied: false)
        XCTAssertEqual(policy.pathObserved(.cellular, isSatisfied: false), .complete(.succeeded))
        XCTAssertEqual(policy.deadlineDidExpire(), .none)
        XCTAssertEqual(policy.cancel(), .none)
    }
}
