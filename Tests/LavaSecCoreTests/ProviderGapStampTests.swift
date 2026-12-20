import XCTest

@testable import LavaSecKit

final class ProviderGapStampTests: XCTestCase {
    func testAwakeTimeIsReportedOnlyWhenTheUptimeReadingsAreComparable() {
        let stamp = ProviderGapStamp(wallSeconds: 1_000, uptimeSeconds: 500, reason: "changeMode(surrender)",
            bootID: "a")

        // 2026-12-20 field export: 661 s between a surrender and the next start. A phone that
        // slept through all but 12 s of it was exposed for 12 s, not eleven minutes.
        let slept = stamp.closed(nowWallSeconds: 1_661, nowUptimeSeconds: 512, nowBootID: "a")
        XCTAssertEqual(slept.gapMilliseconds, 661_000)
        XCTAssertEqual(slept.awakeMilliseconds, 12_000)

        let awake = stamp.closed(nowWallSeconds: 1_661, nowUptimeSeconds: 1_161, nowBootID: "a")
        XCTAssertEqual(awake.awakeMilliseconds, 661_000)

        // A reboot restarts uptime, and a large forward uptime with a small wall gap means the
        // wall clock stepped. Neither can be read as awake time.
        XCTAssertNil(stamp.closed(nowWallSeconds: 1_661, nowUptimeSeconds: 40, nowBootID: "a").awakeMilliseconds)
        XCTAssertNil(stamp.closed(nowWallSeconds: 1_010, nowUptimeSeconds: 900, nowBootID: "a").awakeMilliseconds)

        // A reboot whose new uptime has already passed the stamped one looks comparable by the
        // numbers alone; only the boot identifier tells the two readings apart. An unknown
        // boot on either side is not a match.
        XCTAssertNil(stamp.closed(nowWallSeconds: 1_661, nowUptimeSeconds: 512, nowBootID: "b").awakeMilliseconds)
        XCTAssertNil(stamp.closed(nowWallSeconds: 1_661, nowUptimeSeconds: 512, nowBootID: nil).awakeMilliseconds)
        let unknown = ProviderGapStamp(wallSeconds: 1_000, uptimeSeconds: 500, reason: "x", bootID: nil)
        XCTAssertNil(unknown.closed(nowWallSeconds: 1_661, nowUptimeSeconds: 512, nowBootID: nil).awakeMilliseconds)
        XCTAssertEqual(
            unknown.closed(nowWallSeconds: 1_661, nowUptimeSeconds: 512, nowBootID: nil).gapMilliseconds, 661_000)

        let steppedBack = stamp.closed(nowWallSeconds: 900, nowUptimeSeconds: 505, nowBootID: "a")
        XCTAssertEqual(steppedBack.gapMilliseconds, 0)
        XCTAssertEqual(steppedBack.awakeMilliseconds, 5_000)
    }

    func testTheStoredFormRoundTripsAndRejectsMalformedValues() {
        let stamp = ProviderGapStamp(wallSeconds: 1_700_000_000.5, uptimeSeconds: 42.25, reason: "restart(wedge)",
            bootID: "a")
        XCTAssertEqual(ProviderGapStamp(storedValue: stamp.storedValue), stamp)
        let bootless = ProviderGapStamp(wallSeconds: 10, uptimeSeconds: 1, reason: "x", bootID: nil)
        XCTAssertEqual(ProviderGapStamp(storedValue: bootless.storedValue), bootless)
        XCTAssertNil(ProviderGapStamp(storedValue: nil))
        XCTAssertNil(ProviderGapStamp(storedValue: "restart(wedge)"))
        XCTAssertNil(ProviderGapStamp(storedValue: ["wall": 0.0, "uptime": 1.0, "reason": "x"] as [String: Any]))
        XCTAssertNil(ProviderGapStamp(storedValue: ["wall": 10.0, "uptime": 1.0] as [String: Any]))
    }
}
