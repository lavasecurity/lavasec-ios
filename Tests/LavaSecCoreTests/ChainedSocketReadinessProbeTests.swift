import XCTest

@testable import LavaSecChainedUpstream
import LavaSecKit

final class ChainedSocketReadinessProbeTests: XCTestCase {
    func testOnlyAnOpenedUnreadySocketDeclinesRecovery() {
        XCTAssertTrue(ChainedSocketReadinessProbe.Outcome.ready.permitsRecovery)
        // The 2026-12-19 field state: the chain's cellular socket never left this.
        XCTAssertFalse(ChainedSocketReadinessProbe.Outcome.notReady(lastState: "waiting:posix-50").permitsRecovery)
        XCTAssertFalse(ChainedSocketReadinessProbe.Outcome.notReady(lastState: "preparing").permitsRecovery)
        XCTAssertTrue(
            ChainedSocketReadinessProbe.Outcome.notProbed(reason: "no-endpoint").permitsRecovery,
            "A probe that could not run is not evidence; the recovery keeps its earlier gates.")
    }

    func testTheProbedEndpointIsTheEntryHopWhenThereIsOne() throws {
        let exit = try configuration(host: "203.0.113.9", port: 51820)
        XCTAssertEqual(
            ChainedSocketReadinessProbe.transportEndpoint(for: exit),
            ChainedEndpointAddress(literal: "203.0.113.9", port: 51820))

        let entry = try configuration(host: "198.51.100.7", port: 443)
        XCTAssertEqual(
            ChainedSocketReadinessProbe.transportEndpoint(for: try exit.withEntryHop(entry)),
            ChainedEndpointAddress(literal: "198.51.100.7", port: 443))
    }

    func testAnUnbindableInterfaceIsNotProbedRatherThanDeclined() throws {
        // `NWInterface` cannot be constructed, so the empty live list is the one offline input.
        let binding = try XCTUnwrap(
            ChainedBindableInterface(ChainedUpstreamInterface(name: "pdp_ip0", kind: .cellular)))
        let endpoint = try XCTUnwrap(ChainedEndpointAddress(literal: "203.0.113.9", port: 51820))
        let started = Date()
        let outcome = ChainedSocketReadinessProbe.run(endpoint: endpoint, binding: binding, liveInterfaces: [])
        XCTAssertEqual(outcome, .notProbed(reason: "unbindable-interface"))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "No socket was opened, so nothing waits.")
    }

    private func configuration(host: String, port: UInt16) throws -> ChainedUpstreamConfiguration {
        try ChainedUpstreamConfiguration(
            endpointHost: host, endpointPort: port,
            peerPublicKey: Data(1...32).base64EncodedString(),
            clientAddress: "10.64.0.5", allowedIPs: ["0.0.0.0/0"],
            persistentKeepaliveSeconds: 25, dnsAddresses: ["10.64.0.1"])
    }
}
