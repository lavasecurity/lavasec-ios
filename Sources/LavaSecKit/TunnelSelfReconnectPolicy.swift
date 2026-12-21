import Foundation

/// Admits a tunnel restart for a sustained resolver wedge or an explicitly
/// evidenced Device DNS recapture requirement. Startup reads system DNS before
/// applying the tunnel's settings, so restarting can recover stale network DNS.
///
/// The tier recovery owner supplies the requirement; this policy admits the
/// shared process restart resource. It is deliberately conservative:
///   - an ordinary wedge requires `.needsReconnect`; a Device DNS requirement
///     comes from that tier's own evidence, which another tier's rescue cannot erase,
///   - only when protection is enabled *and* Connect-On-Demand is confirmed armed,
///     so the restart actually brings the tunnel back (otherwise self-cancelling
///     would just strand the user offline with no automatic recovery),
///   - rate-limited by a cooldown and a per-window cap so a network that simply
///     can't resolve can't drive a restart loop. The restart kills the extension
///     process, so the attempt history is persisted by the caller and passed back
///     in to survive across restarts.
public enum TunnelSelfReconnectPolicy {
    /// Minimum gap between self-reconnects, including restarts credited as productive.
    public static let cooldown: TimeInterval = 90
    /// Sliding window over which `maxAttemptsPerWindow` is counted.
    public static let attemptWindow: TimeInterval = 600
    /// Hard cap on self-reconnects within `attemptWindow`; once reached we stop
    /// restarting and leave the "reconnect needed" notification as the signal.
    public static let maxAttemptsPerWindow = 2
    /// Cap for a Device DNS recapture restart — a cold restart reads the network's
    /// resolver before tunnel settings mask system DNS. Slightly higher than the
    /// wedge cap: the +1 headroom absorbs one in-flight, not-yet-credited restart
    /// during a legitimate network-switch flurry. Confirmed recovery credits the
    /// attempt against this cap; the committed-restart marker retains the cooldown.
    /// An unrecovered resolver remains bounded at 3 restarts per window.
    public static let maxDeviceDNSRecaptureAttemptsPerWindow = 3

    /// Why a self-reconnect is being considered. Selects the per-window ceiling; the
    /// attempt *store* is shared across reasons (a self-reconnect is one scarce
    /// process-restart resource regardless of trigger — two budgets would let a
    /// flapping network double the real restart rate).
    public enum RestartReason: String, Codable, Equatable, Sendable {
        /// The sustained connectivity wedge (the original escalation).
        case wedge
        /// Device DNS requires fresh network resolver capture.
        case deviceDNSRecapture
    }

    /// Attempt timestamps trimmed to the active window — the value the caller
    /// should persist (so the window doesn't grow without bound).
    public static func prunedAttemptTimes(_ times: [Date], now: Date = Date()) -> [Date] {
        // A backward wall-clock jump can make persisted attempts look future-dated.
        // Clamp them to `now` rather than dropping them: discarding would erase the
        // attempt history and let the cooldown/cap be bypassed, reopening the
        // restart loop the window exists to prevent.
        times
            .map { min($0, now) }
            .filter { now.timeIntervalSince($0) < attemptWindow }
    }

    /// Shared by the recovery tree, timer and final admission. Zero remaining takes
    /// precedence over a simultaneous cooldown, even if the last attempt was just made.
    public struct Budget: Codable, Equatable, Sendable {
        /// Uncredited slots still available in this rolling window.
        public let remaining: Int
        /// Earliest time at which fresh evidence can authorize another automatic attempt.
        public let retryAt: Date?
    }

    /// Compute the first instant satisfying BOTH the shared cooldown and the reason's cap.
    public static func budget(for reason: RestartReason, recentReconnectTimes: [Date],
                              lastCommittedReconnectAt: Date?, now: Date) -> Budget {
        let limit = reason == .deviceDNSRecapture ? maxDeviceDNSRecaptureAttemptsPerWindow : maxAttemptsPerWindow
        let recent = prunedAttemptTimes(recentReconnectTimes, now: now).sorted()
        var eligible = now
        if let latest = [recent.last, lastCommittedReconnectAt.map { min($0, now) }].compactMap({ $0 }).max() {
            eligible = max(eligible, latest.addingTimeInterval(cooldown))
        }
        // Switching from the higher Device limit may require more than one expiry.
        if recent.count >= limit {
            eligible = max(eligible, recent[recent.count - limit].addingTimeInterval(attemptWindow))
        }
        return Budget(remaining: max(0, limit - recent.count), retryAt: eligible > now ? eligible : nil)
    }
}
