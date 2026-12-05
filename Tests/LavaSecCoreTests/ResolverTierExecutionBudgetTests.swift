import Foundation
import XCTest
import LavaSecKit
@testable import LavaSecDNS

final class ResolverTierExecutionBudgetTests: XCTestCase {
    func testEachTierSharesTheWholeDeadlineAndReentryCannotRefreshItsBudget() {
        let whole = DNSResolutionLifetime(deadline: MonotonicDeadline(after: 12)) { true }
        let budget = ResolverTierExecutionBudget(lifetime: whole)
        budget.begin(.tierZero)
        let zero = budget.currentLifetime
        budget.begin(.tierOne)
        let one = budget.currentLifetime
        budget.begin(.tierZero)
        XCTAssertEqual(budget.currentLifetime.deadline, zero.deadline)
        XCTAssertLessThanOrEqual(zero.deadline.remainingSeconds(), 2)
        XCTAssertLessThanOrEqual(one.deadline.remainingSeconds(), 2)
        XCTAssertLessThanOrEqual(one.deadline.instant, whole.deadline.instant)
    }

    func testTierCannotExtendAnAlmostSpentWholeLookup() {
        let whole = DNSResolutionLifetime(deadline: MonotonicDeadline(after: 0.05)) { true }
        let budget = ResolverTierExecutionBudget(lifetime: whole)
        budget.begin(.tierTwo)
        XCTAssertEqual(budget.currentLifetime.deadline, whole.deadline)
    }

    func testUnsentTierExpiryCanAdvanceWithoutClaimingThePacketWasSent() {
        let whole = DNSResolutionLifetime(deadline: MonotonicDeadline(after: 12)) { true }
        let budget = ResolverTierExecutionBudget(lifetime: whole, tierSeconds: 0.005)
        budget.begin(.tierZero)
        let tier = budget.currentLifetime
        Thread.sleep(forTimeInterval: 0.01)
        let result = budget.normalizing(
            DNSTransportResponse(response: nil, outcome: .expiredBeforeSend),
            tierLifetime: tier, latchIsCurrent: true)
        XCTAssertEqual(result.outcome, .tierBudgetExpiredBeforeSend)
        XCTAssertFalse(result.outcome.isTransportFailureEvidence)
        budget.begin(.tierOne)
        XCTAssertTrue(budget.currentLifetime.isAdmitted)
        XCTAssertTrue(whole.isAdmitted)
    }

    func testReplacedLatchAndExpiredWholeLookupRemainTerminal() {
        let whole = DNSResolutionLifetime(deadline: MonotonicDeadline(after: 0)) { true }
        let budget = ResolverTierExecutionBudget(lifetime: whole)
        budget.begin(.tierOne)
        let tier = budget.currentLifetime
        for outcome: DNSTransportOutcome in [.expiredBeforeSend, .refusedAfterLatchReplaced] {
            XCTAssertEqual(budget.normalizing(DNSTransportResponse(response: nil, outcome: outcome),
                tierLifetime: tier, latchIsCurrent: true).outcome, outcome)
        }
        let live = DNSResolutionLifetime(deadline: MonotonicDeadline(after: 12)) { true }
        let liveBudget = ResolverTierExecutionBudget(lifetime: live, tierSeconds: 0.001)
        liveBudget.begin(.tierZero)
        let capped = liveBudget.currentLifetime
        Thread.sleep(forTimeInterval: 0.005)
        XCTAssertEqual(liveBudget.normalizing(DNSTransportResponse(response: nil,
            outcome: .refusedAfterLatchReplaced), tierLifetime: capped,
            latchIsCurrent: false).outcome, .refusedAfterLatchReplaced)
    }
    func testUnsentResultNormalizationPreservesMetadataAndNeutralEvidence() {
        let whole = DNSResolutionLifetime(deadline: MonotonicDeadline(after: 12)) { true }
        let tier = DNSResolutionLifetime(deadline: MonotonicDeadline(after: 0)) { true }
        let budget = ResolverTierExecutionBudget(lifetime: whole)
        let attempt = ResolverAttempt(address: "192.0.2.1", outcome: .expiredBeforeSend,
            transport: .dnsOverHTTPS, usedTCP: true, negotiatedDoHProtocol: "h2",
            pathEpoch: 4, actualEgress: .physical, sendSequence: nil, replySequence: nil)
        let original = DNSResolutionResult(response: nil, successfulResolverAddress: nil,
            attempts: [attempt], transport: .dnsOverHTTPS, udpTruncated: false,
            tcpFallbackAttempted: false, tcpFallbackSucceeded: false)
        let result = budget.normalizing(original, tierLifetime: tier)
        let normalized = result.attempts[0]
        XCTAssertEqual(normalized.outcome, .tierBudgetExpiredBeforeSend)
        XCTAssertEqual(normalized.address, attempt.address)
        XCTAssertEqual(normalized.negotiatedDoHProtocol, "h2")
        XCTAssertEqual(normalized.pathEpoch, 4)
        XCTAssertEqual(normalized.actualEgress, .physical)
        XCTAssertTrue(normalized.usedTCP)
        XCTAssertTrue(normalized.outcome.isDeliberateRefusal)
        XCTAssertFalse(normalized.outcome.endsTheResolutionLadder)
        XCTAssertFalse(normalized.outcome.reachedTheWire)
        let evidence = ResolverTierEvidence(tier: .tierOne, resolverKind: .fixed, egress: .physical,
            result: result, originatingLifecycle: 1, originatingLatchEpoch: nil)
        XCTAssertEqual(evidence.outcome, .notAttempted)
        XCTAssertEqual(evidence.attemptCount, 0)
        XCTAssertNil(evidence.failureReason)
    }

    func testSynchronousNormalizationCannotReclassifyAStaleOrWholeExpiredLookup() {
        let expired = DNSResolutionLifetime(deadline: MonotonicDeadline(after: 0)) { true }
        let stale = DNSResolutionLifetime(deadline: MonotonicDeadline(after: 12)) { false }
        let tier = DNSResolutionLifetime(deadline: MonotonicDeadline(after: 0)) { true }
        for whole in [expired, stale] {
            let budget = ResolverTierExecutionBudget(lifetime: whole)
            let original = DNSResolutionResult(response: nil, successfulResolverAddress: nil,
                attempts: [.init(address: "192.0.2.1", outcome: .refusedAfterLifecycleEnded)],
                transport: .plainDNS, udpTruncated: false,
                tcpFallbackAttempted: false, tcpFallbackSucceeded: false)
            XCTAssertEqual(budget.normalizing(original, tierLifetime: tier).attempts[0].outcome,
                           .refusedAfterLifecycleEnded)
        }
    }

    func testCompletedWireTimeoutAndTrueLatchRefusalAreNeverRelabeledAsUnsent() {
        let whole = DNSResolutionLifetime(deadline: MonotonicDeadline(after: 12)) { true }
        let expiredTier = DNSResolutionLifetime(deadline: MonotonicDeadline(after: 0)) { true }
        let budget = ResolverTierExecutionBudget(lifetime: whole)
        for outcome: ResolverAttemptOutcome in [.timeout, .refusedAfterLatchReplaced] {
            let original = DNSResolutionResult(response: nil, successfulResolverAddress: nil,
                attempts: [.init(address: "192.0.2.1", outcome: outcome)],
                transport: .plainDNS, udpTruncated: false,
                tcpFallbackAttempted: false, tcpFallbackSucceeded: false)
            XCTAssertEqual(budget.normalizing(original, tierLifetime: expiredTier).attempts[0].outcome, outcome)
        }
    }

}
