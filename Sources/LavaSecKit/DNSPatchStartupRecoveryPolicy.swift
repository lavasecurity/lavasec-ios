import Foundation

/// Owns one DNS-profile preparation incident across provider replacements. Quiet waiting
/// replaces repeated failed starts; only the install policy can authorize capture routes.
public struct DNSPatchStartupRecoveryPolicy: Sendable {
    /// Provider-owned pacing only. No endpoint, network identity or routing authority is stored.
    public struct Record: Codable, Equatable, Sendable {
        /// Boot domain for all continuous-clock timestamps.
        public let bootSessionID: String
        /// Explicit Guard retry generation; automatic replacements retain this value.
        public let retryGeneration: UInt64
        /// Saturating failed-evaluation count. Zero also records a reserved first attempt.
        public let failures: Int
        /// Last ledger update, including a reservation before evaluation starts.
        public let failedAt: TimeInterval
        /// Earliest time another evaluation may begin, even after process replacement.
        public let retryAt: TimeInterval
        /// Original incident boundary; absent in the previous pacing-only schema.
        public let incidentStartedAt: TimeInterval?
    }

    /// Active recovery window; expiry enters quiet waiting, never fails the provider start.
    public static let startupBudget: TimeInterval = 45
    /// Quiet evaluation interval. Each evaluation retains its independent five-second bound.
    public static let maximumDelay: TimeInterval = 30
    private let bootSessionID: String
    private let retryGeneration: UInt64
    private let startedAt: TimeInterval
    /// Pacing to persist before evaluation and after its result.
    public private(set) var record: Record?

    /// Explicit retry or a new boot starts an incident; automatic replacements keep its budget.
    public init(bootSessionID: String, retryGeneration: UInt64, now: TimeInterval, record: Record?) {
        self.bootSessionID = bootSessionID
        self.retryGeneration = retryGeneration
        if let record, !bootSessionID.isEmpty, record.bootSessionID == bootSessionID,
           record.retryGeneration == retryGeneration, (0...5).contains(record.failures),
           record.failedAt.isFinite, record.retryAt.isFinite,
           now >= record.failedAt,
           (0...(Self.maximumDelay + DNSPatchInitialDiscoveryPolicy.timeoutSeconds)).contains(record.retryAt - record.failedAt),
           (record.incidentStartedAt ?? record.failedAt).isFinite,
           (record.incidentStartedAt ?? record.failedAt) >= 0,
           (record.incidentStartedAt ?? record.failedAt) <= record.failedAt {
            self.record = record
        }
        self.startedAt = self.record.map { $0.incidentStartedAt ?? $0.failedAt } ?? now
    }

    /// The same incident remains blocked across sleeps and automatic provider replacement.
    public func isWaitingForPath(now: TimeInterval) -> Bool {
        (record?.failures ?? 0) >= 4 || now - startedAt >= Self.startupBudget
    }

    /// Nil means an invalid clock, not an exhausted recovery budget.
    public func nextAttemptDelay(now: TimeInterval) -> TimeInterval? {
        guard now.isFinite, startedAt.isFinite, now >= startedAt else { return nil }
        return max(0, (record?.retryAt ?? now) - now)
    }

    /// Reserve before starting work so a process replacement cannot repeatedly mint free attempts.
    public mutating func reserveAttempt(now: TimeInterval) {
        record = makeRecord(failures: record?.failures ?? 0, now: now,
            delay: DNSPatchInitialDiscoveryPolicy.timeoutSeconds + retryDelay(failures: (record?.failures ?? 0) + 1, now: now))
    }

    /// A meaningful path transition may expedite a quiet wait, never an in-flight evaluation.
    /// Keep the last attempt's five-second floor and the original incident budget.
    public mutating func pathChanged(now: TimeInterval) {
        guard let record, now.isFinite, now >= record.failedAt else { return }
        self.record = .init(bootSessionID: record.bootSessionID, retryGeneration: record.retryGeneration,
            failures: record.failures, failedAt: record.failedAt,
            retryAt: min(record.retryAt, max(now, record.failedAt + DNSPatchInitialDiscoveryPolicy.timeoutSeconds)),
            incidentStartedAt: startedAt)
    }

    /// Records an actual failure without treating that failure as a whole-provider restart request.
    public mutating func failed(now: TimeInterval) {
        let failures = min((record?.failures ?? 0) + 1, 5)
        record = makeRecord(failures: failures, now: now, delay: retryDelay(failures: failures, now: now))
    }

    private func retryDelay(failures: Int, now: TimeInterval) -> TimeInterval {
        if failures >= 4 || now - startedAt >= Self.startupBudget { return Self.maximumDelay }
        return [2.0, 5, 10][max(0, failures - 1)]
    }

    private func makeRecord(failures: Int, now: TimeInterval, delay: TimeInterval) -> Record {
        .init(bootSessionID: bootSessionID, retryGeneration: retryGeneration,
            failures: failures, failedAt: now, retryAt: now + delay, incidentStartedAt: startedAt)
    }
}
