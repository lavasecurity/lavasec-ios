import Foundation
import LavaSecKit

/// Provider-validated facts for this query's existing T0/T1/T2 ladder.
/// The context never grants a tier an interface its execution plan forbids.
public struct DNSFallbackQueryContext: Equatable, Sendable {
    /// Independently rolls back the operational admission changes without changing saved tiers.
    public let operationalFallbackEnabled: Bool
    /// Independently rolls back the reviewed portal exception without changing saved tiers.
    public let portalRescueEnabled: Bool
    /// Whether the current path is satisfied Wi-Fi; a remembered Wi-Fi path is insufficient.
    public let isSatisfiedWiFi: Bool
    /// Whether Device DNS is one of the enabled user-selected tiers.
    public let hasEnabledDeviceDNSTier: Bool
    /// Whether usable Device resolvers belong to the current network and capture epoch.
    public let hasCurrentDeviceDNSCapture: Bool
    /// The provider's existing split/no-full-tunnel/fallback permission, rechecked at send time.
    public let permitsPhysicalDeviceDNS: Bool
    /// Exact registry hosts admitted by ordinary filtering. A caller supporting exclusive
    /// per-domain resolver ownership must additionally exclude those names; the current
    /// provider has no per-domain ownership metadata and does not infer it from AllowedIPs.
    public let permittedPortalHosts: Set<String>

    /// Default non-portal context. Operational fallback remains enabled for the ordinary ladder.
    public static let disabled = DNSFallbackQueryContext()

    /// Creates a context whose portal permissions default to denied until the provider supplies fresh evidence.
    public init(
        operationalFallbackEnabled: Bool = true,
        portalRescueEnabled: Bool = false,
        isSatisfiedWiFi: Bool = false,
        hasEnabledDeviceDNSTier: Bool = false,
        hasCurrentDeviceDNSCapture: Bool = false,
        permitsPhysicalDeviceDNS: Bool = false,
        permittedPortalHosts: Set<String> = []
    ) {
        self.operationalFallbackEnabled = operationalFallbackEnabled
        self.portalRescueEnabled = portalRescueEnabled
        self.isSatisfiedWiFi = isSatisfiedWiFi
        self.hasEnabledDeviceDNSTier = hasEnabledDeviceDNSTier
        self.hasCurrentDeviceDNSCapture = hasCurrentDeviceDNSCapture
        self.permitsPhysicalDeviceDNS = permitsPhysicalDeviceDNS
        self.permittedPortalHosts = Set(permittedPortalHosts.compactMap { try? DomainName.normalize($0) })
    }

    /// Stable policy identity for cache/coalescing keys, in addition to existing network/route/resolver identities.
    public var cacheIdentity: String {
        let bits = [operationalFallbackEnabled, portalRescueEnabled, isSatisfiedWiFi,
                    hasEnabledDeviceDNSTier, hasCurrentDeviceDNSCapture, permitsPhysicalDeviceDNS]
            .map { $0 ? "1" : "0" }.joined()
        return "tier-fallback-v1:portal-\(DNSPortalTierFallback.registryRevision):\(bits):"
            + permittedPortalHosts.intersection(DNSPortalTierFallback.registeredHosts).sorted().joined(separator: ",")
    }
}

/// The narrowly reviewed rule allowing an address-negative to continue toward the enabled Device DNS tier.
public enum DNSPortalTierFallback {
    /// Policy revision included in cache context; changing the registry invalidates prior decisions.
    public static let registryRevision = 1
    /// Exact Delta portal hosts supported by the 2026-11-01 public replay fixtures in infra PR #340.
    public static let registeredHosts: Set<String> = ["deltawifi.com", "wifi.delta.com"]

    /// A reason suitable for tier diagnostics without exposing a queried domain.
    public enum Reason: String, Equatable, Sendable {
        /// A validated registered address-negative may advance toward Device DNS in configured order.
        case eligible
        /// The independently versioned local portal rule is disabled.
        case disabled
        /// A current satisfied Wi-Fi path was not established.
        case requiresSatisfiedWiFi
        /// Device DNS is absent or disabled in the user's ladder.
        case deviceDNSNotEnabled
        /// A usable Device DNS capture from this network epoch is missing.
        case deviceDNSCaptureUnavailable
        /// The existing mode or fallback gates prohibit physical Device DNS.
        case physicalEgressNotPermitted
        /// The original question is not an IN-class A/AAAA lookup for an exact registered host.
        case outsideRegistry
        /// The original name or reachable alias failed filtering or exclusive-ownership admission.
        case filteringOrOwnershipDenied
        /// A reachable alias is outside the exact reviewed registry.
        case aliasOutsideRegistry
        /// The reply is not a valid address-negative; this includes explicit policy and validation errors.
        case notAddressNegative
    }

    /// A tier-scoped admission verdict; eligible never means that a Device response succeeded.
    public struct Decision: Equatable, Sendable {
        /// Whether the negative may continue down the existing ladder toward Device DNS.
        public let isEligible: Bool
        /// Why the rule admitted or refused that continuation.
        public let reason: Reason
    }

    /// Admits only valid address-negatives after current-network, configured-tier and exact-host checks.
    public static func decision(query: Data, response: Data, context: DNSFallbackQueryContext) -> Decision {
        let classification = DNSFallbackResponse.classify(response, matching: query)
        if let reason = refusal(query: query, classification: classification, context: context) {
            return Decision(isEligible: false, reason: reason)
        }
        guard classification.kind == .negative else {
            return Decision(isEligible: false, reason: .notAddressNegative)
        }
        return Decision(isEligible: true, reason: .eligible)
    }

    /// Gives rescue credit only to a valid Device response completing the requested address family.
    /// A CNAME-only reply, unrelated address, negative, or forbidden alias preserves the earlier negative.
    public static func isRescueAnswer(_ response: Data, matching query: Data, context: DNSFallbackQueryContext) -> Bool {
        let classification = DNSFallbackResponse.classify(response, matching: query)
        return refusal(query: query, classification: classification, context: context) == nil
            && classification.kind == .positive && classification.terminalAddressCount > 0
    }

    private static func refusal(
        query: Data, classification: DNSFallbackResponse.Classification, context: DNSFallbackQueryContext
    ) -> Reason? {
        guard context.portalRescueEnabled else { return .disabled }
        guard context.isSatisfiedWiFi else { return .requiresSatisfiedWiFi }
        guard context.hasEnabledDeviceDNSTier else { return .deviceDNSNotEnabled }
        guard context.hasCurrentDeviceDNSCapture else { return .deviceDNSCaptureUnavailable }
        guard context.permitsPhysicalDeviceDNS else { return .physicalEgressNotPermitted }
        let query = query.startIndex == 0 ? query : Data(query)
        guard let question = try? DNSMessage.parseQuestion(from: query),
              question.rawRecordType == 1 || question.rawRecordType == 28,
              query[question.questionRange.upperBound - 2] == 0,
              query[question.questionRange.upperBound - 1] == 1,
              registeredHosts.contains(question.normalizedDomain) else { return .outsideRegistry }
        guard context.permittedPortalHosts.contains(question.normalizedDomain) else { return .filteringOrOwnershipDenied }
        // No alias or redirect expands the physical namespace. All relevant aliases
        // must independently pass the reviewed registry and normal filtering owner.
        // pinned: DNSPortalTierFallbackTests.testUnregisteredOrFilteredAliasCannotExpandPhysicalScope
        for alias in classification.aliases {
            guard registeredHosts.contains(alias) else { return .aliasOutsideRegistry }
            guard context.permittedPortalHosts.contains(alias) else { return .filteringOrOwnershipDenied }
        }
        return nil
    }
}
