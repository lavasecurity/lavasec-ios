import Foundation
import XCTest
@testable import LavaSecDNS

final class DNSPortalTierFallbackTests: XCTestCase {
    private typealias Wire = DNSFallbackResponseTestSupport

    private func context(
        enabled: Bool = true, wifi: Bool = true, device: Bool = true,
        current: Bool = true, physical: Bool = true,
        hosts: Set<String> = DNSPortalTierFallback.registeredHosts
    ) -> DNSFallbackQueryContext {
        DNSFallbackQueryContext(portalRescueEnabled: enabled, isSatisfiedWiFi: wifi,
            hasEnabledDeviceDNSTier: device, hasCurrentDeviceDNSCapture: current,
            permitsPhysicalDeviceDNS: physical, permittedPortalHosts: hosts)
    }

    func testAllEightPublicFixturesPermitOnlyTheScopedDeviceDNSContinuation() {
        for fixture in DNSFallbackPublicFixtures.entries {
            let decision = DNSPortalTierFallback.decision(query: fixture.query, response: fixture.response, context: context())
            XCTAssertTrue(decision.isEligible, fixture.label)
            XCTAssertEqual(decision.reason, .eligible)
            XCTAssertFalse(DNSPortalTierFallback.isRescueAnswer(fixture.response, matching: fixture.query, context: context()))
            let address = fixture.type == 1 ? Data([192, 168, 20, 1]) : Data(repeating: 1, count: 16)
            let device = Wire.fixture(host: fixture.host, type: fixture.type, answers: [(fixture.host, fixture.type, address)])
            XCTAssertTrue(DNSPortalTierFallback.isRescueAnswer(device.response, matching: fixture.query, context: context()), fixture.label)
        }
    }

    func testEveryCurrentNetworkAndExistingTierPermissionIsRequired() {
        let fixture = Wire.fixture()
        let cases: [(DNSFallbackQueryContext, DNSPortalTierFallback.Reason)] = [
            (.disabled, .disabled), (context(enabled: false), .disabled),
            (context(wifi: false), .requiresSatisfiedWiFi),
            (context(device: false), .deviceDNSNotEnabled),
            (context(current: false), .deviceDNSCaptureUnavailable),
            (context(physical: false), .physicalEgressNotPermitted),
            (context(hosts: []), .filteringOrOwnershipDenied),
        ]
        for (context, reason) in cases {
            let decision = DNSPortalTierFallback.decision(query: fixture.query, response: fixture.response, context: context)
            XCTAssertFalse(decision.isEligible)
            XCTAssertEqual(decision.reason, reason)
            let positive = Wire.fixture(answers: [("deltawifi.com", 1, Data([10, 0, 0, 1]))])
            XCTAssertFalse(DNSPortalTierFallback.isRescueAnswer(positive.response, matching: positive.query, context: context))
        }
    }

    func testOrdinaryPrivateServiceAndOtherRecordTypesRemainTerminal() {
        for host in ["example.com", "node.example.ts.net", "signin.delta.com", "evil-deltawifi.com", "deltawifi.com.evil.example"] {
            for rcode in [0, 3] {
                let fixture = Wire.fixture(host: host, rcode: rcode)
                let decision = DNSPortalTierFallback.decision(query: fixture.query, response: fixture.response, context: context())
                XCTAssertFalse(decision.isEligible)
                XCTAssertEqual(decision.reason, .outsideRegistry)
                XCTAssertEqual(DNSFallbackResponse.classify(fixture.response, matching: fixture.query).kind, .negative)
            }
        }
        for type: UInt16 in [16, 33, 64, 65, 255] {
            let fixture = Wire.fixture(type: type)
            XCTAssertEqual(DNSPortalTierFallback.decision(query: fixture.query, response: fixture.response, context: context()).reason, .outsideRegistry)
        }
        var nonIN = Wire.fixture()
        nonIN.query[nonIN.query.count - 1] = 3
        nonIN.response[nonIN.response.count - 1] = 3
        XCTAssertEqual(DNSPortalTierFallback.decision(query: nonIN.query, response: nonIN.response, context: context()).reason, .outsideRegistry)
    }

    func testUnregisteredOrFilteredAliasCannotExpandPhysicalScope() {
        for target in ["node.private.ts.net", "signin.delta.com", "unregistered.example"] {
            let fixture = Wire.fixture(answers: [("deltawifi.com", 5, Wire.name(target))])
            let decision = DNSPortalTierFallback.decision(query: fixture.query, response: fixture.response, context: context())
            XCTAssertFalse(decision.isEligible)
            XCTAssertEqual(decision.reason, .aliasOutsideRegistry)
        }
        let registered = Wire.fixture(host: "wifi.delta.com", answers: [("wifi.delta.com", 5, Wire.name("deltawifi.com"))])
        XCTAssertTrue(DNSPortalTierFallback.decision(query: registered.query, response: registered.response, context: context()).isEligible)
        XCTAssertEqual(DNSPortalTierFallback.decision(query: registered.query, response: registered.response,
            context: context(hosts: ["wifi.delta.com"])).reason, .filteringOrOwnershipDenied)
        let device = Wire.fixture(answers: [("deltawifi.com", 5, Wire.name("unregistered.example")),
                                           ("unregistered.example", 1, Data([10, 0, 0, 1]))])
        XCTAssertFalse(DNSPortalTierFallback.isRescueAnswer(device.response, matching: device.query, context: context()))
    }

    func testRescueRequiresAddressCompletionAndDoesNotInferHTTPConnectivity() {
        for fixture in [Wire.fixture(), Wire.fixture(rcode: 3), Wire.fixture(rcode: 2),
                        Wire.fixture(answers: [("deltawifi.com", 5, Wire.name("wifi.delta.com"))]),
                        Wire.fixture(answers: [("unrelated.example", 1, Data([10, 0, 0, 1]))])] {
            XCTAssertFalse(DNSPortalTierFallback.isRescueAnswer(fixture.response, matching: fixture.query, context: context()))
        }
        let positive = Wire.fixture(answers: [("deltawifi.com", 1, Data([100, 100, 100, 100]))])
        XCTAssertTrue(DNSPortalTierFallback.isRescueAnswer(positive.response, matching: positive.query, context: context()))
        XCTAssertEqual(DNSPortalTierFallback.decision(query: positive.query, response: positive.response, context: context()).reason, .notAddressNegative)
    }

    func testPolicyErrorsAndInvalidAliasGraphsNeverAuthorizeRescue() {
        for fixture in [
            Wire.fixture(rcode: 2, errors: [6]), Wire.fixture(rcode: 5, errors: [15]),
            Wire.fixture(answers: [("deltawifi.com", 5, Wire.name("wifi.delta.com")),
                                  ("wifi.delta.com", 5, Wire.name("deltawifi.com"))]),
            Wire.fixture(answers: [("deltawifi.com", 5, Data([5, 65]))]),
        ] {
            XCTAssertFalse(DNSPortalTierFallback.decision(query: fixture.query, response: fixture.response, context: context()).isEligible)
            XCTAssertFalse(DNSPortalTierFallback.isRescueAnswer(fixture.response, matching: fixture.query, context: context()))
        }
    }

    func testCacheIdentityChangesWithRollbackAndEveryAdmissionFact() {
        let active = context()
        let variants = [context(enabled: false), context(wifi: false), context(device: false),
                        context(current: false), context(physical: false), context(hosts: ["deltawifi.com"])]
        for variant in variants { XCTAssertNotEqual(variant.cacheIdentity, active.cacheIdentity) }
        let operationalDisabled = DNSFallbackQueryContext(operationalFallbackEnabled: false)
        XCTAssertNotEqual(operationalDisabled.cacheIdentity, DNSFallbackQueryContext.disabled.cacheIdentity)
        XCTAssertEqual(context(hosts: ["WIFI.DELTA.COM.", "DeltaWiFi.Com."]).cacheIdentity, active.cacheIdentity)
        XCTAssertEqual(context(hosts: DNSPortalTierFallback.registeredHosts.union(["extra.example"])).cacheIdentity,
                       active.cacheIdentity)
    }
}
