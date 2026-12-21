import Foundation
import Darwin

/// A timestamped network event with the Lava state captured alongside it.
public struct NetworkActivityLogEntry: Codable, Equatable, Identifiable, Sendable {
    /// The stable identifier of the log entry.
    public let id: UUID
    /// The time of the MOST RECENT occurrence. A roll-up advances this to the latest occurrence so
    /// the entry reflects "last seen"; the displayed timestamp collapses a burst to one line.
    public let timestamp: Date
    /// The network or user event that occurred.
    public let event: NetworkActivityEvent
    /// The protection and resolver state observed with the event.
    public let lavaState: LavaStateSnapshot
    /// How many identical occurrences (same event + Lava state) this entry represents. A burst within
    /// the log's coalescing window rolls up into ONE entry with an incrementing count instead of one
    /// row per occurrence — e.g. a device-DNS recovery re-probing every ~30s on a flapping network,
    /// which otherwise emits a "DNS smoke probe failed" row every probe.
    public let occurrenceCount: Int
    /// The time of the FIRST occurrence rolled into this entry. Retention prunes on THIS (not the
    /// advancing latest `timestamp`) so a rolled-up entry can never outlive the retention window: a
    /// still-recurring event whose latest timestamp keeps refreshing would otherwise never age out,
    /// and its count would keep aggregating occurrences older than the advertised window. Once the
    /// first occurrence crosses the window the whole entry is pruned, and the next occurrence starts a
    /// fresh roll-up — i.e. the roll-up resets at the retention boundary (Codex, #368).
    public let firstOccurrenceTimestamp: Date

    /// Creates a network activity entry from an event and captured state. `firstOccurrenceTimestamp`
    /// defaults to `timestamp` (a brand-new, single-occurrence entry) and is clamped to be no later
    /// than `timestamp`.
    public init(
        id: UUID = UUID(),
        timestamp: Date,
        event: NetworkActivityEvent,
        lavaState: LavaStateSnapshot,
        occurrenceCount: Int = 1,
        firstOccurrenceTimestamp: Date? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.event = event
        self.lavaState = lavaState
        self.occurrenceCount = max(1, occurrenceCount)
        self.firstOccurrenceTimestamp = Swift.min(firstOccurrenceTimestamp ?? timestamp, timestamp)
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestamp, event, lavaState, occurrenceCount, firstOccurrenceTimestamp
    }

    /// Custom decode so entries persisted before roll-up (no `occurrenceCount` key) still load. A
    /// synthesized decoder would make the new key required and throw, failing the whole log's decode
    /// and silently wiping existing activity on upgrade — the encoder stays synthesized.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            timestamp: try container.decode(Date.self, forKey: .timestamp),
            event: try container.decode(NetworkActivityEvent.self, forKey: .event),
            lavaState: try container.decode(LavaStateSnapshot.self, forKey: .lavaState),
            occurrenceCount: (try? container.decodeIfPresent(Int.self, forKey: .occurrenceCount) ?? 1) ?? 1,
            firstOccurrenceTimestamp: try? container.decodeIfPresent(Date.self, forKey: .firstOccurrenceTimestamp)
        )
    }

    /// The entry timestamp (latest occurrence) formatted for local-log display.
    public var timestampLine: String {
        LocalLogTimestampFormatter.string(from: timestamp)
    }

    /// A privacy-safe display line describing the event, suffixed with the occurrence count when the
    /// entry rolled up more than one identical occurrence (e.g. "DNS smoke probe failed: send-failed (×6)").
    public var eventLine: String {
        let line = event.displayLine
        return occurrenceCount > 1 ? "\(line) (×\(occurrenceCount))" : line
    }

    /// Returns a copy that rolls a newer identical occurrence into this entry: the count grows by the
    /// newer entry's count and the timestamp advances to the most recent occurrence, keeping this
    /// entry's stable identity so the row stays put in a SwiftUI diff.
    func rollingUp(with newer: NetworkActivityLogEntry) -> NetworkActivityLogEntry {
        NetworkActivityLogEntry(
            id: id,
            timestamp: Swift.max(timestamp, newer.timestamp),
            event: event,
            lavaState: lavaState,
            occurrenceCount: occurrenceCount + newer.occurrenceCount,
            firstOccurrenceTimestamp: Swift.min(firstOccurrenceTimestamp, newer.firstOccurrenceTimestamp)
        )
    }

    /// A privacy-safe display line summarizing captured Lava state.
    public var lavaStateLine: String {
        let connectivity = lavaState.connectivityStatus.privacySafeLogText(fallback: lavaState.protectionStatus)
        let resolver = lavaState.resolverDisplayName.privacySafeLogText(fallback: lavaState.resolverTransport.displayName)
        return "Lava: \(connectivity), \(resolver), \(lavaState.deviceDNSFallbackDisplayText)"
    }
}

/// Network, protection, and recovery events retained in the local activity log.
public enum NetworkActivityEvent: Codable, Equatable, Sendable {
    /// The network path changed kind or availability.
    case networkChanged(from: TunnelNetworkKind?, to: TunnelNetworkKind, isSatisfied: Bool)
    /// Protection reached the connected state.
    case protectionConnected
    /// Provider-owned semantic change, independent of whether the app is foreground.
    case protectionStatusChanged(ProtectionStatus)
    /// A user initiated a protection-related action.
    case userAction(NetworkActivityUserAction)
    /// A DNS smoke probe succeeded through the recorded resolver and transport.
    case dnsSmokeProbeSucceeded(resolver: String, transport: DNSResolverTransport, dohHTTPVersion: String?)
    /// A DNS smoke probe failed with a diagnostic reason label.
    case dnsSmokeProbeFailed(reason: String)
    /// Device-DNS fallback activated with a diagnostic reason label.
    case deviceDNSFallbackActivated(reason: String)
    /// DNS connectivity recovered after Device DNS fallback activity.
    case deviceDNSFallbackRecovered
    /// Current connectivity requires protection to reconnect.
    case reconnectNeeded(reason: String)
    /// Connectivity recovered after a degraded state.
    case connectivityRecovered(reason: String)
    /// Reapplying tunnel network settings failed.
    case networkSettingsReapplyFailed(reason: String)

    fileprivate var displayLine: String {
        switch self {
        case .networkChanged(let previousKind, let newKind, let isSatisfied):
            if let previousKind, previousKind != newKind, isSatisfied {
                return "Network changed: \(previousKind.displayName) to \(newKind.displayName)"
            }

            return "Network changed: \(newKind.displayName) path \(isSatisfied ? "available" : "lost")"
        case .protectionConnected:
            return "Connected"
        case .protectionStatusChanged(let status):
            return "Protection: \(status.diagnosticLabel)"
        case .userAction(let action):
            return action.displayLine
        case .dnsSmokeProbeSucceeded(let resolver, let transport, let dohHTTPVersion):
            let displayResolver = resolver.privacySafeLogText(fallback: "configured resolver")
            let transportText = transport == .dnsOverHTTPS && DoHHTTPVersion.isHTTP3(dohHTTPVersion)
                ? "DoH3"
                : transport.displayName
            return "DNS smoke probe succeeded: \(displayResolver) (\(transportText))"
        case .dnsSmokeProbeFailed(let reason):
            return "DNS smoke probe failed: \(reason.privacySafeLogText(fallback: "unavailable"))"
        case .deviceDNSFallbackActivated(let reason):
            return "Device DNS fallback activated: \(reason.privacySafeLogText(fallback: "network DNS rules changed"))"
        case .deviceDNSFallbackRecovered:
            return "Device DNS fallback recovered"
        case .reconnectNeeded(let reason):
            return "Reconnect needed: \(reason.privacySafeLogText(fallback: "DNS is not resolving"))"
        case .connectivityRecovered(let reason):
            // Closes the "Reconnect needed" → recovery pair in the activity log:
            // recovery via an organic query was previously silent, so the log
            // showed a wedge with no resolution. Reason is a transport label
            // (e.g. "device-dns"); privacy-safe, never a queried domain.
            return "Connectivity recovered: \(reason.privacySafeLogText(fallback: "DNS resolving again"))"
        case .networkSettingsReapplyFailed(let reason):
            return "Network settings refresh failed: \(reason.privacySafeLogText(fallback: "iOS did not apply tunnel settings"))"
        }
    }
}

/// User actions represented in network activity history.
public enum NetworkActivityUserAction: String, Codable, Equatable, Sendable {
    /// The user turned protection on.
    case turnProtectionOn
    /// The user turned protection off.
    case turnProtectionOff
    /// The user requested a protection reconnect.
    case reconnectProtection
    /// The user changed the configured DNS resolver.
    case changeResolver
    /// The user changed the Device DNS fallback setting.
    case toggleDeviceDNSFallback
    /// The user changed the active filtering configuration.
    case changeFilters
    /// The user cleared locally retained activity.
    case clearActivity

    fileprivate var displayLine: String {
        switch self {
        case .turnProtectionOn:
            return "User action: Turned protection on"
        case .turnProtectionOff:
            return "User action: Turned protection off"
        case .reconnectProtection:
            return "User action: Reconnected protection"
        case .changeResolver:
            return "User action: Changed DNS resolver"
        case .toggleDeviceDNSFallback:
            return "User action: Changed Device DNS fallback"
        case .changeFilters:
            return "User action: Changed filters"
        case .clearActivity:
            return "User action: Cleared local activity"
        }
    }
}

/// Protection, connectivity, network, and resolver state captured for a log entry.
public struct LavaStateSnapshot: Codable, Equatable, Sendable {
    /// The captured protection-status label.
    public let protectionStatus: String
    /// The captured connectivity-status label.
    public let connectivityStatus: String
    /// The captured kind of network path.
    public let networkKind: TunnelNetworkKind
    /// Whether the captured network path was satisfied.
    public let networkPathIsSatisfied: Bool
    /// The captured display name of the configured resolver.
    public let resolverDisplayName: String
    /// The captured resolver transport.
    public let resolverTransport: DNSResolverTransport
    /// Whether Device DNS fallback was enabled.
    public let fallbackToDeviceDNS: Bool
    /// Whether Device DNS fallback was actively carrying queries.
    public let deviceDNSFallbackActive: Bool
    /// Whether the ALTERNATIVE-DNS fallback was enabled — the toggle a Device-DNS primary shows.
    ///
    /// Lava has two mutually exclusive fallback toggles and the DNS page swaps between them: an
    /// encrypted primary offers "Fallback to Device DNS" (``fallbackToDeviceDNS``), while a
    /// Device-DNS primary offers "Fallback to alternative DNS" — this one. Only one is reachable
    /// at a time, so a state line that always renders ``fallbackToDeviceDNS`` reports a setting
    /// the user was never shown for exactly the users whose primary is Device DNS.
    public let usesEncryptedDeviceDNSFallback: Bool
    /// Whether the ENCRYPTED fallback was actively carrying queries.
    ///
    /// Separate from ``deviceDNSFallbackActive`` because the two episodes carry different
    /// severities — `.usingEncryptedFallback` and `.usingDeviceDNSFallback` — and a Device-DNS
    /// primary can only ever produce the former. Folding them would have left the one live state
    /// a Device-DNS user most needs to see rendering as a mere toggle position.
    public let encryptedFallbackActive: Bool
    /// The transport of the resolver the user SELECTED, which decides which toggle above is live.
    ///
    /// Deliberately distinct from ``resolverTransport``, which is the transport the last
    /// resolution actually USED. Those differ routinely — a chained session's T0 resolves
    /// over plain DNS through the tunnel whatever the user picked — and picking the toggle by
    /// the used transport would mislabel the state line all over again.
    public let configuredResolverTransport: DNSResolverTransport

    private enum CodingKeys: String, CodingKey {
        case protectionStatus
        case connectivityStatus
        case networkKind
        case networkPathIsSatisfied
        case resolverDisplayName
        case resolverTransport
        case fallbackToDeviceDNS
        case deviceDNSFallbackActive
        case usesEncryptedDeviceDNSFallback
        case encryptedFallbackActive
        case configuredResolverTransport
    }

    /// Creates a snapshot from captured protection and resolver state.
    public init(
        protectionStatus: String,
        connectivityStatus: String,
        networkKind: TunnelNetworkKind,
        networkPathIsSatisfied: Bool,
        resolverDisplayName: String,
        resolverTransport: DNSResolverTransport,
        fallbackToDeviceDNS: Bool,
        deviceDNSFallbackActive: Bool,
        // Defaulted so the two call sites are the only places that must decide, and so a caller
        // that forgets produces the PRE-FIX rendering rather than a wrong new one.
        usesEncryptedDeviceDNSFallback: Bool = false,
        encryptedFallbackActive: Bool = false,
        configuredResolverTransport: DNSResolverTransport = .plainDNS
    ) {
        self.protectionStatus = protectionStatus
        self.connectivityStatus = connectivityStatus
        self.networkKind = networkKind
        self.networkPathIsSatisfied = networkPathIsSatisfied
        self.resolverDisplayName = resolverDisplayName
        self.resolverTransport = resolverTransport
        self.fallbackToDeviceDNS = fallbackToDeviceDNS
        self.deviceDNSFallbackActive = deviceDNSFallbackActive
        self.usesEncryptedDeviceDNSFallback = usesEncryptedDeviceDNSFallback
        self.encryptedFallbackActive = encryptedFallbackActive
        self.configuredResolverTransport = configuredResolverTransport
    }

    /// Decodes a snapshot, defaulting legacy fallback flags to `false`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protectionStatus = try container.decode(String.self, forKey: .protectionStatus)
        connectivityStatus = try container.decode(String.self, forKey: .connectivityStatus)
        networkKind = try container.decode(TunnelNetworkKind.self, forKey: .networkKind)
        networkPathIsSatisfied = try container.decode(Bool.self, forKey: .networkPathIsSatisfied)
        resolverDisplayName = try container.decode(String.self, forKey: .resolverDisplayName)
        resolverTransport = try container.decode(DNSResolverTransport.self, forKey: .resolverTransport)
        fallbackToDeviceDNS = try container.decodeIfPresent(Bool.self, forKey: .fallbackToDeviceDNS) ?? false
        deviceDNSFallbackActive = try container.decodeIfPresent(Bool.self, forKey: .deviceDNSFallbackActive) ?? false
        usesEncryptedDeviceDNSFallback =
            try container.decodeIfPresent(Bool.self, forKey: .usesEncryptedDeviceDNSFallback) ?? false
        encryptedFallbackActive =
            try container.decodeIfPresent(Bool.self, forKey: .encryptedFallbackActive) ?? false
        // A legacy entry names no configured transport. `.plainDNS` reproduces the pre-fix
        // rendering exactly (it is not `.deviceDNS`, so the device-fallback branch is taken),
        // which is the honest answer for a line written before the distinction existed.
        configuredResolverTransport =
            try container.decodeIfPresent(DNSResolverTransport.self, forKey: .configuredResolverTransport)
            ?? .plainDNS
    }

    /// The fallback state, naming the toggle the USER was actually offered.
    ///
    /// An active device-DNS EPISODE outranks both toggles: it is a live fact about where queries
    /// are going, not a setting. Below that, the primary's transport decides which of the two
    /// mutually exclusive toggles is the one the DNS page showed.
    ///
    /// This used to render `fallbackToDeviceDNS` unconditionally, so a Device-DNS user who had
    /// turned "Fallback to alternative DNS" ON saw "Device fallback off" — a true statement about
    /// a setting they were never shown, and a false impression of the one they had set. It cost a
    /// real misdiagnosis of the 2026-08-27 train captures.
    /// THE EPISODE IS GATED BY THE CONFIGURED TRANSPORT, because the two fields come from
    /// different generations of the same state. `AppViewModel.setResolver` writes
    /// `configuration.resolverPresetID` and appends the `.changeResolver` entry immediately, while
    /// `tunnelHealth` only catches up after the tunnel reload — so a user switching from an
    /// encrypted resolver while a device-DNS episode is live produces
    /// `configuredResolverTransport == .deviceDNS` beside `deviceDNSFallbackActive == true`.
    ///
    /// That combination was called unreachable when this branch was written, on the grounds that
    /// the producers derive `deviceDNSFallbackActive` from `.usingDeviceDNSFallback` while a
    /// Device-DNS primary's episode is `.usingEncryptedFallback`. True of any ONE coherent
    /// snapshot, and false of the pair actually written here — the entry is a splice of a fresh
    /// configuration and a stale health read. Ungated, it rendered "Device fallback active" for
    /// the newly chosen Device-DNS configuration instead of naming its alternative-DNS toggle,
    /// which is the same wrong-toggle misdiagnosis this whole method exists to end (Codex P2,
    /// PR #597, on a retro review of the merged code).
    ///
    /// The transport is the FRESHER of the two, so it decides. A device-DNS episode cannot belong
    /// to a Device-DNS primary in any coherent state, so refusing to render one there loses no
    /// truthful line.
    /// pinned: NetworkActivityLogTests.testTheStateLineNamesTheFallbackToggleTheUserWasOffered
    fileprivate var deviceDNSFallbackDisplayText: String {
        if deviceDNSFallbackActive, configuredResolverTransport != .deviceDNS {
            return "Device fallback active"
        }

        if configuredResolverTransport == .deviceDNS {
            // A LIVE EPISODE FIRST, same as the device branch above. This is the one the
            // `deviceDNSFallbackActive` check cannot cover: a Device-DNS primary's fallback is
            // the ENCRYPTED one, whose episode carries `.usingEncryptedFallback` and never sets
            // that flag — so without this the state a Device-DNS user most needs to see rendered
            // as a toggle position (Codex P2, PR #597).
            if encryptedFallbackActive {
                return "Alt DNS fallback active"
            }
            return usesEncryptedDeviceDNSFallback ? "Alt DNS fallback on" : "Alt DNS fallback off"
        }

        return fallbackToDeviceDNS ? "Device fallback idle" : "Device fallback off"
    }
}

/// A count-bounded network activity history that coalesces duplicate appends.
public struct NetworkActivityLog: Codable, Equatable, Sendable {
    /// The default maximum number of entries retained by a log. Retention is the seven-day window;
    /// this is only a safety ceiling for the app's in-memory replay. The tunnel never loads the log:
    /// it appends one journal line per event, and the journal's byte-bounded generations bound
    /// what any replay can contain (see `NetworkActivityLogPersistence`). A count cap of 300, and
    /// then 1,000, cut 2.3.1 RC11 QA exports off within a day of a roaming phone's status churn.
    public static let defaultMaximumEntryCount = 50_000
    /// The default duplicate-coalescing (roll-up) window in seconds. Deliberately LARGER than the
    /// device-DNS fallback recovery smoke-probe cadence (`DeviceDNSFallbackPolicy
    /// .fallbackRecoverySmokeProbeInterval`, 30s) plus iOS wake/timer slop: a sustained recovery
    /// re-probes every ~30s and the failures land ~31–60s apart, so a window at/below the cadence
    /// would roll up nothing and the log would still show one "DNS smoke probe failed" row per probe.
    /// The window is rolling (measured from each entry's latest occurrence), so a burst chains into a
    /// single counted entry as long as successive occurrences stay within it — 120s (2 min) also
    /// absorbs a backed-off recovery whose probe interval has stretched past the base 30s. Pinned by
    /// `NetworkActivityLogTests.testDefaultCoalescingWindowOutrunsRecoveryProbeCadence`.
    public static let defaultDuplicateCoalescingWindow: TimeInterval = 120

    /// Retained entries ordered from newest to oldest.
    public private(set) var entries: [NetworkActivityLogEntry]
    /// The positive maximum number of entries retained by this log.
    public let maximumEntryCount: Int
    /// The nonnegative interval, in seconds, used to suppress duplicate entries.
    public let duplicateCoalescingWindow: TimeInterval

    // Only the entries are persisted. The caps are NOT encoded (PST-4): they are
    // policy, not data — a persisted value would freeze the caps at file-creation
    // time (a later default change would never reach existing installs) and a
    // tampered `cap == 0` would silently brick the log (a zero-capacity ring). On
    // decode we always adopt the CURRENT defaults, re-running the memberwise init's
    // `max(…)` clamps and the sort + trim.
    private enum CodingKeys: String, CodingKey {
        case entries
    }

    /// Creates a log, sorting entries newest-first and enforcing the entry-count limit.
    public init(
        entries: [NetworkActivityLogEntry] = [],
        maximumEntryCount: Int = Self.defaultMaximumEntryCount,
        duplicateCoalescingWindow: TimeInterval = Self.defaultDuplicateCoalescingWindow
    ) {
        self.maximumEntryCount = max(1, maximumEntryCount)
        self.duplicateCoalescingWindow = max(0, duplicateCoalescingWindow)
        self.entries = entries.sorted { $0.timestamp > $1.timestamp }
        trimToMaximumEntryCount()
    }

    /// Adopts entries the caller already holds newest-first, preserving their tie order.
    private init(sortedNewestFirst entries: [NetworkActivityLogEntry], maximumEntryCount: Int,
                 duplicateCoalescingWindow: TimeInterval) {
        self.maximumEntryCount = max(1, maximumEntryCount)
        self.duplicateCoalescingWindow = max(0, duplicateCoalescingWindow)
        self.entries = entries
        trimToMaximumEntryCount()
    }

    /// Rebuilds a log by applying `occurrences` in append order on top of `seed`. While the log is
    /// under its entry cap this equals calling ``append(_:)`` once per occurrence, but it works
    /// oldest-first, so a week of journal lines replays in near-linear time instead of shifting
    /// the whole newest-first array for every line. The cap is applied once, at the end.
    /// - pinned: NetworkActivityLogTests.testReplayMatchesSequentialAppend
    public static func replaying(_ occurrences: [NetworkActivityLogEntry],
                                 onto seed: NetworkActivityLog = NetworkActivityLog()) -> NetworkActivityLog {
        var ascending = Array(seed.entries.reversed())
        let window = seed.duplicateCoalescingWindow
        for entry in occurrences {
            var target: Int?
            var index = ascending.count
            // Newest-first `append` takes the FIRST match; oldest-first that is the LAST match.
            while index > 0 {
                index -= 1
                let existing = ascending[index]
                if existing.timestamp < entry.timestamp.addingTimeInterval(-window) { break }
                if Self.rollsUp(entry, into: existing, window: window) { target = index; break }
            }
            let inserted = target.map { ascending.remove(at: $0).rollingUp(with: entry) } ?? entry
            // Mirror `insertKeepingNewestFirst`: an entry lands before equal timestamps oldest-first.
            var position = ascending.count
            while position > 0, ascending[position - 1].timestamp >= inserted.timestamp { position -= 1 }
            ascending.insert(inserted, at: position)
        }
        return NetworkActivityLog(sortedNewestFirst: ascending.reversed(),
                                  maximumEntryCount: seed.maximumEntryCount, duplicateCoalescingWindow: window)
    }

    /// Decodes entries using the current capacity and coalescing defaults.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedEntries = try container.decodeIfPresent([NetworkActivityLogEntry].self, forKey: .entries) ?? []
        // Route through the memberwise init so the current defaults, clamps, sort,
        // and trim all apply — never trust a persisted (or tampered) cap.
        self.init(entries: decodedEntries)
    }

    /// Encodes retained entries without persisting policy bounds.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entries, forKey: .entries)
    }

    /// Age cap mirroring the fine-grained local-log retention window. Network
    /// activity is held for at most this long on device, on top of the entry-count
    /// ceiling.
    public static var retentionWindow: TimeInterval {
        TimeInterval(LocalLogRetention.fineGrainedDays) * 86_400
    }

    /// How far in the FUTURE (relative to a trusted wall-clock `now`) an entry's first occurrence may
    /// be before it is treated as a device-clock-skew artifact and discarded on load. Both the app and
    /// the tunnel stamp events from the same system clock, so real inter-process drift is sub-second;
    /// this tolerance only needs to absorb an NTP step correction while still catching a device whose
    /// clock ran minutes-to-days ahead (which would otherwise never satisfy the too-old cutoff and
    /// persist for ~skew + retentionWindow).
    /// pinned: NetworkActivityLogTests.testPruneExpiredDiscardsImplausiblyFutureEntriesAndKeepsRecentOnes
    public static let futureTimestampTolerance: TimeInterval = 300

    /// Whether an incoming event's own first occurrence is within the retention window of the trusted
    /// `now` — i.e. a valid, retainable event and not a stale (queued / clock-skewed) or future-skewed
    /// outlier. The persistence layer GATES `append` on this so a stale incoming can neither enter the
    /// log nor roll up into a live matching row: rolling a below-cutoff occurrence in would drag that
    /// row's `firstOccurrenceTimestamp` out of the window (`rollingUp` takes the min), and the retention
    /// prune would then drop the whole aggregate, losing the retained occurrence (Codex, #370). Bounds
    /// match `pruneExpired`, so a gated incoming is exactly one the prune would immediately remove.
    /// pinned: NetworkActivityLogTests.testStaleIncomingIsGatedAndDoesNotPoisonLiveRollUp
    public static func isRetainable(_ entry: NetworkActivityLogEntry, now: Date = Date()) -> Bool {
        entry.firstOccurrenceTimestamp >= now.addingTimeInterval(-retentionWindow)
            && entry.firstOccurrenceTimestamp <= now.addingTimeInterval(futureTimestampTolerance)
    }

    /// Adds an entry, ROLLING UP a matching recent event (same event + Lava state within the
    /// coalescing window) into a single counted entry rather than adding a new row or silently
    /// dropping the duplicate: the matched entry's `occurrenceCount` grows and its timestamp advances
    /// to the latest occurrence. Otherwise inserts. A sustained recovery that re-probes every ~30s
    /// therefore collapses to one "… (×N)" row instead of flooding the log.
    ///
    /// This enforces ONLY the count cap (`trimToMaximumEntryCount`), which is clock-independent and
    /// deterministic. It deliberately does NOT age-prune: retention is a WALL-CLOCK property, and this
    /// value type has no trusted clock — every attempt to age-prune here off an entry timestamp
    /// (`entries.first` OR the incoming event) is defeated by a future-skewed or out-of-order timestamp
    /// and can erase live entries (Codex, #370). Age retention is owned by `pruneExpired(now:)`, which
    /// the persistence layer runs with the trusted wall clock on every write AND on load. `indexOf
    /// RollUpTarget` still span-caps roll-ups to the retention window so a single aggregate's count
    /// never covers more than the window; the aggregate itself ages out through `pruneExpired`.
    public mutating func append(_ entry: NetworkActivityLogEntry) {
        if let index = indexOfRollUpTarget(for: entry) {
            // The rolled-up entry's timestamp advances to `max`, so only it can move (toward the front);
            // reposition just that one entry instead of re-sorting the whole array on the tunnel hot path.
            let updated = entries.remove(at: index).rollingUp(with: entry)
            insertKeepingNewestFirst(updated)
            return
        }

        // A fresh entry may be out-of-order (older than existing rows), so it is NOT necessarily the
        // newest — insert it at its sorted position rather than at index 0 + full re-sort (#370 OCR P3).
        insertKeepingNewestFirst(entry)
        trimToMaximumEntryCount()
    }

    /// Inserts `entry` keeping `entries` sorted newest-first. Only one entry is added/moved per append,
    /// so an O(n) positioned insert replaces the O(n log n) `sort` the append used to run on both
    /// branches — the tunnel's `tryAppend` is on the DNS-serving queue. Correct for out-of-order arrivals
    /// (unlike a bare insert-at-0), which is why the sort existed; this preserves that while dropping the
    /// cost.
    private mutating func insertKeepingNewestFirst(_ entry: NetworkActivityLogEntry) {
        let index = entries.firstIndex { $0.timestamp < entry.timestamp } ?? entries.count
        entries.insert(entry, at: index)
    }

    /// Removes every retained entry.
    public mutating func clear() {
        entries.removeAll()
    }

    /// Drops entries older than the retention window relative to `now`, reporting
    /// whether anything was removed. Call on load so an idle device still ages out
    /// stale activity even without a new append.
    @discardableResult
    public mutating func pruneExpired(now: Date = Date()) -> Bool {
        let cutoff = now.addingTimeInterval(-Self.retentionWindow)
        let futureBound = now.addingTimeInterval(Self.futureTimestampTolerance)
        let countBefore = entries.count
        // Prune on the FIRST occurrence, not the advancing latest timestamp, so a rolled-up entry
        // can't outlive the retention window while it keeps recurring (see firstOccurrenceTimestamp).
        // ALSO discard entries stamped implausibly far in the future: a device clock that ran ahead
        // (then corrected) leaves entries whose first occurrence never satisfies the too-old cutoff, so
        // they would otherwise persist for ~skew + retentionWindow and break the retention promise.
        // This is the ONLY age-based prune, and it runs with the trusted wall clock (`now`), so it
        // can't drop a legitimately-recent entry the way an append-time reference could — `append`
        // deliberately does no age-pruning (a value type has no trusted clock). The persistence layer
        // runs this on every write and on load.
        entries.removeAll { $0.firstOccurrenceTimestamp < cutoff || $0.firstOccurrenceTimestamp > futureBound }
        return entries.count != countBefore
    }

    /// The index of the recent entry a new occurrence should roll up into — same event AND Lava state,
    /// within the (rolling) coalescing window of that entry's latest occurrence — or nil to insert
    /// fresh. Roll-up keeps at most one entry per (event, state) inside the window, so the first match
    /// is the running rolled-up entry. Entries are newest-first, so the scan stops at the first entry
    /// older than the window: nothing beyond it can match.
    private func indexOfRollUpTarget(for entry: NetworkActivityLogEntry) -> Int? {
        let oldest = entry.timestamp.addingTimeInterval(-duplicateCoalescingWindow)
        for (index, existing) in entries.enumerated() {
            if existing.timestamp < oldest { return nil }
            if Self.rollsUp(entry, into: existing, window: duplicateCoalescingWindow) { return index }
        }
        return nil
    }

    /// The roll-up rule shared by ``append(_:)`` and ``replaying(_:onto:)``.
    private static func rollsUp(_ entry: NetworkActivityLogEntry, into existing: NetworkActivityLogEntry,
                                window duplicateCoalescingWindow: TimeInterval) -> Bool {
            existing.event == entry.event
                && existing.lavaState == entry.lavaState
                && abs(entry.timestamp.timeIntervalSince(existing.timestamp)) <= duplicateCoalescingWindow
                // The coalescing window is bidirectional (so a burst straddling the reference chains),
                // but the SPAN is one-directional: the new occurrence's FIRST occurrence must be AT OR
                // AFTER the aggregate's. `rollingUp` rewinds the anchor via `min(first, newer.first)`, so
                // the guard compares `firstOccurrenceTimestamp` — not the incoming latest `timestamp`,
                // which the public init/decoder allow to be later than a pre-rolled-up incoming's own
                // first occurrence (Codex, #370). Without this, a replayed/out-of-order/skewed occurrence
                // could rewind the anchor into the past and the next `pruneExpired` could evict the whole
                // aggregate incl. its live occurrences. Requiring `>=` makes the value type self-safe
                // (independent of the persistence retention gate); such an occurrence starts a fresh row.
                && entry.firstOccurrenceTimestamp >= existing.firstOccurrenceTimestamp
                // Span cap: never roll up into an entry that would then span more than the retention
                // window from its first occurrence, so a rolled-up count never covers more than the
                // window. Past that the occurrence starts a fresh entry and the old aggregate ages out
                // through `pruneExpired` rather than being revived (Codex, #368).
                && entry.timestamp.timeIntervalSince(existing.firstOccurrenceTimestamp) <= Self.retentionWindow
    }

    private mutating func trimToMaximumEntryCount() {
        if entries.count > maximumEntryCount {
            entries.removeLast(entries.count - maximumEntryCount)
        }
    }
}

/// Loads, saves, and coordinates locked mutations of persisted network activity.
///
/// Storage is sliced by the UTC day of each row's FIRST occurrence, the field `pruneExpired` keys
/// retention on, so retention never needs the tunnel to decode history:
/// - `network-activity-log.YYYYMMDD.jsonl` is that day's journal, one raw occurrence per line,
///   appended with `O_APPEND`.
/// - `network-activity-log.YYYYMMDD.json` is a compacted snapshot slice of rolled-up rows.
/// - `network-activity-log.json` is the pre-journal file. It loads as a snapshot; the writer prunes
///   it with each daily sweep and the app's first compaction rewrites it into slices.
///
/// Writers encode one line per event however much history is retained (`INV-MEM-1`). Creating a
/// day file sweeps every day whose whole day is past the seven-day cutoff, by file name only, so
/// nothing inside the window is lost and, even if the app is never opened, a row outlives the
/// window by less than a day. Readers seed from the slices, replay journal lines through the value
/// type's roll-up rules, prune precisely, and compact back into slices.
/// - pinned: NetworkActivityLogTests.testJournalAppendNeverRewritesHistory
/// - pinned: NetworkActivityLogTests.testWriterRetiresOnlyFullyExpiredDaysWithoutTheApp
public enum NetworkActivityLogPersistence {
    /// Bound on one day's journal. A runaway day stops recording rather than growing storage;
    /// a roaming QA phone wrote well under 2 MB of raw lines per day on 2.3.1 RC11.
    public static let journalDayByteLimit: Int = 8 * 1024 * 1024
    /// A read compacts once the journal holds this many lines, keeping the slices authoritative.
    static let compactionLineThreshold = 500

    private enum DayFileKind { case snapshot, journal }

    private struct DayFile {
        let url: URL
        let day: Date
        let kind: DayFileKind
    }

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private static func dayFileURL(for url: URL, day date: Date, kind: DayFileKind) -> URL {
        let parts = utcCalendar.dateComponents([.year, .month, .day], from: date)
        let stamp = String(format: "%04d%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        let name = url.deletingPathExtension().lastPathComponent + "." + stamp
            + (kind == .journal ? ".jsonl" : ".json")
        return url.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// Day files for `url`, oldest day first; within a day the snapshot slice precedes the journal.
    private static func dayFiles(for url: URL) -> [DayFile] {
        let directory = url.deletingLastPathComponent()
        let prefix = url.deletingPathExtension().lastPathComponent + "."
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        let calendar = utcCalendar
        return names.compactMap { name -> DayFile? in
            guard name.hasPrefix(prefix) else { return nil }
            let rest = name.dropFirst(prefix.count)
            let kind: DayFileKind
            if rest.hasSuffix(".jsonl") { kind = .journal } else if rest.hasSuffix(".json") { kind = .snapshot } else {
                return nil
            }
            let stamp = rest.prefix { $0 != "." }
            guard stamp.count == 8, stamp.allSatisfy(\.isNumber),
                  rest.dropFirst(8) == (kind == .journal ? ".jsonl" : ".json"),
                  let year = Int(stamp.prefix(4)), let month = Int(stamp.dropFirst(4).prefix(2)),
                  let day = Int(stamp.suffix(2)),
                  let start = calendar.date(from: DateComponents(year: year, month: month, day: day))
            else { return nil }
            return DayFile(url: directory.appendingPathComponent(name), day: start, kind: kind)
        }
        .sorted { ($0.day, $0.kind == .snapshot ? 0 : 1) < ($1.day, $1.kind == .snapshot ? 0 : 1) }
    }

    /// Decoded snapshot slices keyed by path, size and modification date. Slices change only when
    /// the app compacts, so a refresh re-decodes the journal but not a week of compacted rows.
    public final class SliceCache: @unchecked Sendable {
        private let lock = NSLock()
        private var slices: [String: (size: Int, modified: Date, rows: [NetworkActivityLogEntry])] = [:]

        /// An empty cache. The app keeps one for the life of its view model.
        public init() {}

        fileprivate func rows(at url: URL, decode: (Data) -> [NetworkActivityLogEntry]) -> [NetworkActivityLogEntry] {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? -1
            let modified = attributes?[.modificationDate] as? Date ?? .distantPast
            if let hit = lock.withLock({ slices[url.path] }), hit.size == size, hit.modified == modified {
                return hit.rows
            }
            // Cache only a successful read: a transient failure must not hide the slice until it changes.
            guard let data = try? Data(contentsOf: url) else { return [] }
            let rows = decode(data)
            lock.withLock { slices[url.path] = (size, modified, rows) }
            return rows
        }

        fileprivate func retain(_ paths: Set<String>) {
            lock.withLock { slices = slices.filter { paths.contains($0.key) } }
        }
    }

    /// Loads slices and journal, returning an empty log when nothing valid is available.
    public static func load(from url: URL, cache: SliceCache? = nil) -> NetworkActivityLog {
        replay(at: url, cache: cache).log
    }

    /// Seeds from the pre-journal file and every snapshot slice, then replays journal lines in day
    /// order. A damaged file or line is skipped: a torn write cannot hide the lines around it.
    private static func replay(at url: URL, cache: SliceCache?) -> (log: NetworkActivityLog, journalLines: Int, legacy: Bool) {
        let decoder = makeJSONDecoder()
        let decodeRows: (Data) -> [NetworkActivityLogEntry] = {
            (try? decoder.decode(NetworkActivityLog.self, from: $0))?.entries ?? []
        }
        let legacy = try? Data(contentsOf: url)
        var rows = legacy.map(decodeRows) ?? []
        var occurrences: [NetworkActivityLogEntry] = []
        let files = dayFiles(for: url)
        for file in files {
            switch file.kind {
            case .snapshot:
                rows += cache?.rows(at: file.url, decode: decodeRows)
                    ?? (try? Data(contentsOf: file.url)).map(decodeRows) ?? []
            case .journal:
                guard let data = try? Data(contentsOf: file.url) else { continue }
                for line in data.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
                    if let entry = try? decoder.decode(NetworkActivityLogEntry.self, from: Data(line)) {
                        occurrences.append(entry)
                    }
                }
            }
        }
        cache?.retain(Set(files.filter { $0.kind == .snapshot }.map(\.url.path)))
        // Compacted rows are already rolled up and never merge with each other; only raw journal
        // occurrences roll up, onto those rows, as they did when first appended.
        let log = NetworkActivityLog.replaying(occurrences, onto: NetworkActivityLog(entries: rows))
        return (log, occurrences.count, legacy != nil)
    }

    /// Replaces all stored activity with `log`: one snapshot slice per first-occurrence day.
    public static func save(_ log: NetworkActivityLog, to url: URL) throws {
        let directoryURL = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let encoder = makeJSONEncoder()
        let calendar = utcCalendar
        let byDay = Dictionary(grouping: log.entries) { calendar.startOfDay(for: $0.firstOccurrenceTimestamp) }
        var written = Set<URL>()
        for (day, entries) in byDay {
            let slice = dayFileURL(for: url, day: day, kind: .snapshot)
            try encoder.encode(NetworkActivityLog(entries: entries)).write(to: slice, options: [.atomic])
            written.insert(slice.standardizedFileURL)
        }
        // The slices now hold every row and journal line. Removing the rest second means a crash in
        // between can only double-count, never lose, an occurrence.
        for file in dayFiles(for: url) where !written.contains(file.url.standardizedFileURL) {
            try? FileManager.default.removeItem(at: file.url)
        }
        try? FileManager.default.removeItem(at: url)
    }

    /// An opaque revision for the app's `FileModificationReadGate`, which compares for equality:
    /// the newest modification date plus the total stored bytes, in seconds. Every append grows the
    /// total, so a write is never masked by a clock that stepped backward. Nil when nothing is stored.
    public static func modificationDate(at url: URL) -> Date? {
        let stats = ([url] + dayFiles(for: url).map(\.url)).compactMap { file -> (Date, Int)? in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let modified = attributes[.modificationDate] as? Date else { return nil }
            return (modified, (attributes[.size] as? NSNumber)?.intValue ?? 0)
        }
        guard let newest = stats.map(\.0).max() else { return nil }
        return newest.addingTimeInterval(TimeInterval(stats.reduce(0) { $0 + $1.1 }))
    }

    /// Longest a non-blocking writer retries a contended lock before dropping the write
    /// (CON-1): ~5 ms worst case (5 × 1 ms), then drop.
    static let writerLockMaxAttempts = 5
    static let writerLockRetryBackoffMicroseconds: UInt32 = 1_000

    /// BLOCKING append — used by the APP for foreground user actions and the connected
    /// event (`AppViewModel.appendNetworkActivity`). A user action must never be silently
    /// dropped by CONTENTION, so this waits for the lock (the retention gate below rejects only a
    /// stale/future incoming, which a live user action — stamped at the moment — never is). The app
    /// is NOT on the DNS-serving path, so a
    /// rare brief wait is a minor UI hiccup, not a stall — and even if the app holds the
    /// lock while suspended, the tunnel uses `tryAppend` and still can't wedge DNS (CON-1).
    public static func append(_ entry: NetworkActivityLogEntry, to url: URL) {
        withExclusiveFileLock(for: url) {
            // GATE on `isRetainable` with the trusted wall clock, so a stale/future incoming never
            // enters the journal to be rolled into a live row on replay (Codex, #370). Expired rows
            // are pruned on read, where the app compacts, not on every write.
            let now = Date()
            if NetworkActivityLog.isRetainable(entry, now: now) {
                appendJournalLine(entry, to: url, now: now)
            }
        }
    }

    /// NON-BLOCKING append — used ONLY by the tunnel hot path (CON-1). Acquired with a
    /// bounded retry and DROP on persistent contention: the tunnel appends from the
    /// DNS-serving queue while the app holds the SAME app-group lock on its main actor, so
    /// a blocking acquire could wedge every DNS query if iOS suspended the app
    /// mid-critical-section. A dropped diagnostic entry is acceptable — nothing in the
    /// fail-closed/recovery path reads this file. Returns whether the entry was actually WRITTEN —
    /// `false` on a contention drop, a retention-gated (stale/future) incoming or a failed write.
    /// The tunnel encodes one line and never reads the log back.
    @discardableResult
    public static func tryAppend(_ entry: NetworkActivityLogEntry, to url: URL) -> Bool {
        var appended = false
        let lockAcquired = withBoundedExclusiveFileLock(for: url) {
            let now = Date()
            if NetworkActivityLog.isRetainable(entry, now: now) {
                appended = appendJournalLine(entry, to: url, now: now)
            }
        }
        return lockAcquired && appended
    }

    /// Writes one compact JSON line to the journal of the entry's first-occurrence day under the
    /// caller's lock. Creating a day file first sweeps expired days.
    @discardableResult
    private static func appendJournalLine(_ entry: NetworkActivityLogEntry, to url: URL, now: Date) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var line = try? encoder.encode(entry) else { return false }
        line.append(UInt8(ascii: "\n"))
        let journal = dayFileURL(for: url, day: entry.firstOccurrenceTimestamp, kind: .journal)
        try? FileManager.default.createDirectory(at: journal.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        var info = stat()
        let exists = stat(journal.path, &info) == 0
        if exists {
            guard Int(info.st_size) + line.count <= journalDayByteLimit else { return false }
        } else {
            retireExpiredDays(for: url, now: now)
        }
        // Read access lets the torn-tail check below inspect the last byte; writes still only append.
        let descriptor = open(journal.path, O_RDWR | O_APPEND | O_CREAT, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        // A torn earlier write must not swallow this line: start on a fresh line if the file does not
        // end with one. Replay skips the fragment and keeps this event.
        var last: UInt8 = UInt8(ascii: "\n")
        if exists, info.st_size > 0, pread(descriptor, &last, 1, info.st_size - 1) == 1, last != UInt8(ascii: "\n") {
            line.insert(UInt8(ascii: "\n"), at: 0)
        }
        return line.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if written > 0 { offset += written; continue }
                if written < 0, errno == EINTR { continue }
                return false
            }
            return true
        }
    }

    /// Deletes slices and journal days whose whole UTC day is older than the retention cutoff, or
    /// that start in the future after a clock correction, using only file names, so nothing still
    /// inside the window is lost. Precise per-row pruning
    /// happens on read. The pre-journal file holds at most the old 1,000-row cap, so it is pruned
    /// and rewritten here, once per sweep rather than on every write as before.
    private static func retireExpiredDays(for url: URL, now: Date) {
        let cutoff = now.addingTimeInterval(-NetworkActivityLog.retentionWindow)
        // A day that starts past the write gate's future tolerance was recorded under a clock that
        // ran ahead and has since been corrected; `isRetainable` would reject every row in it.
        let futureBound = now.addingTimeInterval(NetworkActivityLog.futureTimestampTolerance)
        for file in dayFiles(for: url) where file.day.addingTimeInterval(86_400) <= cutoff || file.day > futureBound {
            try? FileManager.default.removeItem(at: file.url)
        }
        guard let data = try? Data(contentsOf: url) else { return }
        var legacy = (try? makeJSONDecoder().decode(NetworkActivityLog.self, from: data)) ?? NetworkActivityLog()
        legacy.pruneExpired(now: now)
        if legacy.entries.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else if let pruned = try? makeJSONEncoder().encode(legacy), pruned != data {
            try? pruned.write(to: url, options: [.atomic])
        }
    }

    /// Removes every stored file while holding the exclusive file lock.
    public static func clear(at url: URL) {
        withExclusiveFileLock(for: url) {
            try? FileManager.default.removeItem(at: url)
            for file in dayFiles(for: url) { try? FileManager.default.removeItem(at: file.url) }
        }
    }

    /// Prunes entries older than the retention window and compacts the journal into the snapshot,
    /// under the same exclusive lock writers use, so the on-disk log honors the 7-day window even on
    /// an idle device without racing a write.
    public static func pruneExpired(at url: URL, now: Date = Date()) {
        withExclusiveFileLock(for: url) {
            _ = prunedCompacting(at: url, now: now, cache: nil)
        }
    }

    /// Prunes, compacts when needed, and returns the resulting log together with the latest
    /// modification date, captured under the same exclusive lock. Reading the contents and the
    /// mtime atomically prevents a concurrent tunnel append (landing between a separate load and
    /// mtime read) from being silently recorded as already-read by the caller's read gate.
    public static func loadPruned(at url: URL, now: Date = Date(),
                                  cache: SliceCache? = nil) -> (log: NetworkActivityLog, modifiedAt: Date?) {
        withExclusiveFileLock(for: url) {
            let log = prunedCompacting(at: url, now: now, cache: cache)
            return (log, modificationDate(at: url))
        }
    }

    private static func prunedCompacting(at url: URL, now: Date, cache: SliceCache?) -> NetworkActivityLog {
        let replayed = replay(at: url, cache: cache)
        var log = replayed.log
        let pruned = log.pruneExpired(now: now)
        if pruned || replayed.legacy || replayed.journalLines >= compactionLineThreshold {
            try? save(log, to: url)
        }
        return log
    }

    /// Creates the decoder used for persisted network activity.
    public static func makeJSONDecoder() -> JSONDecoder {
        JSONDecoder()
    }

    /// Creates the sorted, human-readable encoder used for persisted activity.
    public static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    @discardableResult
    private static func withExclusiveFileLock<T>(for url: URL, perform work: () -> T) -> T {
        let directoryURL = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let lockURL = url.appendingPathExtension("lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            return work()
        }

        defer {
            close(descriptor)
        }

        guard flock(descriptor, LOCK_EX) == 0 else {
            return work()
        }

        defer {
            flock(descriptor, LOCK_UN)
        }
        return work()
    }

    /// Non-blocking, bounded-retry, drop-on-contention acquire for tunnel-side writers
    /// (CON-1). Never waits indefinitely on a lock a suspended app holds: tries
    /// `LOCK_EX | LOCK_NB` up to `writerLockMaxAttempts`, with a `writerLockRetry`
    /// backoff between tries, then DROPS (does not run `work`). On open-failure it also
    /// drops rather than degrade-open — an unlocked read-modify-write could corrupt a
    /// concurrent reader. Returns whether `work` ran.
    @discardableResult
    private static func withBoundedExclusiveFileLock(for url: URL, perform work: () -> Void) -> Bool {
        let directoryURL = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let lockURL = url.appendingPathExtension("lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            return false
        }
        defer {
            close(descriptor)
        }

        var attempt = 0
        while true {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                defer { flock(descriptor, LOCK_UN) }
                work()
                return true
            }
            attempt += 1
            if attempt >= writerLockMaxAttempts {
                return false
            }
            usleep(writerLockRetryBackoffMicroseconds)
        }
    }
}

private extension TunnelNetworkKind {
    var displayName: String {
        switch self {
        case .unknown:
            return "Unknown"
        case .wifi:
            return "Wi-Fi"
        case .cellular:
            return "Cellular"
        case .wired:
            return "Wired"
        case .other:
            return "Other"
        }
    }
}

private extension String {
    func privacySafeLogText(fallback: String) -> String {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return fallback
        }

        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let pattern = #"\b(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}\b"#
        let regex = try? NSRegularExpression(pattern: pattern)
        return regex?.stringByReplacingMatches(
            in: trimmed,
            options: [],
            range: range,
            withTemplate: "domain"
        ) ?? trimmed
    }
}
