import Foundation
import LavaSecKit

/// Reserves time for the next configured tier inside one immutable lookup lifetime.
/// Each executor captures its returned lifetime before asynchronous work, so a later
/// tier cannot extend an old connection's deadline. No timer or speculative DNS query is added.
public final class ResolverTierExecutionBudget: @unchecked Sendable {
    private let lock = NSLock()
    private let wholeLifetime: DNSResolutionLifetime
    private let tierSeconds: TimeInterval
    private var deadlines: [DNSResolverTier: MonotonicDeadline] = [:]
    private var currentTier: DNSResolverTier?

    /// Creates a budget owner for one lookup. The production allowance leaves scheduling margin within the two-second fallback target.
    public init(lifetime: DNSResolutionLifetime, tierSeconds: TimeInterval = 1.8) {
        precondition(tierSeconds.isFinite && tierSeconds > 0)
        wholeLifetime = lifetime
        self.tierSeconds = tierSeconds
    }

    /// Starts a tier once. Revisiting it cannot replenish its budget or the whole lookup's budget.
    public func begin(_ tier: DNSResolverTier) {
        lock.withLock {
            if deadlines[tier] == nil {
                let candidate = MonotonicDeadline(after: tierSeconds)
                deadlines[tier] = candidate.instant < wholeLifetime.deadline.instant
                    ? candidate : wholeLifetime.deadline
            }
            currentTier = tier
        }
    }

    /// The stable lifetime an executor must capture before starting its wire operation.
    public var currentLifetime: DNSResolutionLifetime {
        let deadline = lock.withLock {
            currentTier.flatMap { deadlines[$0] } ?? wholeLifetime.deadline
        }
        let whole = wholeLifetime
        return DNSResolutionLifetime(deadline: deadline) { whole.runtimeIsCurrent }
    }

    /// Keeps tier-only pre-send expiry neutral while permitting the next configured tier.
    /// A true latch refusal is never rewritten: the provider supplies its live latch check.
    public func normalizing(
        _ response: DNSTransportResponse, tierLifetime: DNSResolutionLifetime,
        latchIsCurrent: Bool
    ) -> DNSTransportResponse {
        guard response.response == nil, wholeLifetime.isAdmitted,
              tierLifetime.runtimeIsCurrent, tierLifetime.deadline.hasExpired(),
              latchIsCurrent,
              response.outcome == .expiredBeforeSend || response.outcome == .refusedAfterLatchReplaced
        else { return response }
        return DNSTransportResponse(response: nil, outcome: .tierBudgetExpiredBeforeSend,
                                    negotiatedHTTPProtocolName: response.negotiatedHTTPProtocolName)
    }

    /// Applies the same distinction to synchronous plain, Device and tunnelled resolver results.
    public func normalizing(
        _ result: DNSResolutionResult, tierLifetime: DNSResolutionLifetime
    ) -> DNSResolutionResult {
        result.normalizingTierBudgetExpiry(wholeLifetime: wholeLifetime, tierLifetime: tierLifetime)
    }
}
