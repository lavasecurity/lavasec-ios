import Foundation
import XCTest
import LavaSecKit

final class DNSResolverTierHealthSnapshotTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testLocalAdmissionMetadataRoundTripsAndOlderSnapshotsKeepPeerHealth() throws {
        let snapshot = DNSResolverTierHealthSnapshot(tier: .tierOne, lastOutcome: .failure,
            failureCount: 2, lastObservedAt: now.addingTimeInterval(-5), lastFailureReason: "timeout",
            lastAdmissionReason: .temporarilyUnavailable, lastAdmissionObservedAt: now,
            recoveryKind: .retryFixedEndpoint, recoveryStatus: .throttled)
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(DNSResolverTierHealthSnapshot.self, from: data), snapshot)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old.removeValue(forKey: "lastAdmissionReason")
        old.removeValue(forKey: "lastAdmissionObservedAt")
        let restored = try JSONDecoder().decode(DNSResolverTierHealthSnapshot.self,
            from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(restored.lastAdmissionReason)
        XCTAssertNil(restored.lastAdmissionObservedAt)
        XCTAssertEqual(restored.lastFailureReason, "timeout")
        XCTAssertEqual(restored.failureCount, 2)
        XCTAssertEqual(restored.recoveryStatus, .throttled)
    }

    private func deferredDevice(tier: DNSResolverTier = .tierTwo) -> DNSResolverTierHealthSnapshot {
        DNSResolverTierHealthSnapshot(
            tier: tier, configurationIdentity: "opaque-selection", resolverKind: .device,
            transport: .deviceDNS, egress: .physical, lastOutcome: .failure,
            attemptCount: 1, failureCount: 1, consecutiveFailureCount: 1,
            lastObservedAt: now.addingTimeInterval(-5), lastFailureReason: "timeout",
            recoveryKind: .recaptureDeviceDNS, recoveryStatus: .throttled)
    }

    func testOlderTunnelHealthPayloadHasNoFabricatedTierEvidence() throws {
        let data = try JSONEncoder().encode(TunnelHealthSnapshot())
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        payload.removeValue(forKey: "dnsTierHealth")
        let oldData = try JSONSerialization.data(withJSONObject: payload)
        let decoded = try JSONDecoder().decode(TunnelHealthSnapshot.self, from: oldData)
        XCTAssertEqual(decoded.dnsTierHealth, [])
    }

    func testTierEvidenceAndRepairAdmissionSurviveTunnelHealthRoundTrip() throws {
        let tier = DNSResolverTierHealthSnapshot(
            tier: .tierTwo, configurationIdentity: "opaque-selection-123",
            resolverKind: .device, transport: .deviceDNS, egress: .physical,
            lastOutcome: .failure, attemptCount: 5, servedCount: 2, answeredCount: 1,
            failureCount: 2, notAttemptedCount: 3, consecutiveFailureCount: 2,
            consecutiveRejectedResponseCount: 1,
            lastObservedAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastFailureReason: "timeout", recoveryKind: .recaptureDeviceDNS,
            recoveryStatus: .throttled)
        let snapshot = TunnelHealthSnapshot(dnsTierHealth: [tier])
        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(TunnelHealthSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.dnsTierHealth, [tier])
        XCTAssertEqual(snapshot.redactingChainedFallbackAddresses().dnsTierHealth, [tier],
                       "Tier counters and opaque repair evidence must survive diagnostic redaction.")
        let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(json.contains("resolverAddresses"))
        XCTAssertFalse(json.contains("queriedName"))
        XCTAssertFalse(json.contains("ssid"))
    }
}
