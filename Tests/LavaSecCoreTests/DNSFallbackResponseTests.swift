import Foundation
import XCTest
@testable import LavaSecDNS

/// Wire builders shared only by the focused tier-response tests; expected outcomes do not use production parsers.
enum DNSFallbackResponseTestSupport {
    typealias Record = (String, UInt16, Data)

    static func name(_ value: String) -> Data {
        var result = Data()
        for label in value.split(separator: ".") {
            result.append(UInt8(label.utf8.count))
            result.append(contentsOf: label.utf8)
        }
        result.append(0)
        return result
    }

    static func uint16(_ value: Int) -> Data { Data([UInt8((value >> 8) & 255), UInt8(value & 255)]) }

    static func fixture(
        host: String = "deltawifi.com", type: UInt16 = 1, rcode: Int = 0,
        answers: [Record] = [], additional: [Record] = [], errors: [UInt16] = []
    ) -> (query: Data, response: Data) {
        let query = DNSResolverSmokeProbe.query(transactionID: 0x1234, domain: host, recordType: type)
        var response = Data([0x12, 0x34, 0x81, UInt8(0x80 | (rcode & 15)), 0, 1])
        response += uint16(answers.count) + uint16(0) + uint16(additional.count + (errors.isEmpty ? 0 : 1))
        response += query.dropFirst(12)
        for (owner, recordType, rdata) in answers + additional {
            response += name(owner) + uint16(Int(recordType)) + uint16(1)
            response += Data([0, 0, 0, 60]) + uint16(rdata.count) + rdata
        }
        if !errors.isEmpty {
            var options = Data()
            for error in errors { options += uint16(15) + uint16(2) + uint16(Int(error)) }
            response += Data([0]) + uint16(41) + uint16(1232)
            response += Data([UInt8(rcode >> 4), 0, 0, 0]) + uint16(options.count) + options
        }
        return (query, response)
    }
}

final class DNSFallbackResponseTests: XCTestCase {
    private typealias Wire = DNSFallbackResponseTestSupport

    func testPublicDeltaRepliesRemainValidNegativesWithNoTerminalAddress() throws {
        XCTAssertEqual(DNSFallbackPublicFixtures.entries.count, 8)
        for fixture in DNSFallbackPublicFixtures.entries {
            let verdict = DNSFallbackResponse.classify(fixture.response, matching: fixture.query)
            XCTAssertEqual(verdict.kind, .negative, fixture.label)
            XCTAssertEqual(verdict.fullRCode, 0, fixture.label)
            XCTAssertEqual(verdict.terminalAddressCount, 0, fixture.label)
            XCTAssertEqual(verdict.aliases, fixture.host == "wifi.delta.com" ? ["deltawifi.com"] : [], fixture.label)
            XCTAssertTrue(DNSResolverSmokeProbe.indicatesServedAnswer(fixture.response), fixture.label)
        }
    }

    func testPolicyAndValidationEvidenceOverridesOperationalHints() {
        for error: UInt16 in [1, 2, 4, 5, 6, 7, 8, 9, 10, 11, 12, 15, 16, 17, 18, 24] {
            for rcode in [0, 2, 3, 5] {
                let fixture = Wire.fixture(rcode: rcode, errors: [23, error, 22])
                let verdict = DNSFallbackResponse.classify(fixture.response, matching: fixture.query)
                XCTAssertEqual(verdict.kind, .prohibited, "EDE \(error), RCODE \(rcode)")
                XCTAssertEqual(verdict.fullRCode, UInt16(rcode))
            }
        }
    }

    func testOnlyExplicitTransientErrorsAuthorizeOperationalClassification() {
        for error: UInt16 in [14, 22, 23] {
            let fixture = Wire.fixture(rcode: 2, errors: [error])
            XCTAssertEqual(DNSFallbackResponse.classify(fixture.response, matching: fixture.query).kind, .transientFailure)
        }
        for rcode in [1, 2, 5, 16, 19] {
            for errors: [UInt16] in [[], [0], [13], [25_000]] {
                // Use an OPT even for an extended RCODE with no EDE information code.
                var fixture = Wire.fixture(rcode: rcode, errors: errors.isEmpty && rcode > 15 ? [0] : errors)
                if rcode > 15, errors.isEmpty { fixture.response[3] = 0x80 | UInt8(rcode & 15) }
                let verdict = DNSFallbackResponse.classify(fixture.response, matching: fixture.query)
                XCTAssertEqual(verdict.kind, .ambiguousFailure)
                XCTAssertEqual(verdict.fullRCode, UInt16(rcode))
            }
        }
    }

    func testNegativeRepliesDoNotBecomeFailuresBecauseTheyCarryAnOperationalHint() {
        for rcode in [0, 3] {
            let fixture = Wire.fixture(rcode: rcode, errors: [22, 23])
            XCTAssertEqual(DNSFallbackResponse.classify(fixture.response, matching: fixture.query).kind, .negative)
        }
    }

    func testOnlyTerminalRequestedFamilyInAnswerSectionCompletesAnAddressLookup() {
        let alias = Wire.name("deltawifi.com")
        let address = Data([100, 64, 0, 1])
        let fixture = Wire.fixture(host: "wifi.delta.com", answers: [
            ("wifi.delta.com", 5, alias), ("deltawifi.com", 1, address),
        ])
        let verdict = DNSFallbackResponse.classify(fixture.response, matching: fixture.query)
        XCTAssertEqual(verdict.kind, .positive)
        XCTAssertEqual(verdict.terminalAddressCount, 1)
        // CGNAT and private addresses are valid local portal answers, not parsing failures.
        for address in [Data([10, 0, 0, 1]), Data([192, 168, 1, 1]), Data([100, 100, 100, 100])] {
            let local = Wire.fixture(answers: [("deltawifi.com", 1, address)])
            XCTAssertEqual(DNSFallbackResponse.classify(local.response, matching: local.query).kind, .positive)
        }
        for value in [
            Wire.fixture(answers: [("unrelated.example", 1, address)]),
            Wire.fixture(additional: [("deltawifi.com", 1, address)]),
            Wire.fixture(type: 28, answers: [("deltawifi.com", 1, address)]),
            Wire.fixture(host: "wifi.delta.com", answers: [("wifi.delta.com", 5, alias)]),
        ] {
            let classified = DNSFallbackResponse.classify(value.response, matching: value.query)
            XCTAssertEqual(classified.kind, .negative)
            XCTAssertEqual(classified.terminalAddressCount, 0)
        }
    }

    func testMalformedAliasAddressAndEDNSOptionsAreNeverUsableNegatives() {
        let malformed: [(Data, Data)] = [
            pair(Wire.fixture(answers: [("deltawifi.com", 1, Data([1, 2, 3]))])),
            pair(Wire.fixture(answers: [("deltawifi.com", 28, Data(repeating: 1, count: 15))])),
            pair(Wire.fixture(answers: [("deltawifi.com", 5, Data([4, 65]))])),
            pair(Wire.fixture(answers: [("deltawifi.com", 5, Wire.name("deltawifi.com"))])),
            pair(Wire.fixture(answers: [("deltawifi.com", 5, Wire.name("wifi.delta.com")),
                                      ("deltawifi.com", 1, Data([1, 2, 3, 4]))])),
        ]
        for (query, response) in malformed {
            XCTAssertEqual(DNSFallbackResponse.classify(response, matching: query).kind, .malformed)
        }
        var badEDE = Wire.fixture(rcode: 2, errors: [23])
        badEDE.response[badEDE.response.count - 3] = 1 // Option length 1 contradicts its two-byte code.
        XCTAssertEqual(DNSFallbackResponse.classify(badEDE.response, matching: badEDE.query).kind, .malformed)
        let fixture = Wire.fixture()
        XCTAssertEqual(DNSFallbackResponse.classify(fixture.response + Data([0]), matching: fixture.query).kind, .malformed)
    }

    func testPolicyEvidenceSurvivesMalformedReachableAlias() {
        let fixture = Wire.fixture(rcode: 2, answers: [("deltawifi.com", 5, Data([4, 65]))], errors: [23, 15])
        XCTAssertEqual(DNSFallbackResponse.classify(fixture.response, matching: fixture.query).kind, .prohibited)
    }

    func testDiagnosticEDEBudgetCannotHideLaterPolicyEvidence() {
        let fixture = Wire.fixture(rcode: 2, errors: Array(UInt16(100)...UInt16(150)) + [23, 15])
        let verdict = DNSFallbackResponse.classify(fixture.response, matching: fixture.query)
        XCTAssertEqual(verdict.kind, .prohibited)
        XCTAssertEqual(verdict.extendedErrors.count, 32)
    }

    func testCurrentIANAValidationAndPolicyErrorsRemainTerminalWithOperationalHints() {
        // IANA DNS Parameters, Extended DNS Error Codes, checked 2026-11-01:
        // 25 Signature Expired before Valid; 27 Unsupported NSEC3 Iterations Value;
        // 28 Unable to conform to policy; 35 Blocked by Upstream DNS Server.
        // https://www.iana.org/assignments/dns-parameters/#extended-dns-error-codes
        for error: UInt16 in [25, 27, 28, 35] {
            for rcode in [0, 2, 3, 5] {
                let fixture = Wire.fixture(rcode: rcode, errors: [23, error])
                XCTAssertEqual(DNSFallbackResponse.classify(fixture.response, matching: fixture.query).kind,
                               .prohibited, "EDE \(error), RCODE \(rcode)")
            }
        }
    }

    func testIdentityMismatchAndTruncationAreDistinctFromMatchedMalformedReply() {
        let fixture = Wire.fixture()
        var wrongID = fixture.response
        wrongID[0] ^= 1
        var wrongQuestion = fixture.response
        wrongQuestion[13] = UInt8(ascii: "x")
        for response in [wrongID, wrongQuestion] {
            XCTAssertEqual(DNSFallbackResponse.classify(response, matching: fixture.query).kind, .mismatched)
        }
        var truncated = fixture.response
        truncated[2] |= 2
        truncated[7] = 1 // A partial RR after the complete question is a normal TC shape.
        XCTAssertEqual(DNSFallbackResponse.classify(truncated, matching: fixture.query).kind, .truncated)
        truncated[0] ^= 1
        XCTAssertEqual(DNSFallbackResponse.classify(truncated, matching: fixture.query).kind, .mismatched)
    }

    func testNonzeroDataSlicesAreSafeAndPreserveVerdict() {
        let fixture = Wire.fixture()
        let query = (Data([99]) + fixture.query).dropFirst()
        let response = (Data([99]) + fixture.response).dropFirst()
        XCTAssertEqual(DNSFallbackResponse.classify(response, matching: query).kind, .negative)
    }

    private func pair(_ fixture: (query: Data, response: Data)) -> (Data, Data) { (fixture.query, fixture.response) }
}
