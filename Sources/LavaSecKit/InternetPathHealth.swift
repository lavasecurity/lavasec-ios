import Foundation

/// Independent HTTPS evidence for the physical path. A DNS reply or a satisfied NWPath
/// cannot produce this value. Failure means unverified, not proof of a captive portal.
public struct InternetPathHealthSnapshot: Codable, Equatable, Sendable {
    /// Result of the most recent bounded check.
    public enum State: String, Codable, Sendable {
        /// A new path has no completed check yet.
        case checking
        /// An authenticated public endpoint answered.
        case verified
        /// The check failed or timed out; its cause is unknown.
        case unverified
    }
    /// Most recent check outcome.
    public let state: State
    /// Delivered physical-path observation that owns the result.
    public let pathEpoch: UInt64
    /// Completion time, absent until the first result.
    public let checkedAt: Date?

    /// Verification expires and rejects backwards wall-clock jumps.
    public func isVerified(now: Date) -> Bool {
        guard state == .verified, let checkedAt else { return false }
        return (0..<360).contains(now.timeIntervalSince(checkedAt))
    }
}

/// Bounded sampling state, driven by the provider's existing status heartbeat. It never
/// repairs DNS, changes tiers, restarts a tunnel, or performs I/O. Confined to dnsStateQueue.
public struct InternetPathHealthMonitor: Sendable {
    /// Opaque identity fencing path changes and cancellation.
    public struct Token: Equatable, Sendable {
        fileprivate let pathEpoch: UInt64
        fileprivate let serial: UInt64
    }
    /// Current evidence for publication; nil while stopped.
    public private(set) var snapshot: InternetPathHealthSnapshot?
    /// True only when the last accepted completion supplied new positive evidence.
    public private(set) var hasNewVerification = false
    private var serial: UInt64 = 0
    private var inFlight: Token?
    private var nextDue: TimeInterval = 0
    private var lastStarted: TimeInterval?
    private var failures = 0

    /// Creates an inactive monitor.
    public init() {}

    /// Invalidates old-path work without resetting the five-second admission floor.
    public mutating func reset(pathEpoch: UInt64, preserveFailureBackoff: Bool = false) {
        hasNewVerification = false
        serial &+= 1
        inFlight = nil
        if !preserveFailureBackoff || failures == 0 {
            failures = 0
            nextDue = 0
        }
        snapshot = .init(state: .checking, pathEpoch: pathEpoch, checkedAt: nil)
    }

    /// Withdraws evidence and invalidates every outstanding completion.
    public mutating func stop() {
        hasNewVerification = false
        serial &+= 1
        inFlight = nil
        snapshot = nil
    }

    /// Admits one sample when ownership, concurrency and monotonic cadence permit.
    public mutating func begin(now: TimeInterval, permitsPhysicalProbe: Bool) -> Token? {
        guard permitsPhysicalProbe, let snapshot, inFlight == nil, now >= nextDue,
              lastStarted.map({ now - $0 >= 5 }) ?? true else { return nil }
        serial &+= 1
        let token = Token(pathEpoch: snapshot.pathEpoch, serial: serial)
        inFlight = token
        lastStarted = now
        return token
    }

    /// Accepts only the current token; failures back off from 30 seconds to five minutes.
    @discardableResult
    public mutating func complete(_ token: Token, verified: Bool, now: TimeInterval, date: Date) -> Bool {
        guard inFlight == token, snapshot?.pathEpoch == token.pathEpoch else { return false }
        hasNewVerification = verified && snapshot?.isVerified(now: date) != true
        inFlight = nil
        failures = verified ? 0 : min(failures + 1, 5)
        nextDue = now + (verified ? 300 : min(300, 30 * pow(2, Double(failures - 1))))
        snapshot = .init(state: verified ? .verified : .unverified, pathEpoch: token.pathEpoch, checkedAt: date)
        return true
    }
}

/// Surface-only, just like DataPathHealth. Negative internet evidence never drives the
/// DNS fallback ladder or a reconnect recommendation. The supervisor gates it by owner.
public struct InternetPathHealth: ConnectivityHealthSignal {
    /// Stable supervisor dimension.
    public let id: ConnectivityHealthSignalID = .internetPath
    /// Creates a stateless physical-path signal.
    public init() {}
    /// Evaluates freshness without performing any network or recovery operation.
    public func verdict(for inputs: ConnectivityHealthInputs, now: Date) -> HealthVerdict {
        guard inputs.isConnected, let evidence = inputs.health.internetPath else { return .healthy }
        return evidence.isVerified(now: now) ? .healthy : .degraded("internet-unverified")
    }
}
