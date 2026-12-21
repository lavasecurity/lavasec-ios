import XCTest

@testable import LavaSecKit

final class ChainedSocketReadinessRetryTests: XCTestCase {
    private func decline(_ retry: inout ChainedSocketReadinessRetry, generation: UInt64 = 1, now: TimeInterval,
                         completeAbortedOnly: Bool = false, serial: UInt64? = nil) {
        retry.noteProbeOutcome(permitsRecovery: false, generation: generation, now: now,
            completeAbortedOnly: completeAbortedOnly, probedAtResetSerial: serial ?? retry.resetSerial)
    }

    private func permit(_ retry: inout ChainedSocketReadinessRetry, generation: UInt64 = 1, now: TimeInterval,
                        completeAbortedOnly: Bool = false, serial: UInt64? = nil) {
        retry.noteProbeOutcome(permitsRecovery: true, generation: generation, now: now,
            completeAbortedOnly: completeAbortedOnly, probedAtResetSerial: serial ?? retry.resetSerial)
    }

    func testNothingIsHeldOrDueBeforeADecline() {
        let retry = ChainedSocketReadinessRetry()
        XCTAssertFalse(retry.holds(generation: 1, now: 0))
        XCTAssertNil(retry.dueRetryIsCompleteAbortedOnly(generation: 1, now: 1_000),
            "The heartbeat must not retry a recovery nothing deferred.")
    }

    func testADeclineHoldsOtherTriggersUntilItIsDue() {
        var retry = ChainedSocketReadinessRetry()
        decline(&retry, generation: 7, now: 100)
        XCTAssertTrue(retry.holds(generation: 7, now: 159.9))
        XCTAssertNil(retry.dueRetryIsCompleteAbortedOnly(generation: 7, now: 159.9))
        XCTAssertFalse(retry.holds(generation: 7, now: 160))
        XCTAssertEqual(retry.dueRetryIsCompleteAbortedOnly(generation: 7, now: 160), false)
        XCTAssertEqual(retry.dueRetryIsCompleteAbortedOnly(generation: 7, now: 900), false,
            "The ask stays owed until a probe answers it.")
        XCTAssertNil(retry.dueRetryIsCompleteAbortedOnly(generation: 8, now: 900), "Another lifecycle owes nothing.")
    }

    func testDeclinesBackOffFromOneToFiveMinutes() {
        var retry = ChainedSocketReadinessRetry()
        var now: TimeInterval = 0
        var delays: [TimeInterval] = []
        for _ in 0..<6 {
            decline(&retry, now: now)
            var delay: TimeInterval = 0
            while retry.holds(generation: 1, now: now + delay) { delay += 60 }
            delays.append(delay)
            now += delay
        }
        XCTAssertEqual(delays, [60, 120, 240, 300, 300, 300])

        // A ready probe ends the run; the next decline waits one minute again.
        permit(&retry, now: now)
        XCTAssertNil(retry.dueRetryIsCompleteAbortedOnly(generation: 1, now: now))
        decline(&retry, now: now)
        XCTAssertFalse(retry.holds(generation: 1, now: now + 60))
    }

    func testADeferredAskIsOwedUntilAProbeAnswersIt() {
        var retry = ChainedSocketReadinessRetry()
        decline(&retry, now: 0, completeAbortedOnly: true)
        XCTAssertEqual(retry.dueRetryIsCompleteAbortedOnly(generation: 1, now: 60), true,
            "A declined complete-only ask must not come back as a full recovery.")

        // A full recovery refused by the backoff widens what is owed, and stays wide.
        retry.noteDeferredAsk(generation: 1, completeAbortedOnly: false)
        retry.noteDeferredAsk(generation: 1, completeAbortedOnly: true)
        decline(&retry, now: 60, completeAbortedOnly: true)
        XCTAssertEqual(retry.dueRetryIsCompleteAbortedOnly(generation: 1, now: 180), false)

        // A probe that could not run counts as an answer, so the heartbeat stops asking.
        permit(&retry, now: 180, completeAbortedOnly: false)
        XCTAssertNil(retry.dueRetryIsCompleteAbortedOnly(generation: 1, now: 10_000))
    }

    func testAReadyProbeStillOwesAWiderAskThatWaitedBehindIt() {
        // A complete-only probe is running when a full recovery is coalesced behind it. The
        // probe readies, and its task declines a standing surrender. The full ask is still owed.
        var retry = ChainedSocketReadinessRetry()
        retry.noteDeferredAsk(generation: 1, completeAbortedOnly: false)
        permit(&retry, now: 2, completeAbortedOnly: true)
        XCTAssertEqual(retry.dueRetryIsCompleteAbortedOnly(generation: 1, now: 2), false)
        XCTAssertFalse(retry.holds(generation: 1, now: 2))

        // The heartbeat's full ask runs its own probe, which answers it.
        permit(&retry, now: 7, completeAbortedOnly: false)
        XCTAssertNil(retry.dueRetryIsCompleteAbortedOnly(generation: 1, now: 7))

        // A coalesced complete-only ask is covered by a full one.
        retry.noteDeferredAsk(generation: 1, completeAbortedOnly: true)
        permit(&retry, now: 9, completeAbortedOnly: false)
        XCTAssertNil(retry.dueRetryIsCompleteAbortedOnly(generation: 1, now: 9))
    }

    func testAnOutcomeFromBeforeARouteChangeIsReaskedAtOnce() {
        // A cellular probe is still waiting when the phone joins Wi-Fi. Offers for Wi-Fi are
        // coalesced behind it. Whatever it finds describes cellular.
        for permits in [false, true] {
            var retry = ChainedSocketReadinessRetry()
            let probedAt = retry.resetSerial
            retry.reset()
            retry.noteDeferredAsk(generation: 1, completeAbortedOnly: false)
            retry.noteProbeOutcome(permitsRecovery: permits, generation: 1, now: 3,
                completeAbortedOnly: true, probedAtResetSerial: probedAt)
            XCTAssertFalse(retry.holds(generation: 1, now: 3), "Wi-Fi has not been probed, so nothing holds it.")
            XCTAssertEqual(retry.dueRetryIsCompleteAbortedOnly(generation: 1, now: 3), false,
                "The coalesced full recovery survives the first outcome of the lifecycle.")

            // The re-ask probes Wi-Fi and is declined there: the first backoff, not the second.
            decline(&retry, now: 5)
            XCTAssertTrue(retry.holds(generation: 1, now: 64.9))
            XCTAssertFalse(retry.holds(generation: 1, now: 65))
        }
    }

    func testARouteChangeOrANewLifecycleStartsOver() {
        var retry = ChainedSocketReadinessRetry()
        decline(&retry, now: 0)
        decline(&retry, now: 60)
        XCTAssertTrue(retry.holds(generation: 1, now: 170))

        XCTAssertFalse(retry.holds(generation: 2, now: 170), "Another lifecycle is not held by this one's decline.")
        decline(&retry, generation: 2, now: 170)
        XCTAssertFalse(retry.holds(generation: 2, now: 230), "A new lifecycle's first decline waits one minute.")

        let serial = retry.resetSerial
        retry.reset()
        XCTAssertEqual(retry.resetSerial, serial + 1)
        XCTAssertFalse(retry.holds(generation: 2, now: 171))
        XCTAssertNil(retry.dueRetryIsCompleteAbortedOnly(generation: 2, now: 10_000),
            "The path callback that reported the change makes the new route's ask.")
    }
}
