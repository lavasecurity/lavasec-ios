import Foundation
import LavaSecDNS
import LavaSecKit
import XCTest

final class DNSClientReplyTests: XCTestCase {
    private typealias Wire = DNSFallbackResponseTestSupport

    func testLiveAndCachedAnswersUseOnlyValidatedTerminalAddresses() {
        let wire = Wire.fixture(host: "feed.example", answers: [
            ("feed.example", 5, Wire.name("content.example")),
            ("content.example", 1, Data([192, 0, 2, 1]))
        ], additional: [("content.example", 1, Data([192, 0, 2, 2]))])
        let reply = DNSFallbackResponse.classify(wire.response, matching: wire.query)
        let live = DNSClientReply.upstream(reply).evidence(queryType: 1, write: .refused)
        XCTAssertEqual(live, .init(queryType: 1, source: .upstream, rcode: 0, terminalAddresses: 1, write: .refused))
        let cached = DNSClientReply.cache(reply).evidence(queryType: 1, write: .accepted)
        XCTAssertEqual(cached, .init(queryType: 1, source: .cache, rcode: 0, terminalAddresses: 1, write: .accepted))
    }

    func testNegativeErrorExtendedCodeAndSuppressionRemainDistinct() {
        for code in [0, 3, 2, 5, 19] {
            let wire = Wire.fixture(rcode: code, errors: code > 15 ? [0] : [])
            let answer = DNSFallbackResponse.classify(wire.response, matching: wire.query)
            let observed = DNSClientReply.upstream(answer).evidence(queryType: 1, write: .accepted)
            XCTAssertEqual(observed.rcode, UInt16(code))
            XCTAssertEqual(observed.terminalAddresses, code == 0 || code == 3 ? 0 : nil)
        }
        let https = Wire.fixture(type: 65)
        let reply = DNSFallbackResponse.classify(https.response, matching: https.query)
        XCTAssertNil(DNSClientReply.upstream(reply).evidence(queryType: 65, write: .oversized).terminalAddresses)
        XCTAssertEqual(DNSClientReply.suppressedAAAA.evidence(queryType: 28, write: .accepted),
                       .init(queryType: 28, source: .suppressedAAAA, rcode: 0, terminalAddresses: 0, write: .accepted))
        XCTAssertEqual(DNSClientReply.localFailure.evidence(queryType: 1, write: .accepted),
                       .init(queryType: 1, source: .localFailure, rcode: 2, terminalAddresses: nil, write: .accepted))
        XCTAssertEqual(DNSClientReply.block.evidence(queryType: 1, write: .notBuilt),
                       .init(queryType: 1, source: .block, rcode: nil, terminalAddresses: nil, write: .notBuilt))
    }

    func testLateWriteCannotResurrectHistoryClearedInTheSameMillisecond() {
        var store = DiagnosticsStore()
        let cleared = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded())
        store.clearDomainHistory(clearedAt: cleared)
        let reply = DNSClientReply.localFailure.evidence(queryType: 1, write: .accepted)
        for offset in [-1.0, 0.0, 0.0001, 0.001] {
            store.record(domain: "feed.example", decision: .defaultAllow, keepDomainHistory: true,
                         decisionTime: cleared.addingTimeInterval(offset), reply: reply)
        }
        XCTAssertEqual(store.recentEvents.map(\.timestamp), [cleared.addingTimeInterval(0.001)])
        XCTAssertEqual(store.summary.allowedCount, 4)
    }

    func testHistoryConsentAndFailClosedExclusionStillControlAllReplyDetail() throws {
        var store = DiagnosticsStore()
        let reply = DNSClientReply.localFailure.evidence(queryType: 1, write: .refused)
        store.record(domain: "feed.example", decision: .defaultAllow, keepDomainHistory: false, reply: reply)
        store.record(domain: "feed.example", decision: .init(action: .block, reason: .protectionUnavailable),
                     keepDomainHistory: true, reply: reply)
        XCTAssertTrue(store.recentEvents.isEmpty)
        store.record(domain: "feed.example", decision: .defaultAllow, keepDomainHistory: true, reply: reply)
        let data = try JSONEncoder().encode(store)
        let copy = try JSONDecoder().decode(DiagnosticsStore.self, from: data)
        XCTAssertEqual(copy.recentEvents.map(\.reply), [reply])
        store.clearDomainHistory()
        XCTAssertTrue(store.recentEvents.isEmpty)
    }
}
