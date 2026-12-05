import Foundation
import XCTest
@testable import LavaSecDNS
import LavaSecKit

final class DoHTransportDeadlineTests: XCTestCase {
    func testCompleteReplyDelayedPastDeadlineIsNotPeerFailureOrClientService() throws {
        let responseReceived = expectation(description: "complete HTTP/DNS reply was received")
        let done = expectation(description: "one delayed classification completion")
        done.assertForOverFulfill = true
        let releaseCallback = DispatchSemaphore(value: 0)
        let deadline = MonotonicDeadline(after: 1)
        let transport = DoHTransport(timeoutSeconds: 10, protocolClasses: [DeadlineDoHURLProtocol.self],
            beforeDeadlineSettlement: {
                responseReceived.fulfill()
                releaseCallback.wait()
            })
        defer { transport.cancel(); releaseCallback.signal() }
        let results = DoHDeadlineResults()
        transport.resolve(DNSResolverSmokeProbe.query(), endpoint: Self.endpoint("fast"), deadline: deadline) { response in
            results.append(response)
            done.fulfill()
        }
        wait(for: [responseReceived], timeout: 1)
        XCTAssertFalse(deadline.hasExpired(), "the fixture completed before the reserved tier deadline")
        DispatchQueue.global().asyncAfter(deadline: .now() + deadline.remainingSeconds() + 0.1) {
            releaseCallback.signal()
        }
        wait(for: [done], timeout: 2)
        let response = try XCTUnwrap(results.responses.first)
        XCTAssertNil(response.response, "a spent tier must not deliver out-of-budget client bytes")
        XCTAssertEqual(response.outcome, .replyAfterDeadline)
        XCTAssertFalse(response.outcome.isTransportFailureEvidence,
                       "callback delay cannot condemn a peer whose complete valid response already arrived")
        XCTAssertNotEqual(response.outcome, .expiredBeforeSend, "the valid response proves a request reached the wire")
        XCTAssertEqual(results.responses.count, 1)
    }

    func testProgressingHTTPBodyCannotRenewTheAbsoluteDeadline() throws {
        let transport = DoHTransport(timeoutSeconds: 10, protocolClasses: [DeadlineDoHURLProtocol.self])
        defer { transport.cancel() }
        let done = expectation(description: "one cancelled task completion")
        done.assertForOverFulfill = true
        let results = DoHDeadlineResults()
        let began = ContinuousClock().now
        transport.resolve(DNSResolverSmokeProbe.query(), endpoint: Self.endpoint("trickle"),
            deadline: MonotonicDeadline(after: 0.15)) { response in
                results.append(response)
                done.fulfill()
            }
        wait(for: [done], timeout: 1)
        XCTAssertLessThan(began.duration(to: ContinuousClock().now), .seconds(0.8))
        let response = try XCTUnwrap(results.responses.first)
        XCTAssertEqual(response.outcome, .timeout, "HTTP headers/body prove this request reached the loader's peer")
        XCTAssertNil(response.response)
        // The scripted body would finish after ~0.9 s if progress replenished the deadline.
        // Give a late callback that full window to prove it cannot complete the query twice.
        let settled = expectation(description: "cancelled body stays settled")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.9) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
        XCTAssertEqual(results.responses.count, 1)
    }

    func testDeadlineConsumedWithoutSendingRemainsNeutral() throws {
        let transport = DoHTransport(timeoutSeconds: 10, protocolClasses: [DeadlineDoHURLProtocol.self])
        defer { transport.cancel() }
        let done = expectation(description: "unsent handshake stops")
        done.assertForOverFulfill = true
        let results = DoHDeadlineResults()
        transport.resolve(DNSResolverSmokeProbe.query(), endpoint: Self.endpoint("silent"),
            deadline: MonotonicDeadline(after: 0.1)) { response in
                results.append(response)
                done.fulfill()
            }
        wait(for: [done], timeout: 1)
        let response = try XCTUnwrap(results.responses.first)
        XCTAssertEqual(response.outcome, .expiredBeforeSend)
        XCTAssertFalse(response.outcome.isTransportFailureEvidence)
        XCTAssertEqual(results.responses.count, 1)
    }

    func testRefusalBetweenTaskCreationAndResumeCompletesOnlyOnceWithoutSending() throws {
        let transport = DoHTransport(timeoutSeconds: 10, protocolClasses: [DeadlineDoHURLProtocol.self])
        defer { transport.cancel() }
        let admission = DoHAdmissionSequence()
        let done = expectation(description: "suspended cancelled task completes once")
        done.assertForOverFulfill = true
        let results = DoHDeadlineResults()
        transport.resolve(DNSResolverSmokeProbe.query(), endpoint: Self.endpoint("must-not-start"),
            isStillAdmitted: { admission.isAdmitted() }, deadline: MonotonicDeadline(after: 1)) { response in
                results.append(response)
                done.fulfill()
            }
        wait(for: [done], timeout: 1)
        XCTAssertEqual(results.responses.first?.outcome, .refusedAfterLatchReplaced)
        XCTAssertEqual(results.responses.count, 1)
    }

    func testSuccessfulTaskCancelsItsDeadlineWithoutAffectingAnotherTask() throws {
        let transport = DoHTransport(timeoutSeconds: 10, protocolClasses: [DeadlineDoHURLProtocol.self])
        defer { transport.cancel() }
        let done = expectation(description: "two independent tasks complete")
        done.expectedFulfillmentCount = 2
        done.assertForOverFulfill = true
        let results = DoHDeadlineResults()
        // The second task stays active past the first task's deadline. A single delayed
        // delivery keeps this independence check insensitive to missed timer ticks on a busy host.
        for (path, seconds) in [("fast", 1.0), ("delayed", 10.0)] {
            transport.resolve(DNSResolverSmokeProbe.query(), endpoint: Self.endpoint(path),
                deadline: MonotonicDeadline(after: seconds)) { response in
                    results.append(response)
                    done.fulfill()
                }
        }
        wait(for: [done], timeout: 12)
        XCTAssertEqual(results.responses.map(\.outcome), [.success, .success])
        XCTAssertTrue(results.responses.allSatisfy { $0.response != nil })
    }

    private static func endpoint(_ path: String) -> URL {
        URL(string: "https://deadline.example/\(path)")!
    }
}

private final class DoHDeadlineResults: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [DNSTransportResponse] = []
    var responses: [DNSTransportResponse] { lock.withLock { values } }
    func append(_ response: DNSTransportResponse) { lock.withLock { values.append(response) } }
}

private final class DoHAdmissionSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    func isAdmitted() -> Bool { lock.withLock { calls += 1; return calls == 1 } }
}

// Per-instance script state lives on its own serial queue; no static handlers or global network
// hooks are shared with parallel tests. A progressing reply keeps URLSession's inactivity timeout
// satisfied until the transport's independent continuous deadline cancels this exact task.
private final class DeadlineDoHURLProtocol: URLProtocol, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.lavasec.tests.doh-deadline")
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var chunks: [UInt8] = []
    private var nextByte = 0

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "deadline.example"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        queue.async { [self] in
            guard !stopped, let url = request.url else { return }
            if url.path == "/must-not-start" {
                XCTFail("A refused task reached its loader")
                return
            }
            if url.path == "/silent" { return }
            var body = DNSResolverSmokeProbe.query(transactionID: 0)
            body[2] = 0x81
            body[3] = 0x80
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/dns-message", "Content-Length": "\(body.count)"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if url.path == "/fast" {
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            if url.path == "/delayed" {
                let packet = body
                queue.asyncAfter(deadline: .now() + 1.25) { [self] in
                    guard !stopped else { return }
                    client?.urlProtocol(self, didLoad: packet)
                    client?.urlProtocolDidFinishLoading(self)
                }
                return
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            self.timer = timer
            chunks = [UInt8](body)
            nextByte = 0
            timer.schedule(deadline: .now(), repeating: .milliseconds(30))
            timer.setEventHandler { [weak self] in
                guard let self, !self.stopped else { return }
                if self.nextByte == self.chunks.count {
                    self.timer?.cancel()
                    self.timer = nil
                    self.client?.urlProtocolDidFinishLoading(self)
                    return
                }
                self.client?.urlProtocol(self, didLoad: Data([self.chunks[self.nextByte]]))
                self.nextByte += 1
            }
            timer.resume()
        }
    }

    override func stopLoading() {
        queue.async { [self] in
            stopped = true
            timer?.cancel()
            timer = nil
        }
    }
}
