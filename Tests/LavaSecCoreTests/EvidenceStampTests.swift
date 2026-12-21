import XCTest

@testable import LavaSecKit

final class EvidenceStampTests: XCTestCase {
    func testAStampIsCurrentOnlyWhileBothCountersHold() {
        let stamp = EvidenceStamp(lifecycle: 7, pathEpoch: 40)
        XCTAssertTrue(stamp.isCurrent(against: EvidenceStamp(lifecycle: 7, pathEpoch: 40)))
        XCTAssertNil(stamp.staleness(against: stamp))

        // A path callback during a slow Keychain write: same lifecycle, the network moved on.
        XCTAssertEqual(stamp.staleness(against: EvidenceStamp(lifecycle: 7, pathEpoch: 41)), .path)
        // A restart: the new lifecycle's epochs restart too and can collide by value.
        XCTAssertEqual(stamp.staleness(against: EvidenceStamp(lifecycle: 8, pathEpoch: 40)), .lifecycle)
        XCTAssertEqual(stamp.staleness(against: EvidenceStamp(lifecycle: 8, pathEpoch: 3)), .lifecycle)
        // Counters only advance, but an older live value is still not this stamp.
        XCTAssertFalse(stamp.isCurrent(against: EvidenceStamp(lifecycle: 7, pathEpoch: 39)))
    }
}
