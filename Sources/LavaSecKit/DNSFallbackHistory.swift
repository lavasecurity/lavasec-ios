import Foundation

// pinned: DNSFallbackHistoryTests.testPrivacyConsentDoesNotSuppressNumericFactsAndDomainClearDoesNotEraseThem
/// Numeric DNS decision evidence. Names, endpoints, profile data and network identities
/// are deliberately unrepresentable, including when domain logging is disabled.
public struct DNSFallbackIncident: Codable, Equatable, Sendable {
    /// Finite admission and completion reasons retained without resolver-provided prose.
    public enum Reason: String, Codable, CaseIterable, Sendable {
        /// The selected tier served a valid answer.
        case served
        /// A valid address-negative remained terminal.
        case negativeAnswer
        /// Selected Device DNS completed a scoped portal address lookup.
        case portalRescue
        /// An admitted network operation failed.
        case transportFailure
        /// A local interface or socket could not send.
        case localUnavailable
        /// The tier had no usable admitted endpoint.
        case noUsableEndpoint
        /// The user disabled this tier or fallback.
        case disabled
        /// Current routing policy prohibited this tier's egress.
        case egressForbidden
        /// The query or tier time budget ended.
        case deadlineExpired
        /// Explicit filtering, resolver policy or validation prevented fallback.
        case policyFailure
        /// No known reason was supplied, including future persisted vocabulary.
        case unknown
    }

    /// A response class kept separate from why another tier was attempted or skipped.
    public enum ResultClass: String, Codable, CaseIterable, Sendable {
        /// The response contained a usable requested answer.
        case positiveAnswer
        /// The response was valid NXDOMAIN or NOERROR/NODATA.
        case negativeAnswer
        /// The resolver returned a non-success DNS response code.
        case dnsError
        /// No usable answer followed an admitted transport operation.
        case transportFailure
        /// The tier was not attempted.
        case skipped
        /// Lifecycle, ownership or an execution deadline stopped the work.
        case cancelled
        /// No known result class was supplied.
        case unknown
    }

    /// Device resolver capture ownership at the decision, without captured addresses or identifiers.
    public enum CaptureProvenance: String, Codable, Sendable {
        /// A usable capture belonged to the current path epoch.
        case current
        /// A preserved capture belonged to an earlier path epoch.
        case stale
        /// No usable capture existed.
        case missing
        /// The tier did not use Device DNS.
        case notDevice
        /// Capture provenance was not established.
        case unknown
    }

    /// Original lookup observation time, also used to fence callbacks against explicit clears.
    public let timestamp: Date
    /// Saved canonical resolver tier supplying this decision.
    public let tier: DNSResolverTier
    /// The selected transport, when available.
    public let transport: DNSResolverTransport?
    /// The route actually admitted for this tier, when established.
    public let egress: DNSResolverTierHealthSnapshot.Egress?
    /// Bounded reason for attempting, skipping or completing the tier.
    public let reason: Reason
    /// Answer or execution class independently of health attribution.
    public let resultClass: ResultClass
    /// Numeric DNS query type; queried names are never retained.
    public let queryType: UInt16
    /// Full EDNS response code, clamped to its 12-bit range when available.
    public let rcode: Int?
    /// Whether the requested address family appeared at the terminal answer owner.
    public let terminalAddressPresent: Bool
    /// Whether the tier launched an execution attempt.
    public let attempted: Bool
    /// Whether an attempt reached the wire; local failures cannot imply this fact.
    public let packetSent: Bool
    /// Elapsed query time clamped to the whole-query lifetime.
    public let elapsedMilliseconds: Int
    /// Remaining whole-query time clamped to the same lifetime, when observed.
    public let remainingBudgetMilliseconds: Int?
    /// Whether Device capture ownership was current at the decision.
    public let captureCurrent: Bool
    /// More specific capture provenance, independent of packet and answer facts.
    public let captureProvenance: CaptureProvenance
    /// Whether this tier supplied the response selected for the client.
    public let selected: Bool

    /// Creates a privacy-safe summary, bounding protocol and timing values for persistence.
    public init(
        timestamp: Date = Date(), tier: DNSResolverTier,
        transport: DNSResolverTransport? = nil,
        egress: DNSResolverTierHealthSnapshot.Egress? = nil,
        reason: Reason, resultClass: ResultClass = .unknown, queryType: UInt16 = 0,
        rcode: Int? = nil, terminalAddressPresent: Bool = false,
        attempted: Bool = false, packetSent: Bool = false,
        elapsedMilliseconds: Int = 0, remainingBudgetMilliseconds: Int? = nil,
        captureCurrent: Bool = false, captureProvenance: CaptureProvenance = .unknown,
        selected: Bool = false
    ) {
        self.timestamp = timestamp
        self.tier = tier
        self.transport = transport
        self.egress = egress
        self.reason = reason
        self.resultClass = resultClass
        self.queryType = queryType
        self.rcode = rcode.map { min(4_095, max(0, $0)) }
        self.terminalAddressPresent = terminalAddressPresent
        self.attempted = attempted
        self.packetSent = packetSent
        self.elapsedMilliseconds = min(12_000, max(0, elapsedMilliseconds))
        self.remainingBudgetMilliseconds = remainingBudgetMilliseconds.map { min(12_000, max(0, $0)) }
        self.captureCurrent = captureCurrent
        self.captureProvenance = captureProvenance
        self.selected = selected
    }

    private enum CodingKeys: String, CodingKey {
        case timestamp, tier, transport, egress, reason, resultClass, queryType, rcode
        case terminalAddressPresent, attempted, packetSent, elapsedMilliseconds
        case remainingBudgetMilliseconds, captureCurrent, captureProvenance, selected
    }

    /// Decodes bounded facts, mapping future free-form vocabulary to known unknown cases.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            timestamp: try c.decode(Date.self, forKey: .timestamp),
            tier: try c.decode(DNSResolverTier.self, forKey: .tier),
            transport: try? c.decodeIfPresent(DNSResolverTransport.self, forKey: .transport),
            egress: try? c.decodeIfPresent(DNSResolverTierHealthSnapshot.Egress.self, forKey: .egress),
            reason: (try? c.decode(Reason.self, forKey: .reason)) ?? .unknown,
            resultClass: (try? c.decode(ResultClass.self, forKey: .resultClass)) ?? .unknown,
            queryType: try c.decodeIfPresent(UInt16.self, forKey: .queryType) ?? 0,
            rcode: try c.decodeIfPresent(Int.self, forKey: .rcode),
            terminalAddressPresent: try c.decodeIfPresent(Bool.self, forKey: .terminalAddressPresent) ?? false,
            attempted: try c.decodeIfPresent(Bool.self, forKey: .attempted) ?? false,
            packetSent: try c.decodeIfPresent(Bool.self, forKey: .packetSent) ?? false,
            elapsedMilliseconds: try c.decodeIfPresent(Int.self, forKey: .elapsedMilliseconds) ?? 0,
            remainingBudgetMilliseconds: try c.decodeIfPresent(Int.self, forKey: .remainingBudgetMilliseconds),
            captureCurrent: try c.decodeIfPresent(Bool.self, forKey: .captureCurrent) ?? false,
            captureProvenance: (try? c.decode(CaptureProvenance.self, forKey: .captureProvenance)) ?? .unknown,
            selected: try c.decodeIfPresent(Bool.self, forKey: .selected) ?? false
        )
    }
}

/// A fixed-size hourly aggregate independent of the debug ring and domain history.
public struct DNSFallbackHour: Codable, Equatable, Sendable {
    /// Beginning of the UTC hour represented by this bucket.
    public let startedAt: Date
    /// Number of retained tier decisions, saturating at UInt32.max.
    public private(set) var decisions: Int = 0
    /// Number of decisions that launched an attempt.
    public private(set) var attempted: Int = 0
    /// Number of decisions with actual wire-send evidence.
    public private(set) var packetsSent: Int = 0
    /// Counts keyed only by known reason raw values.
    public private(set) var reasons: [String: Int] = [:]
    /// Counts keyed only by canonical tier raw values.
    public private(set) var tiers: [String: Int] = [:]
    /// Counts keyed only by known result-class raw values.
    public private(set) var results: [String: Int] = [:]

    fileprivate mutating func record(_ incident: DNSFallbackIncident) {
        // Saturation keeps even corrupted clocks or unusually heavy traffic bounded.
        func increment(_ value: Int) -> Int { min(Int(UInt32.max), max(0, value)) + (value < Int(UInt32.max) ? 1 : 0) }
        decisions = increment(decisions)
        if incident.attempted { attempted = increment(attempted) }
        if incident.packetSent { packetsSent = increment(packetsSent) }
        reasons[incident.reason.rawValue] = increment(reasons[incident.reason.rawValue] ?? 0)
        tiers[incident.tier.rawValue] = increment(tiers[incident.tier.rawValue] ?? 0)
        results[incident.resultClass.rawValue] = increment(results[incident.resultClass.rawValue] ?? 0)
    }

    fileprivate mutating func sanitize() {
        func bounded(_ values: [String: Int], keys: Set<String>) -> [String: Int] {
            values.filter { keys.contains($0.key) }.mapValues { min(Int(UInt32.max), max(0, $0)) }
        }
        decisions = min(Int(UInt32.max), max(0, decisions))
        attempted = min(decisions, max(0, attempted))
        packetsSent = min(decisions, max(0, packetsSent))
        reasons = bounded(reasons, keys: Set(DNSFallbackIncident.Reason.allCases.map(\.rawValue)))
        tiers = bounded(tiers, keys: Set(DNSResolverTier.allCases.map(\.rawValue)))
        results = bounded(results, keys: Set(DNSFallbackIncident.ResultClass.allCases.map(\.rawValue)))
    }
}

// pinned: DNSFallbackHistoryTests.testTwentyFourHoursAndEightIncidentsSurviveDebugRingEviction
/// The last 24 hourly aggregates and eight incidents, well below 128 KiB even at
/// maximum counter width. The explicit byte ceiling is also applied after decoding.
public struct DNSFallbackHistory: Codable, Equatable, Sendable {
    /// Hard ceiling for the combined encoded aggregate and incident history.
    public static let maximumEncodedBytes = 128 * 1_024
    /// Persisted schema version for this finite diagnostic vocabulary.
    public let schemaVersion: Int
    /// At most 24 buckets within the current and preceding 23 UTC hours, oldest first.
    public private(set) var hours: [DNSFallbackHour]
    /// The eight most recent retained incident summaries, oldest first.
    public private(set) var incidents: [DNSFallbackIncident]

    /// Creates an empty version-one history.
    public init() {
        schemaVersion = 1
        hours = []
        incidents = []
    }

    /// Aggregates an observation owned by the retained hours and keeps the newest summaries.
    public mutating func record(_ incident: DNSFallbackIncident, now: Date = Date()) {
        prune(now: now)
        let start = Self.hour(incident.timestamp)
        let current = Self.hour(now)
        // A delayed callback cannot reopen an expired or future aggregate bucket.
        guard start >= current.addingTimeInterval(-23 * 3_600), start <= current else { return }
        if let index = hours.firstIndex(where: { $0.startedAt == start }) {
            hours[index].record(incident)
        } else {
            var bucket = DNSFallbackHour(startedAt: start)
            bucket.record(incident)
            hours.append(bucket)
        }
        incidents.append(incident)
        incidents = Array(incidents.sorted { $0.timestamp < $1.timestamp }.suffix(8))
        prune(now: now)
    }

    /// Removes expired or future hourly buckets and enforces finite vocabulary and byte bounds.
    public mutating func prune(now: Date = Date()) {
        let current = Self.hour(now)
        hours = Array(hours.filter {
            $0.startedAt >= current.addingTimeInterval(-23 * 3_600) && $0.startedAt <= current
        }.sorted { $0.startedAt < $1.startedAt }.suffix(24))
        for index in hours.indices { hours[index].sanitize() }
        incidents = Array(incidents.sorted { $0.timestamp < $1.timestamp }.suffix(8))
        // All text is enum vocabulary, so normal records cannot approach this cap.
        while encodedSize > Self.maximumEncodedBytes && !hours.isEmpty { hours.removeFirst() }
        while encodedSize > Self.maximumEncodedBytes && !incidents.isEmpty { incidents.removeFirst() }
    }

    private var encodedSize: Int { (try? JSONEncoder().encode(self).count) ?? Int.max }
    private static func hour(_ date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / 3_600) * 3_600)
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, hours, incidents }

    /// Decodes earlier history then reapplies current retention, vocabulary and size bounds.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = 1
        hours = try c.decodeIfPresent([DNSFallbackHour].self, forKey: .hours) ?? []
        incidents = try c.decodeIfPresent([DNSFallbackIncident].self, forKey: .incidents) ?? []
        prune()
    }
}
