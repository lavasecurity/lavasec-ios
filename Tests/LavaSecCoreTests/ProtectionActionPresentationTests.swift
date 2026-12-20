import XCTest
import LavaSecKit
import LavaSecPresentation

@MainActor
final class ProtectionActionPresentationTests: XCTestCase {
    func testAcceptedStartImmediatelyLeavesOffAndNeverOverridesObservedOutcomes() {
        for action in [ProtectionActionKind.turnOn, .toggle] {
            var presentation = ProtectionActionPresentation()
            presentation.update(action: action, currentActions: actions(.off), currentStatus: .off)
            XCTAssertEqual(presentation.status(whileObserving: .off), .turningOn)
            for status: ProtectionStatus in [.unavailable, .chainingFailed, .connected(.networkUnavailable),
                .vpnRecovering, .turningOff, .connected(.healthy)] {
                XCTAssertEqual(presentation.status(whileObserving: status), status)
            }
            presentation.update(action: nil, currentActions: actions(.off))
            XCTAssertEqual(presentation.status(whileObserving: .off), .off)
        }
    }

    func testStopAndUnrelatedActionsCannotClaimStarting() {
        for action in ProtectionActionKind.allCases where action != .turnOn && action != .toggle {
            var presentation = ProtectionActionPresentation()
            presentation.update(action: action, currentActions: actions(.off), currentStatus: .off)
            XCTAssertEqual(presentation.status(whileObserving: .off), .off)
        }
        var stop = ProtectionActionPresentation()
        stop.update(action: .toggle, currentActions: actions(.connected(.healthy)), currentStatus: .connected(.healthy))
        XCTAssertEqual(stop.status(whileObserving: .off), .off)
    }

    func testDisconnectAfterIOSBeginsStartupCannotRevivePreparation() {
        var presentation = ProtectionActionPresentation()
        presentation.update(action: .turnOn, currentActions: actions(.off), currentStatus: .off)
        presentation.observe(lifecycle: .disconnected)
        XCTAssertEqual(presentation.status(whileObserving: .off), .turningOn)
        presentation.observe(lifecycle: .connecting)
        presentation.observe(lifecycle: .disconnected)
        XCTAssertEqual(presentation.status(whileObserving: .off), .off)
        XCTAssertEqual(presentation.pendingActions, actions(.off), "failure cannot rename the accepted operation")
    }

    func testAcceptedControlsHoldThroughHealthChangesUntilMatchingRelease() {
        let transitions: [(ProtectionStatus, ProtectionStatus)] = [
            (.off, .connected(.healthy)), (.connected(.healthy), .off),
            (.paused(Date()), .connected(.healthy)), (.vpnRecovering, .connected(.healthy)),
            (.connected(.healthy), .vpnRecovering)
        ]
        for (start, end) in transitions {
            let harness = ActionPresentationHarness(currentActions: actions(start))
            XCTAssertTrue(harness.gate.claim(.toggle))
            harness.currentActions = actions(end)
            XCTAssertEqual(harness.displayed, actions(start))
            XCTAssertFalse(harness.gate.claim(.reconnect))
            harness.gate.release(.reconnect)
            XCTAssertEqual(harness.displayed, actions(start))
            harness.gate.release(.toggle)
            XCTAssertNil(harness.presentation.pendingActions)
            XCTAssertEqual(harness.displayed, actions(end))
        }
    }

    func testFailureReleaseClearsLabelAndNextAttemptCapturesFreshTitle() {
        enum Failure: Error { case refused }
        let harness = ActionPresentationHarness(currentActions: actions(.off))
        do {
            XCTAssertTrue(harness.gate.claim(.turnOn))
            defer { harness.gate.release(.turnOn) }
            harness.currentActions = actions(.vpnRecovering)
            XCTAssertEqual(harness.presentation.pendingActions, actions(.off))
            throw Failure.refused
        } catch {
            XCTAssertNil(harness.presentation.pendingActions)
        }
        XCTAssertTrue(harness.gate.claim(.reconnect))
        XCTAssertEqual(harness.presentation.pendingActions, actions(.vpnRecovering))
        harness.gate.release(.reconnect)
        XCTAssertNil(harness.presentation.pendingActions)
    }

    func testCancelledOperationReleasesPresentationWithItsGate() async {
        let harness = ActionPresentationHarness(currentActions: actions(.off))
        let operation = Task { @MainActor in
            await harness.gate.run(.turnOn) {
                XCTAssertTrue(Task.isCancelled)
                harness.currentActions = actions(.connected(.healthy))
                XCTAssertEqual(harness.presentation.pendingActions, actions(.off))
            }
        }
        operation.cancel()
        let started = await operation.value
        XCTAssertTrue(started)
        XCTAssertNil(harness.presentation.pendingActions)
        XCTAssertFalse(harness.gate.isActionInFlight)
    }
}

private func actions(_ status: ProtectionStatus) -> GuardStatusPresentation.Actions {
    GuardStatusPresentation(status: status).actions
}

@MainActor
private final class ActionPresentationHarness {
    var currentActions: GuardStatusPresentation.Actions
    var presentation = ProtectionActionPresentation()
    var displayed: GuardStatusPresentation.Actions { presentation.pendingActions ?? currentActions }
    lazy var gate = ProtectionActionOrchestrator { [weak self] action in
        guard let self else { return }
        self.presentation.update(action: action, currentActions: self.currentActions)
    }

    init(currentActions: GuardStatusPresentation.Actions) {
        self.currentActions = currentActions
    }
}
