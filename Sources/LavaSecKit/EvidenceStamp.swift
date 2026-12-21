import Foundation

/// When a fact was true: the provider lifecycle and the delivered path it was captured under.
///
/// Work that crosses a queue hop or a wait captures one stamp where it starts and compares it
/// with the live one where it acts, instead of carrying a generation and an epoch separately
/// and comparing each by hand (lavasec-infra
/// plans/2026-12-18-ios-connectivity-recovery-tree-hardening-plan.md, workstream 7, slice 2).
/// The path epoch advances on every delivered path callback, so a stamp that is still current
/// also saw no route change (`INV-PATH-1`).
public struct EvidenceStamp: Hashable, Sendable {
    /// The provider's tunnel lifecycle generation.
    public let lifecycle: UInt64
    /// The delivered-path epoch.
    public let pathEpoch: UInt64

    /// Captures a stamp from the live counters.
    public init(lifecycle: UInt64, pathEpoch: UInt64) {
        self.lifecycle = lifecycle
        self.pathEpoch = pathEpoch
    }

    /// Why a stamp no longer describes the present.
    public enum Staleness: String, Sendable {
        /// The provider lifecycle was replaced or restarted.
        case lifecycle
        /// A path callback was delivered since.
        case path
    }

    /// The first reason this stamp is stale against the live one, or nil while it is current.
    /// A replaced lifecycle is reported ahead of a path callback: its epochs are not comparable.
    /// pinned: EvidenceStampTests.testAStampIsCurrentOnlyWhileBothCountersHold
    public func staleness(against live: EvidenceStamp) -> Staleness? {
        if lifecycle != live.lifecycle { return .lifecycle }
        if pathEpoch != live.pathEpoch { return .path }
        return nil
    }

    /// Whether a fact captured under this stamp still describes the live lifecycle and path.
    public func isCurrent(against live: EvidenceStamp) -> Bool {
        staleness(against: live) == nil
    }
}
