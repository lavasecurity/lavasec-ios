import XCTest
@testable import LavaSecNetworking

final class InternetPathProbeTests: XCTestCase {
    func testOnlyCompleteSuccessfulHTTPHeadersQualifyAfterTLS() {
        for status in [200, 204, 301, 302] {
            XCTAssertTrue(InternetPathProbe.acceptsResponseHeader(Data("HTTP/1.1 \(status) OK\r\n\r\n".utf8)))
        }
        for response in ["", "<html>Sign in</html>", "HTTP/1.1 200 OK\r\n",
                         "HTTP/1.1 500 Failed\r\n\r\n", "HTTP/1.1 100 Continue\r\n\r\n",
                         "HTTP/2 200 OK\r\n\r\n", "HTTP/1.1 0200 OK\r\n\r\n",
                         "HTTP/1.1 200 OK\r\nX: " + String(repeating: "x", count: 4096) + "\r\n\r\n"] {
            XCTAssertFalse(InternetPathProbe.acceptsResponseHeader(Data(response.utf8)))
        }
    }
}
