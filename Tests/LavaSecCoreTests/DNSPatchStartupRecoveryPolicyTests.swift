import XCTest
@testable import LavaSecKit

final class DNSPatchStartupRecoveryPolicyTests: XCTestCase {
    func testExhaustedPreparationWaitsInsteadOfRequestingProviderReplacement() {
        var policy = DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 1, now: 0, record: nil)
        for time in [5.0, 12, 22, 37] { policy.failed(now: time) }
        XCTAssertNotNil(policy.nextAttemptDelay(now: 37), "A preparation budget is not a reason to restart the VPN.")
        XCTAssertNotNil(policy.nextAttemptDelay(now: 100), "A resumed preparation remains recoverable in place.")
    }
    func testReservationSurvivesReplacementAndPathChangesCannotMintAnotherBudget() throws {
        var policy = DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 4, now: 0, record: nil)
        policy.reserveAttempt(now: 0)
        var replacement = DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 4,
            now: 1, record: try JSONDecoder().decode(DNSPatchStartupRecoveryPolicy.Record.self,
                from: JSONEncoder().encode(XCTUnwrap(policy.record))))
        XCTAssertEqual(replacement.nextAttemptDelay(now: 1), 6)
        replacement.pathChanged(now: 1)
        XCTAssertEqual(replacement.nextAttemptDelay(now: 1), 4)
        replacement.reserveAttempt(now: 5)
        replacement.failed(now: 10)
        var sleeping = DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 4,
            now: 600, record: replacement.record)
        XCTAssertTrue(sleeping.isWaitingForPath(now: 600))
        sleeping.reserveAttempt(now: 600)
        XCTAssertEqual(sleeping.nextAttemptDelay(now: 600), 35)
        sleeping.failed(now: 605)
        XCTAssertEqual(sleeping.nextAttemptDelay(now: 605), 30)
        sleeping.pathChanged(now: 606)
        XCTAssertEqual(sleeping.nextAttemptDelay(now: 606), 4)
        XCTAssertTrue(sleeping.isWaitingForPath(now: 606))
    }

    func testLongBlockedTraceNeverRequestsAProviderRestartAndRemainsPaced() throws {
        var policy = DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 4, now: 0, record: nil)
        var now = 0.0
        for attempt in 0..<50 {
            let delay = try XCTUnwrap(policy.nextAttemptDelay(now: now))
            if attempt >= 4 { XCTAssertGreaterThanOrEqual(delay, 30) }
            now += delay
            policy.reserveAttempt(now: now)
            // Simulate a platform replacement during evaluation. It retains the reservation.
            let replacement = DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 4,
                now: now + 1, record: policy.record)
            XCTAssertGreaterThan(try XCTUnwrap(replacement.nextAttemptDelay(now: now + 1)), 0)
            now += 5
            policy.failed(now: now)
        }
        XCTAssertGreaterThan(now, 1_500)
        XCTAssertTrue(policy.isWaitingForPath(now: now))
    }

    func testTransientDiscoveryFailureRetriesWithoutReplacingTheProvider() {
        var policy = DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 4, now: 0, record: nil)
        XCTAssertEqual(policy.nextAttemptDelay(now: 0), 0)
        policy.failed(now: 5)
        XCTAssertEqual(policy.nextAttemptDelay(now: 5), 2)
        XCTAssertEqual(policy.nextAttemptDelay(now: 7), 0)
        policy.failed(now: 12)
        XCTAssertEqual(policy.nextAttemptDelay(now: 12), 5)
    }

    func testAutomaticReplacementRetainsBackoffAndExplicitRetryDoesNot() throws {
        var policy = DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 4, now: 0, record: nil)
        for time in [5.0, 12, 22, 37, 62] { policy.failed(now: time) }
        let data = try JSONEncoder().encode(XCTUnwrap(policy.record))
        let record = try JSONDecoder().decode(DNSPatchStartupRecoveryPolicy.Record.self, from: data)
        let replacement = DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 4, now: 63, record: record)
        XCTAssertEqual(replacement.nextAttemptDelay(now: 63), 29)
        XCTAssertEqual(DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 5, now: 63,
            record: record).nextAttemptDelay(now: 63), 0)
        XCTAssertEqual(DNSPatchStartupRecoveryPolicy(bootSessionID: "new-boot", retryGeneration: 4, now: 0,
            record: record).nextAttemptDelay(now: 0), 0)
        var unknownBoot = DNSPatchStartupRecoveryPolicy(bootSessionID: "", retryGeneration: 4, now: 0, record: nil)
        unknownBoot.failed(now: 5)
        XCTAssertNil(DNSPatchStartupRecoveryPolicy(bootSessionID: "", retryGeneration: 4, now: 6,
            record: unknownBoot.record).record, "An unavailable boot identity cannot admit persisted timestamps.")
    }

    func testBudgetEntersQuietWaitingAndSleepCannotResetIt() {
        var policy = DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 1, now: 0, record: nil)
        for time in [5.0, 12, 22, 37] { policy.failed(now: time) }
        XCTAssertEqual(policy.nextAttemptDelay(now: 37), 30)
        XCTAssertTrue(policy.isWaitingForPath(now: 37))
        XCTAssertEqual(policy.nextAttemptDelay(now: 100), 0)
        XCTAssertTrue(policy.isWaitingForPath(now: 100), "Sleep cannot mint a new active budget.")
        XCTAssertNil(policy.nextAttemptDelay(now: -1), "A backwards clock cannot extend startup.")
    }

    func testCorruptAndFutureRecordsCannotHoldAStartButAnOldIncidentSurvives() throws {
        for fields in ["\"failures\":99,\"failedAt\":5,\"retryAt\":35",
                       "\"failures\":1,\"failedAt\":10,\"retryAt\":35",
                       "\"failures\":1,\"failedAt\":5,\"retryAt\":9999"] {
            let data = Data("{\"bootSessionID\":\"boot\",\"retryGeneration\":1,\(fields)}".utf8)
            let record = try JSONDecoder().decode(DNSPatchStartupRecoveryPolicy.Record.self, from: data)
            XCTAssertNil(DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 1, now: 6, record: record).record)
        }
        var policy = DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 1, now: 0, record: nil)
        policy.failed(now: 5)
        XCTAssertTrue(DNSPatchStartupRecoveryPolicy(bootSessionID: "boot", retryGeneration: 1, now: 306, record: policy.record).isWaitingForPath(now: 306))
    }
}
