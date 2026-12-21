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
    private var verificationIsCarried = false
    private var lastCarriedRecoveryOffer: TimeInterval?

    /// Creates an inactive monitor.
    public init() {}

    /// Invalidates old-path work without resetting the five-second admission floor.
    ///
    /// `keepingVerificationAt` is for a repeated callback on one unchanged cellular route. An
    /// unexpired verification is then carried to the new epoch with its original check time,
    /// instead of returning to `checking`. Cellular monitoring repeats every few seconds on one
    /// live bearer, and each reset wrote an "internet-unverified" status and then a re-verification
    /// that asked for a surrender recovery: 236 epochs in 17.8 minutes against ten real path
    /// changes in the 2026-12-19 field export (lavasec-infra
    /// plans/2026-12-18-ios-connectivity-recovery-tree-hardening-plan.md, defect 3). The carried
    /// result still expires on its own clock, is not new verification, and in-flight work is
    /// still fenced. Wi-Fi never passes a date here: it can roam on one interface index.
    /// pinned: InternetPathHealthTests.testRepeatedCellularCallbackCarriesVerificationWithoutNewEvidence
    public mutating func reset(pathEpoch: UInt64, preserveFailureBackoff: Bool = false,
                               keepingVerificationAt now: Date? = nil) {
        hasNewVerification = false
        serial &+= 1
        inFlight = nil
        if let now, let current = snapshot, current.isVerified(now: now) {
            snapshot = .init(state: .verified, pathEpoch: pathEpoch, checkedAt: current.checkedAt)
            verificationIsCarried = true
            return
        }
        verificationIsCarried = false
        lastCarriedRecoveryOffer = nil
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
        verificationIsCarried = false
        lastCarriedRecoveryOffer = nil
    }

    /// Whether this satisfied path callback may ask for a surrender recovery.
    ///
    /// A callback that reset to `checking` always may: the recovery gate then waits for a real
    /// check. A callback that carried its verification passes that gate at once, so without a
    /// meter every repeated cellular callback would start a recovery task and its Keychain read.
    /// Carried callbacks therefore offer one recovery a minute, which is what lets a surrender
    /// on a busy cellular route still retry once the rolling cap frees a slot. Ask only while a
    /// surrender stands, or the first offer is spent before it is needed.
    /// pinned: InternetPathHealthTests.testCarriedCallbacksOfferRecoveryOncePerMinute
    public mutating func pathCallbackMayOfferRecovery(now: TimeInterval) -> Bool {
        guard verificationIsCarried else { return true }
        if let last = lastCarriedRecoveryOffer, now - last < 60 { return false }
        lastCarriedRecoveryOffer = now
        return true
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
