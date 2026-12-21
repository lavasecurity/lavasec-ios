import Foundation

/// Remembers surrender-recovery asks that the socket probe deferred, so each is asked again.
///
/// A probe decline leaves the DNS-only tunnel standing and spends no recovery epoch, so
/// something must ask again or a socket fault that clears on an unchanged route would leave the
/// phone DNS-only. The rule is one sentence: an ask that was declined, refused by the backoff,
/// or coalesced behind a running probe stays owed until a probe of the current route answers an
/// ask at least as wide. The status heartbeat re-asks what is owed once no backoff is running.
///
/// Backoff follows only a decline on the current route: 60, 120, 240, then 300 seconds. A
/// route change ends the backoff, and an outcome from a probe that started before that change
/// arms none, because it describes a route no longer in use.
/// Confined to dnsStateQueue by its one holder.
public struct ChainedSocketReadinessRetry: Equatable, Sendable {
    private var generation: UInt64?
    private var failures = 0
    private var holdUntil: TimeInterval = 0
    /// The owed ask's mode: nil when nothing is owed, true when a complete-only ask is owed,
    /// false when a full recovery is owed. A full ask covers a complete-only one, never the reverse.
    private var owedCompleteAbortedOnly: Bool?
    /// Counts route changes. A probe captures it when it starts.
    public private(set) var resetSerial: UInt64 = 0

    /// Creates a value with nothing owed.
    public init() {}

    /// Seconds to wait after the given number of consecutive declines.
    public static func delaySeconds(afterFailures failures: Int) -> TimeInterval {
        min(300, 60 * pow(2, Double(max(failures, 1) - 1)))
    }

    /// An ask was refused by the backoff or coalesced behind a running task. It is now owed.
    /// pinned: ChainedSocketReadinessRetryTests.testADeferredAskIsOwedUntilAProbeAnswersIt
    public mutating func noteDeferredAsk(generation: UInt64, completeAbortedOnly: Bool) {
        adopt(generation)
        owe(completeAbortedOnly)
    }

    /// Records what a probe found for the ask that ran it.
    ///
    /// - Parameters:
    ///   - permitsRecovery: false only for a socket that was opened and stayed unready.
    ///   - completeAbortedOnly: the mode of the ask whose task ran the probe.
    ///   - probedAtResetSerial: ``resetSerial`` as read when that ask was admitted.
    /// pinned: ChainedSocketReadinessRetryTests.testDeclinesBackOffFromOneToFiveMinutes
    /// pinned: ChainedSocketReadinessRetryTests.testAnOutcomeFromBeforeARouteChangeIsReaskedAtOnce
    /// pinned: ChainedSocketReadinessRetryTests.testAReadyProbeStillOwesAWiderAskThatWaitedBehindIt
    public mutating func noteProbeOutcome(
        permitsRecovery: Bool, generation: UInt64, now: TimeInterval,
        completeAbortedOnly: Bool, probedAtResetSerial: UInt64
    ) {
        adopt(generation)
        guard probedAtResetSerial == resetSerial else {
            // The route changed under the probe. Its task will fail its own path fence, and
            // asks for the new route waited behind it, so the ask is owed with no backoff.
            owe(completeAbortedOnly)
            return
        }
        guard permitsRecovery else {
            failures = min(failures + 1, 4)
            holdUntil = now + Self.delaySeconds(afterFailures: failures)
            owe(completeAbortedOnly)
            return
        }
        failures = 0
        holdUntil = 0
        // The task goes on to the store in its own mode. Only a wider ask is still owed.
        if owedCompleteAbortedOnly == false, completeAbortedOnly { return }
        owedCompleteAbortedOnly = nil
    }

    /// The route changed: no backoff applies to the new route, and the path callback that
    /// reported the change makes its own ask.
    public mutating func reset() {
        failures = 0
        holdUntil = 0
        owedCompleteAbortedOnly = nil
        resetSerial &+= 1
    }

    /// True while a decline on the current route is still backing off.
    /// pinned: ChainedSocketReadinessRetryTests.testADeclineHoldsOtherTriggersUntilItIsDue
    public func holds(generation: UInt64, now: TimeInterval) -> Bool {
        self.generation == generation && now < holdUntil
    }

    /// The mode to re-ask in, when an ask is owed and no backoff is running; nil otherwise.
    public func dueRetryIsCompleteAbortedOnly(generation: UInt64, now: TimeInterval) -> Bool? {
        guard self.generation == generation, now >= holdUntil else { return nil }
        return owedCompleteAbortedOnly
    }

    private mutating func adopt(_ generation: UInt64) {
        guard self.generation != generation else { return }
        let serial = resetSerial
        self = .init()
        resetSerial = serial
        self.generation = generation
    }

    private mutating func owe(_ completeAbortedOnly: Bool) {
        owedCompleteAbortedOnly = (owedCompleteAbortedOnly ?? true) && completeAbortedOnly
    }
}
