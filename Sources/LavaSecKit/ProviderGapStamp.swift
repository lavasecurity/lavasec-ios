import Foundation

/// What a provider leaves behind when it cancels its own tunnel, so the next start can say
/// how long no provider ran and how much of that time the device was awake.
///
/// A surrender in the 2026-12-20 field export was followed by eleven minutes with no log line
/// at all. Wall time alone cannot tell a sleeping phone from one that was awake with no tunnel,
/// and only the second is exposure. `uptimeSeconds` is `ProcessInfo.systemUptime`, which stops
/// while the device sleeps, so the difference of two readings is awake time (lavasec-infra
/// plans/2026-12-18-ios-connectivity-recovery-tree-hardening-plan.md, Instrumentation).
/// Diagnostics only: nothing decides on it.
public struct ProviderGapStamp: Equatable, Sendable {
    /// Wall-clock seconds since 1970 at the cancel.
    public let wallSeconds: TimeInterval
    /// `ProcessInfo.systemUptime` at the cancel.
    public let uptimeSeconds: TimeInterval
    /// The recovery step that committed the cancel, as the tree names it.
    public let reason: String
    /// Which boot `uptimeSeconds` was read in; nil when the device would not say.
    public let bootID: String?

    /// This boot's identifier, the one the device log orders its monotonic readings by. A
    /// wall-clock step can change it within one boot, which only withholds `awakeMs`.
    public static let currentBootID: String? = DeviceLogClockDomainResolver().resolve()

    /// Creates a stamp for a cancel happening now.
    public init(wallSeconds: TimeInterval, uptimeSeconds: TimeInterval, reason: String, bootID: String?) {
        self.wallSeconds = wallSeconds
        self.uptimeSeconds = uptimeSeconds
        self.reason = reason
        self.bootID = bootID
    }

    /// The property-list form stored in shared defaults.
    public var storedValue: [String: Any] {
        var value: [String: Any] = ["wall": wallSeconds, "uptime": uptimeSeconds, "reason": reason]
        if let bootID { value["boot"] = bootID }
        return value
    }

    /// Reads a stored stamp; nil for anything malformed.
    public init?(storedValue: Any?) {
        guard let dictionary = storedValue as? [String: Any],
              let wall = dictionary["wall"] as? TimeInterval, wall > 0,
              let uptime = dictionary["uptime"] as? TimeInterval, uptime >= 0,
              let reason = dictionary["reason"] as? String else { return nil }
        self.init(wallSeconds: wall, uptimeSeconds: uptime, reason: reason,
            bootID: dictionary["boot"] as? String)
    }

    /// The closed gap, in milliseconds.
    ///
    /// `awakeMilliseconds` is nil when the two uptime readings cannot be compared: they were not
    /// both taken in the same known boot (a reboot restarts uptime, and a later reading can pass
    /// the stamped one), or awake time exceeds wall time by more than a minute, which means a
    /// wall-clock step landed in between. A wall clock that stepped back reports a zero gap
    /// rather than a negative one.
    /// pinned: ProviderGapStampTests.testAwakeTimeIsReportedOnlyWhenTheUptimeReadingsAreComparable
    public func closed(nowWallSeconds: TimeInterval, nowUptimeSeconds: TimeInterval, nowBootID: String?)
        -> (gapMilliseconds: Int, awakeMilliseconds: Int?) {
        let gap = max(0, nowWallSeconds - wallSeconds)
        let awake = nowUptimeSeconds - uptimeSeconds
        let sameBoot = bootID != nil && bootID == nowBootID
        let comparable = sameBoot && awake >= 0 && awake <= gap + 60
        return (Int((gap * 1_000).rounded()), comparable ? Int((awake * 1_000).rounded()) : nil)
    }
}
