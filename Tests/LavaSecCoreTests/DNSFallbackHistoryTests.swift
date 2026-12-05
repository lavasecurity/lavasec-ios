import XCTest
@testable import LavaSecKit
@testable import LavaSecAppServices

final class DNSFallbackHistoryTests: XCTestCase {
    func testTwentyFourHoursAndEightIncidentsSurviveDebugRingEviction() throws {
        let now = Date()
        var diagnostics = DiagnosticsStore(maxEvents: 1, startedAt: now)
        for offset in stride(from: 30, through: 0, by: -1) {
            let time = now.addingTimeInterval(-Double(offset) * 3_600)
            diagnostics.recordDNSFallback(incident(at: time), now: time)
        }
        for index in 0..<1_000 {
            diagnostics.record(domain: "ring-\(index).example", decision: .defaultAllow,
                               keepFilteringCounts: false, keepDomainHistory: true)
        }
        XCTAssertEqual(diagnostics.recentEvents.count, 1)
        XCTAssertEqual(diagnostics.recentEvents.first?.domain, "ring-999.example")
        XCTAssertEqual(diagnostics.dnsFallbackHistory.hours.count, 24)
        XCTAssertEqual(diagnostics.dnsFallbackHistory.hours.reduce(0) { $0 + $1.decisions }, 24)
        XCTAssertEqual(diagnostics.dnsFallbackHistory.incidents.count, 8)
        let restored = try JSONDecoder().decode(DiagnosticsStore.self, from: JSONEncoder().encode(diagnostics))
        XCTAssertEqual(restored.dnsFallbackHistory, diagnostics.dnsFallbackHistory)
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(restored.dnsFallbackHistory).count,
                                 DNSFallbackHistory.maximumEncodedBytes)
    }

    func testPrivacyConsentDoesNotSuppressNumericFactsAndDomainClearDoesNotEraseThem() throws {
        let now = Date()
        var store = DiagnosticsStore()
        store.record(domain: "sensitive.example", decision: .defaultAllow,
                     keepFilteringCounts: false, keepDomainHistory: false)
        store.recordDNSFallback(incident(at: now), now: now)
        store.clearDomainHistory()
        store.clearFilteringCounts()
        XCTAssertEqual(store.dnsFallbackHistory.incidents.count, 1)
        let text = String(decoding: try JSONEncoder().encode(store.dnsFallbackHistory), as: UTF8.self)
        XCTAssertFalse(text.contains("sensitive.example"))
        XCTAssertFalse(text.contains("100.100.100.100"))
        XCTAssertTrue(text.contains("noUsableEndpoint"))
        store.clearDNSFallbackHistory()
        XCTAssertEqual(store.dnsFallbackHistory, DNSFallbackHistory())
    }

    func testOldStoreDefaultsToEmptyHistoryAndUnknownReasonsAreBounded() throws {
        let old = try JSONDecoder().decode(DiagnosticsStore.self, from: Data("{}".utf8))
        XCTAssertEqual(old.dnsFallbackHistory, DNSFallbackHistory())
        let data = try JSONEncoder().encode(incident(at: Date()))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["reason"] = "sensitive.example"
        object["resultClass"] = "100.100.100.100"
        object["elapsedMilliseconds"] = Int.max
        object["remainingBudgetMilliseconds"] = -100
        object["rcode"] = 8_000
        let restored = try JSONDecoder().decode(DNSFallbackIncident.self,
            from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(restored.reason, .unknown)
        XCTAssertEqual(restored.resultClass, .unknown)
        XCTAssertEqual(restored.elapsedMilliseconds, 12_000)
        XCTAssertEqual(restored.remainingBudgetMilliseconds, 0)
        XCTAssertEqual(restored.rcode, 4_095)
        let text = String(decoding: try JSONEncoder().encode(restored), as: UTF8.self)
        XCTAssertFalse(text.contains("sensitive.example"))
        XCTAssertFalse(text.contains("100.100.100.100"))
    }

    func testDelayedAndFutureCallbacksCannotReopenAnExpiredHour() {
        let now = Date()
        var history = DNSFallbackHistory()
        history.record(incident(at: now.addingTimeInterval(-25 * 3_600)), now: now)
        history.record(incident(at: now.addingTimeInterval(2 * 3_600)), now: now)
        XCTAssertTrue(history.hours.isEmpty)
        XCTAssertTrue(history.incidents.isEmpty)
        history.record(incident(at: now), now: now)
        history.prune(now: now.addingTimeInterval(24 * 3_600))
        XCTAssertTrue(history.hours.isEmpty)
        XCTAssertEqual(history.incidents.count, 1)
    }

    func testSkippedAndSelectedTiersRetainDifferentEvidence() {
        let now = Date()
        var history = DNSFallbackHistory()
        history.record(incident(at: now), now: now)
        history.record(DNSFallbackIncident(timestamp: now, tier: .tierTwo, transport: .deviceDNS,
            egress: .physical, reason: .portalRescue, resultClass: .positiveAnswer,
            queryType: 1, rcode: 0, terminalAddressPresent: true, attempted: true,
            packetSent: true, elapsedMilliseconds: 110, remainingBudgetMilliseconds: 11_890,
            captureCurrent: true, captureProvenance: .current, selected: true), now: now)
        XCTAssertEqual(history.hours.first?.decisions, 2)
        XCTAssertEqual(history.hours.first?.attempted, 1)
        XCTAssertEqual(history.hours.first?.packetsSent, 1)
        XCTAssertEqual(history.hours.first?.reasons["portalRescue"], 1)
        XCTAssertEqual(history.incidents.last?.selected, true)
        XCTAssertEqual(history.incidents.first?.attempted, false)
    }

    func testLocalExportContainsHistoryAndManifestWithoutDomainConsent() throws {
        let now = Date()
        var store = DiagnosticsStore()
        store.recordDNSFallback(incident(at: now), now: now)
        let archive = try LocalLogExportArchive.make(diagnostics: store,
            networkActivityLog: NetworkActivityLog(), lavaGuardProgress: LavaGuardProgress(),
            lavaGuardUnlocks: LavaGuardAchievementLedger(), generatedAt: now)
        let text = String(decoding: archive.data, as: UTF8.self)
        XCTAssertTrue(text.contains("dns-fallback-history-"))
        XCTAssertTrue(text.contains("noUsableEndpoint"))
        XCTAssertTrue(text.contains("captureProvenance"))
        XCTAssertFalse(text.contains("domain-history-"))
    }

    func testDurableClearFencesOldCallbacksWithoutRewipingNewIncidentsAfterRelaunch() throws {
        let clearedAt = Date()
        let before = clearedAt.addingTimeInterval(-1)
        let after = clearedAt.addingTimeInterval(1)
        var store = DiagnosticsStore()
        store.recordDNSFallback(incident(at: before), now: before)
        store.clearDNSFallbackHistory(clearedAt: clearedAt)
        XCTAssertFalse(store.recordDNSFallback(incident(at: before), now: after))
        XCTAssertFalse(store.recordDNSFallback(incident(at: clearedAt), now: after))
        XCTAssertTrue(store.recordDNSFallback(incident(at: after), now: after))
        var restored = try JSONDecoder().decode(DiagnosticsStore.self, from: JSONEncoder().encode(store))
        XCTAssertEqual(restored.lastAppliedDNSFallbackClearAt, clearedAt)
        restored.clearDNSFallbackHistory(clearedAt: clearedAt)
        XCTAssertEqual(restored.dnsFallbackHistory.incidents.count, 1)
        XCTAssertFalse(restored.recordDNSFallback(incident(at: before), now: after))
        XCTAssertEqual(restored.dnsFallbackHistory.incidents.count, 1)
    }

    func testAllLogControlIsAdditiveAndIndependentOfDomainOrCountClears() throws {
        let old = try JSONDecoder().decode(DiagnosticsControl.self, from: Data("{}".utf8))
        XCTAssertNil(old.clearDNSFallbackHistoryRequestedAt)
        let now = Date()
        let control = DiagnosticsControl(clearDNSFallbackHistoryRequestedAt: now)
        let restored = try JSONDecoder().decode(DiagnosticsControl.self, from: JSONEncoder().encode(control))
        XCTAssertEqual(restored.clearDNSFallbackHistoryRequestedAt, now)
        XCTAssertNil(restored.clearDomainHistoryRequestedAt)
        XCTAssertNil(restored.clearFilteringCountsRequestedAt)
    }

    private func incident(at timestamp: Date) -> DNSFallbackIncident {
        DNSFallbackIncident(timestamp: timestamp, tier: .tierOne, transport: .deviceDNS,
            egress: .physical, reason: .noUsableEndpoint, resultClass: .skipped,
            queryType: 28, captureProvenance: .missing)
    }
}
