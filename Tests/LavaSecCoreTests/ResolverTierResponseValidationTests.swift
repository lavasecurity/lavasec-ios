import Foundation
import XCTest
import LavaSecKit
@testable import LavaSecDNS

final class ResolverTierResponseValidationTests: XCTestCase {
    private typealias Wire = DNSFallbackResponseTestSupport

    private func evidence(
        _ fixture: (query: Data, response: Data), validatesQuery: Bool = true
    ) -> ResolverTierEvidence {
        let result = DNSResolutionResult(response: fixture.response, successfulResolverAddress: "192.0.2.1",
            attempts: [ResolverAttempt(address: "192.0.2.1", outcome: .success, transport: .plainDNS)],
            transport: .plainDNS, udpTruncated: false, tcpFallbackAttempted: false, tcpFallbackSucceeded: false)
        return ResolverTierEvidence(tier: .tierOne, resolverKind: .fixed, egress: .physical,
            result: result, matchingQuery: validatesQuery ? fixture.query : nil,
            originatingLifecycle: 1, originatingLatchEpoch: nil)
    }

    func testTypedInvalidAddressAndContradictoryNXDOMAINCannotEarnServiceCredit() {
        for fixture in [
            Wire.fixture(answers: [("deltawifi.com", 1, Data([1, 2, 3]))]),
            Wire.fixture(rcode: 3, answers: [("deltawifi.com", 1, Data([1, 2, 3, 4]))]),
        ] {
            let strict = evidence(fixture)
            XCTAssertEqual(strict.outcome, .answered)
            XCTAssertTrue(strict.isResolverRejection)
            XCTAssertEqual(strict.attemptCount, 1)
            XCTAssertEqual(evidence(fixture, validatesQuery: false).outcome, .served,
                           "omitted matchingQuery preserves the existing sealed-reply entry point")
        }
    }

    func testPolicyAndDNSSECRepliesProveLivenessWithoutServiceCredit() {
        for code: UInt16 in [6, 15, 25, 27, 28, 35] {
            let strict = evidence(Wire.fixture(errors: [code]))
            XCTAssertEqual(strict.outcome, .answered)
            XCTAssertTrue(strict.isResolverRejection)
        }
    }

    func testMatchingValidNegativesAndRequestedAddressesKeepTheirOwnServiceCredit() {
        for fixture in [
            Wire.fixture(), Wire.fixture(rcode: 3), Wire.fixture(type: 28), Wire.fixture(type: 65),
            Wire.fixture(host: "wifi.delta.com", answers: [("wifi.delta.com", 5, Wire.name("deltawifi.com"))]),
            Wire.fixture(answers: [("deltawifi.com", 1, Data([10, 0, 0, 1]))]),
        ] {
            let strict = evidence(fixture)
            XCTAssertEqual(strict.outcome, .served)
            XCTAssertFalse(strict.isResolverRejection)
        }
    }

    func testMismatchedIdentityAndTruncationRemainNonservingReplies() {
        var mismatch = Wire.fixture()
        mismatch.response[0] ^= 1
        XCTAssertEqual(evidence(mismatch).outcome, .answered)
        XCTAssertTrue(evidence(mismatch).isResolverRejection)
        var truncated = Wire.fixture()
        truncated.response[2] |= 2
        XCTAssertEqual(evidence(truncated).outcome, .answered)
        XCTAssertFalse(evidence(truncated).isResolverRejection)
    }

    func testReplyFactsBelongToRawLegAndSurviveLateReplyTransformers() {
        let fixture = Wire.fixture(answers: [("deltawifi.com", 1, Data([10, 0, 0, 1]))])
        let raw = evidence(fixture)
        for value in [raw, raw.recordingReply(observationSequence: 5), raw.recordingClientDeadlineExpired()] {
            XCTAssertEqual(value.responseCode, 0)
            XCTAssertTrue(value.terminalAddressPresent)
            XCTAssertEqual(value.responseKind, .positive)
            XCTAssertTrue(value.executionAttempted)
        }
        let negative = evidence(Wire.fixture(rcode: 3))
        XCTAssertEqual(negative.responseCode, 3)
        XCTAssertFalse(negative.terminalAddressPresent)
        XCTAssertEqual(negative.responseKind, .negative)
        let legacy = evidence(fixture, validatesQuery: false)
        XCTAssertEqual(legacy.responseCode, 0)
        XCTAssertFalse(legacy.terminalAddressPresent)
        XCTAssertNil(legacy.responseKind)
    }

    func testUnsentLocalRefusalReasonsRemainDistinctWithoutCreatingPeerFailure() {
        for reason: ResolverAttemptOutcome in [.socketUnavailable, .resolverCapacityUnavailable] {
            let result = DNSResolutionResult(response: nil, successfulResolverAddress: nil,
                attempts: [ResolverAttempt(address: "192.0.2.1", outcome: reason, transport: .plainDNS)],
                transport: .plainDNS, udpTruncated: false, tcpFallbackAttempted: false, tcpFallbackSucceeded: false)
            let raw = ResolverTierEvidence(tier: .tierOne, resolverKind: .fixed, egress: .physical,
                result: result, matchingQuery: Wire.fixture().query,
                originatingLifecycle: 1, originatingLatchEpoch: nil)
            for value in [raw, raw.recordingReply(observationSequence: 5), raw.recordingClientDeadlineExpired()] {
                XCTAssertEqual(value.outcome, .notAttempted)
                XCTAssertNil(value.failureReason)
                XCTAssertEqual(value.localRefusalReason, reason)
                XCTAssertEqual(value.attemptCount, 0)
                XCTAssertTrue(value.executionAttempted)
            }
        }
        XCTAssertNil(evidence(Wire.fixture()).localRefusalReason)
    }

    func testNoEndpointEvaluationRemainsDifferentFromAnUnsentExecution() {
        let result = DNSResolutionResult(response: nil, successfulResolverAddress: nil,
            attempts: [], transport: .plainDNS, udpTruncated: false,
            tcpFallbackAttempted: false, tcpFallbackSucceeded: false)
        let raw = ResolverTierEvidence(tier: .tierOne, resolverKind: .fixed, egress: .physical,
            result: result, originatingLifecycle: 1, originatingLatchEpoch: nil)
        XCTAssertFalse(raw.executionAttempted)
        XCTAssertNil(raw.localRefusalReason)
        XCTAssertEqual(raw.outcome, .notAttempted)
    }
}
