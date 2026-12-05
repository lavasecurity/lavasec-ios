import Foundation
import LavaSecKit

// DNS-over-HTTPS execution, extracted from PacketTunnelProvider as the first
// `DNSResolvingTransport` module. Owns the URLSession lifecycle plus the DoH3
// preference: every request opts into HTTP/3 (Apple's loader falls back to
// H2/H1 natively) and the negotiated protocol is reported on every response so
// tunnel health and UI surfaces can annotate "DoH3".

/// Thread-safe DNS-over-HTTPS client that owns an ephemeral URLSession and reports negotiated HTTP protocol metadata.
public final class DoHTransport: @unchecked Sendable {
    private let timeoutSeconds: Int
    private let debugLogger: DNSTransportDebugLogger?
    private let protocolClasses: [AnyClass]?
    private let beforeDeadlineSettlement: (@Sendable () -> Void)?
    private let sessionLock = NSLock()
    private var session: URLSession
    private var activeTaskCount = 0
    private var shouldResetWhenIdle = false

    /// Creates an HTTP/3-capable client with request/resource timeouts measured in whole seconds.
    public init(timeoutSeconds: Int, debugLogger: DNSTransportDebugLogger? = nil) {
        self.timeoutSeconds = timeoutSeconds
        self.debugLogger = debugLogger
        self.protocolClasses = nil
        self.beforeDeadlineSettlement = nil
        self.session = Self.makeSession(timeoutSeconds: timeoutSeconds)
    }

    // Test seam for a deterministic progressing/silent HTTP load. Production always uses the
    // system HTTPS loader, TLS verification and its existing connection pool.
    init(timeoutSeconds: Int, protocolClasses: [AnyClass],
         beforeDeadlineSettlement: (@Sendable () -> Void)? = nil) {
        self.timeoutSeconds = timeoutSeconds
        self.debugLogger = nil
        self.protocolClasses = protocolClasses
        self.beforeDeadlineSettlement = beforeDeadlineSettlement
        self.session = Self.makeSession(timeoutSeconds: timeoutSeconds, protocolClasses: protocolClasses)
    }

    /// Replaces the shared session immediately and cancels every task still owned by the previous session.
    public func resetSession() {
        let oldSession: URLSession
        sessionLock.lock()
        oldSession = session
        session = Self.makeSession(timeoutSeconds: timeoutSeconds, protocolClasses: protocolClasses)
        shouldResetWhenIdle = false
        sessionLock.unlock()
        oldSession.invalidateAndCancel()
    }

    /// Schedules session replacement after active tasks finish, or replaces it immediately when already idle.
    public func resetSessionWhenIdle() {
        let oldSession: URLSession?
        sessionLock.lock()
        shouldResetWhenIdle = true
        if activeTaskCount == 0 {
            oldSession = session
            session = Self.makeSession(timeoutSeconds: timeoutSeconds, protocolClasses: protocolClasses)
            shouldResetWhenIdle = false
        } else {
            oldSession = nil
        }
        sessionLock.unlock()
        oldSession?.invalidateAndCancel()
    }

    /// Invalidates the current session and cancels its outstanding requests during tunnel shutdown.
    public func cancel() {
        let sessionToCancel = currentSession()
        sessionToCancel.invalidateAndCancel()
    }

    /// Posts one DNS wire query and asynchronously completes once with validated bytes or a classified transport failure.
    public func resolve(
        _ query: Data,
        endpoint: URL,
        isStillAdmitted: @escaping @Sendable () -> Bool = { true },
        deadline: MonotonicDeadline? = nil,
        completion: @escaping @Sendable (DNSTransportResponse) -> Void
    ) {
        // BEFORE THE TASK EXISTS. The first cut created the task, then cancelled it on a stale
        // latch and called `completion` itself — but cancelling a task completes it too, with a
        // cancellation error, so the same resolution finished TWICE: once refused and once as
        // `.receiveFailed`. The orchestrator would then process one DNS request twice and score
        // the resolver failed for a refusal the device chose (Codex P2, PR #611).
        //
        // There is no queue here — URLSession owns scheduling once `resume()` is called — so this
        // is the only point that is both after the caller's own gates and before anything exists
        // to double-complete. A relatch landing after `resume()` is honestly not stopped; closing
        // that would mean cancelling from the relatch, which reaches into every DNS-only query
        // sharing this session.
        guard !(deadline?.hasExpired() ?? false) else {
            completion(DNSTransportResponse(response: nil, outcome: .expiredBeforeSend))
            return
        }
        guard isStillAdmitted() else {
            completion(DNSTransportResponse(response: nil, outcome: .refusedAfterLatchReplaced))
            return
        }

        let request = DNSOverHTTPSRequest.makePOSTRequest(
            endpoint: endpoint,
            query: query,
            timeoutSeconds: min(TimeInterval(timeoutSeconds), deadline?.remainingSeconds() ?? TimeInterval(timeoutSeconds))
        )

        let taskDeadline = DoHTaskDeadline(deadline: deadline)
        let metricsRecorder = DoHTaskMetricsRecorder(debugLogger: debugLogger,
                                                    noteRequestSent: { taskDeadline.noteRequestSent() })
        let task = beginTaskSession().dataTask(with: request) { data, response, error in
            defer {
                self.finishTask()
            }

            let classified = Self.classifiedResponse(
                data: data,
                response: response,
                error: error,
                originalQuery: query,
                negotiatedHTTPProtocolName: metricsRecorder.recordedProtocolName()
            )
            self.beforeDeadlineSettlement?()
            if let outcome = taskDeadline.finish(response: response, receivedValidReply: {
                classified.response.map { bytes in
                    let kind = DNSFallbackResponse.classify(bytes, matching: query).kind
                    return DNSWireMessage.hasWellFormedResourceRecords(bytes)
                        && kind != .malformed && kind != .mismatched
                } ?? false
            }) {
                completion(DNSTransportResponse(response: nil, outcome: outcome,
                    negotiatedHTTPProtocolName: metricsRecorder.recordedProtocolName()))
                return
            }
            completion(classified)
        }

        // A per-task delegate is the only way a completion-handler task can
        // observe URLSessionTaskTransactionMetrics; metrics are delivered
        // before the completion handler runs.
        task.delegate = metricsRecorder
        taskDeadline.resume(task, isStillAdmitted: isStillAdmitted)
    }

    // Classifies one completed data task into the transport outcome the resolver
    // records: URLSession timeout → .timeout (feeds the health evidence's timeout
    // bucket), transport/loader errors and DNS-payload mismatches → .receiveFailed,
    // non-2xx → .httpStatusFailure, validated body → .success with the original
    // transaction ID restored. Pure (no session state) so the mapping gets executable
    // tests — the dataTask closure above stays thin glue.
    // pinned: DoHResponseClassificationTests.testTimedOutTaskClassifiesAsTimeout
    static func classifiedResponse(
        data: Data?,
        response: URLResponse?,
        error: Error?,
        originalQuery: Data,
        negotiatedHTTPProtocolName: String?
    ) -> DNSTransportResponse {
        if let urlError = error as? URLError, urlError.code == .timedOut {
            return DNSTransportResponse(
                response: nil,
                outcome: .timeout,
                negotiatedHTTPProtocolName: negotiatedHTTPProtocolName
            )
        }

        guard error == nil, let data, let response else {
            return DNSTransportResponse(
                response: nil,
                outcome: .receiveFailed,
                negotiatedHTTPProtocolName: negotiatedHTTPProtocolName
            )
        }

        do {
            let dnsResponse = try DNSOverHTTPSRequest.validatedDNSResponse(
                body: data,
                response: response,
                originalQuery: originalQuery
            )
            return DNSTransportResponse(
                response: dnsResponse,
                outcome: .success,
                negotiatedHTTPProtocolName: negotiatedHTTPProtocolName
            )
        } catch DNSOverHTTPSRequest.Error.httpStatus(_) {
            return DNSTransportResponse(
                response: nil,
                outcome: .httpStatusFailure,
                negotiatedHTTPProtocolName: negotiatedHTTPProtocolName
            )
        } catch {
            return DNSTransportResponse(
                response: nil,
                outcome: .receiveFailed,
                negotiatedHTTPProtocolName: negotiatedHTTPProtocolName
            )
        }
    }

    private func beginTaskSession() -> URLSession {
        sessionLock.lock()
        activeTaskCount += 1
        let currentSession = session
        sessionLock.unlock()
        return currentSession
    }

    private func finishTask() {
        let oldSession: URLSession?
        sessionLock.lock()
        activeTaskCount = max(0, activeTaskCount - 1)
        if activeTaskCount == 0 && shouldResetWhenIdle {
            oldSession = session
            session = Self.makeSession(timeoutSeconds: timeoutSeconds, protocolClasses: protocolClasses)
            shouldResetWhenIdle = false
        } else {
            oldSession = nil
        }
        sessionLock.unlock()
        oldSession?.invalidateAndCancel()
    }

    private func currentSession() -> URLSession {
        sessionLock.lock()
        let currentSession = session
        sessionLock.unlock()
        return currentSession
    }

    private static func makeSession(timeoutSeconds: Int, protocolClasses: [AnyClass]? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        configuration.timeoutIntervalForRequest = TimeInterval(timeoutSeconds)
        configuration.timeoutIntervalForResource = TimeInterval(timeoutSeconds)
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }
}

// URLRequest.timeoutInterval is an inactivity timeout. Progress must not replenish the tier
// or whole-query deadline. The continuous-clock sleeper cancels exactly this task, and only the
// URLSession callback completes it, retaining transport ownership until cancellation settles.
// pinned: DoHTransportDeadlineTests.testProgressingHTTPBodyCannotRenewTheAbsoluteDeadline
private final class DoHTaskDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private let deadline: MonotonicDeadline?
    private var task: URLSessionDataTask?
    private var timer: Task<Void, Never>?
    private var finished = false
    private var expired = false
    private var requestSent = false
    private var localRefusal: DNSTransportOutcome?

    init(deadline: MonotonicDeadline?) { self.deadline = deadline }

    func noteRequestSent() { lock.withLock { requestSent = true } }

    func resume(_ task: URLSessionDataTask, isStillAdmitted: @Sendable () -> Bool) {
        let admitted = isStillAdmitted()
        lock.lock()
        self.task = task
        if deadline?.hasExpired() == true {
            localRefusal = .expiredBeforeSend
        } else if !admitted {
            localRefusal = .refusedAfterLatchReplaced
        }
        if localRefusal != nil {
            lock.unlock()
            // A cancelled suspended task still has one URLSession completion. Do not invoke
            // the caller manually, which would let that callback settle the lookup twice.
            task.cancel()
            return
        }
        if let deadline {
            timer = Task.detached(priority: .utility) { [weak self] in
                do { try await ContinuousClock().sleep(until: deadline.instant) }
                catch { return }
                self?.expire()
            }
        }
        task.resume()
        lock.unlock()
    }

    private func expire() {
        let task = lock.withLock { () -> URLSessionDataTask? in
            guard !finished else { return nil }
            expired = true
            return self.task
        }
        task?.cancel()
    }

    func finish(response: URLResponse?, receivedValidReply: () -> Bool) -> DNSTransportOutcome? {
        lock.withLock {
            finished = true
            timer?.cancel()
            timer = nil
            task = nil
            if let localRefusal { return localRefusal }
            guard expired || deadline?.hasExpired() == true else { return nil }
            // A complete matching DNS reply proves the peer answered even when callback
            // processing runs after the absolute deadline. Do not invent a peer timeout or
            // discard its pooled connection. Withhold client bytes and stop the ladder:
            // the hidden reply could itself be a legitimate negative or explicit block.
            // pinned: DoHTransportDeadlineTests.testCompleteReplyDelayedPastDeadlineIsNotPeerFailureOrClientService
            if receivedValidReply() { return .replyAfterDeadline }
            // Loader metrics/body-send callbacks or an HTTP reply establish a sent request.
            // A deadline consumed entirely in bootstrap/handshake remains an unsent refusal.
            return requestSent || response != nil ? .timeout : .expiredBeforeSend
        }
    }
}

private final class DoHTaskMetricsRecorder: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var negotiatedProtocolName: String?
    private let debugLogger: DNSTransportDebugLogger?
    private let noteRequestSent: @Sendable () -> Void

    init(debugLogger: DNSTransportDebugLogger?, noteRequestSent: @escaping @Sendable () -> Void) {
        self.debugLogger = debugLogger
        self.noteRequestSent = noteRequestSent
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesSent > 0 { noteRequestSent() }
    }

    func recordedProtocolName() -> String? {
        lock.lock()
        defer {
            lock.unlock()
        }
        return negotiatedProtocolName
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        guard let transaction = metrics.transactionMetrics.last else {
            return
        }

        if transaction.requestStartDate != nil { noteRequestSent() }
        if let name = transaction.networkProtocolName {
            lock.lock()
            negotiatedProtocolName = name
            lock.unlock()
        }

        logConnectionHandshakeIfNeeded(transaction)
    }

    // Handshake observation: URLSession reports connect timing only when it
    // actually established a connection for this transaction (reused
    // connections leave the dates nil), so this fires once per fresh
    // connection rather than per query. Emitted only when a logger is injected.
    private func logConnectionHandshakeIfNeeded(_ transaction: URLSessionTaskTransactionMetrics) {
        guard let debugLogger,
              !transaction.isReusedConnection,
              let connectStart = transaction.connectStartDate,
              let connectEnd = transaction.connectEndDate
        else {
            return
        }

        let handshakeMilliseconds = max(0, connectEnd.timeIntervalSince(connectStart) * 1_000)
        debugLogger("dns-doh-connection-ready", [
            "protocol": transaction.networkProtocolName ?? "nil",
            "handshakeMs": "\(Int(handshakeMilliseconds.rounded()))"
        ])
    }
}
