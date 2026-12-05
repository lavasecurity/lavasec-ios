import Foundation
import XCTest
@testable import LavaSecKit

final class DeviceDNSCaptureProvenanceTests: XCTestCase {
    private let captureTime = Date(timeIntervalSince1970: 1_000)

    func testMissingOrMaskedCaptureNeverEstablishesOwnership() {
        var provenance = DeviceDNSCaptureProvenance()
        XCTAssertNil(provenance.captureEpoch)
        XCTAssertNil(provenance.capturedAt)
        XCTAssertFalse(provenance.isCurrent(pathEpoch: 0))
        provenance.recordCapture(hasUsableAddresses: false, pathEpoch: 0, awaitingInitialPath: true, now: captureTime)
        provenance.observePath(epoch: 1, isInitialObservation: true, isSatisfied: true)
        XCTAssertNil(provenance.captureEpoch)
        XCTAssertNil(provenance.capturedAt)
        XCTAssertFalse(provenance.awaitingInitialPath)
        XCTAssertFalse(provenance.isCurrent(pathEpoch: 1))
    }

    func testColdPreSettingsCaptureBindsOnceToInitialSatisfiedPath() {
        var provenance = DeviceDNSCaptureProvenance()
        provenance.recordCapture(hasUsableAddresses: true, pathEpoch: 0, awaitingInitialPath: true, now: captureTime)
        XCTAssertTrue(provenance.awaitingInitialPath)
        XCTAssertFalse(provenance.isCurrent(pathEpoch: 0))
        provenance.observePath(epoch: 1, isInitialObservation: true, isSatisfied: true)
        XCTAssertFalse(provenance.awaitingInitialPath)
        XCTAssertEqual(provenance.captureEpoch, 1)
        XCTAssertEqual(provenance.capturedAt, captureTime)
        XCTAssertTrue(provenance.isCurrent(pathEpoch: 1))
    }

    func testLaterPathChangesAndMaskedWakeReadsCannotRebindStartupCapture() {
        var provenance = DeviceDNSCaptureProvenance()
        provenance.recordCapture(hasUsableAddresses: true, pathEpoch: 0, awaitingInitialPath: true, now: captureTime)
        provenance.observePath(epoch: 1, isInitialObservation: true, isSatisfied: true)
        provenance.observePath(epoch: 2, isInitialObservation: false, isSatisfied: true)
        provenance.recordCapture(hasUsableAddresses: false, pathEpoch: 2, awaitingInitialPath: true,
                                 now: captureTime.addingTimeInterval(60))
        provenance.observePath(epoch: 3, isInitialObservation: true, isSatisfied: true)
        XCTAssertEqual(provenance.captureEpoch, 1)
        XCTAssertEqual(provenance.capturedAt, captureTime)
        XCTAssertFalse(provenance.awaitingInitialPath)
        XCTAssertFalse(provenance.isCurrent(pathEpoch: 2))
        XCTAssertFalse(provenance.isCurrent(pathEpoch: 3))
    }

    func testUnsatisfiedInitialObservationCannotAuthorizeLaterNetworkBinding() {
        var provenance = DeviceDNSCaptureProvenance()
        provenance.recordCapture(hasUsableAddresses: true, pathEpoch: 0, awaitingInitialPath: true, now: captureTime)
        provenance.observePath(epoch: 1, isInitialObservation: true, isSatisfied: false)
        provenance.observePath(epoch: 2, isInitialObservation: false, isSatisfied: true)
        XCTAssertEqual(provenance.captureEpoch, 0)
        XCTAssertFalse(provenance.awaitingInitialPath)
        XCTAssertFalse(provenance.isCurrent(pathEpoch: 2))
    }

    func testUsableFreshCaptureOnObservedPathReplacesStaleOwnership() {
        var provenance = DeviceDNSCaptureProvenance()
        provenance.observePath(epoch: 1, isInitialObservation: true, isSatisfied: true)
        provenance.recordCapture(hasUsableAddresses: true, pathEpoch: 1, awaitingInitialPath: false, now: captureTime)
        provenance.observePath(epoch: 2, isInitialObservation: false, isSatisfied: true)
        XCTAssertFalse(provenance.isCurrent(pathEpoch: 2))
        let freshTime = captureTime.addingTimeInterval(60)
        provenance.recordCapture(hasUsableAddresses: true, pathEpoch: 2, awaitingInitialPath: false, now: freshTime)
        XCTAssertEqual(provenance.captureEpoch, 2)
        XCTAssertEqual(provenance.capturedAt, freshTime)
        XCTAssertTrue(provenance.isCurrent(pathEpoch: 2))
    }

    func testStartupFlagCannotBeRearmedAfterAnyObservedPath() {
        var provenance = DeviceDNSCaptureProvenance()
        provenance.observePath(epoch: 1, isInitialObservation: true, isSatisfied: true)
        provenance.recordCapture(hasUsableAddresses: true, pathEpoch: 1, awaitingInitialPath: true, now: captureTime)
        XCTAssertFalse(provenance.awaitingInitialPath)
        provenance.observePath(epoch: 2, isInitialObservation: true, isSatisfied: true)
        XCTAssertEqual(provenance.captureEpoch, 1)
        XCTAssertFalse(provenance.isCurrent(pathEpoch: 2))
    }

    func testWallTimeCannotInvalidateOrRefreshNetworkOwnership() {
        var provenance = DeviceDNSCaptureProvenance()
        provenance.recordCapture(hasUsableAddresses: true, pathEpoch: 4, awaitingInitialPath: false, now: captureTime)
        XCTAssertTrue(provenance.isCurrent(pathEpoch: 4))
        provenance.recordCapture(hasUsableAddresses: false, pathEpoch: 5, awaitingInitialPath: false,
                                 now: captureTime.addingTimeInterval(86_400))
        XCTAssertEqual(provenance.capturedAt, captureTime)
        XCTAssertTrue(provenance.isCurrent(pathEpoch: 4))
        XCTAssertFalse(provenance.isCurrent(pathEpoch: 5))
    }

    func testAnotherDeliveredPathCannotReuseCaptureEvenWhenWiFiInterfaceIsUnchanged() {
        var provenance = DeviceDNSCaptureProvenance()
        provenance.recordCapture(hasUsableAddresses: true, pathEpoch: 0, awaitingInitialPath: true, now: captureTime)
        provenance.observePath(epoch: 1, isInitialObservation: true, isSatisfied: true)
        XCTAssertTrue(provenance.isCurrent(pathEpoch: 1))
        // The provider advances fallback's epoch for every delivered NWPath. Identical
        // interface indexes and Wi-Fi status do not establish network ownership.
        provenance.observePath(epoch: 2, isInitialObservation: false, isSatisfied: true)
        XCTAssertFalse(provenance.isCurrent(pathEpoch: 2))
        provenance.recordCapture(hasUsableAddresses: false, pathEpoch: 2, awaitingInitialPath: false, now: captureTime)
        XCTAssertFalse(provenance.isCurrent(pathEpoch: 2))
        provenance.recordCapture(hasUsableAddresses: true, pathEpoch: 2, awaitingInitialPath: false, now: captureTime)
        XCTAssertTrue(provenance.isCurrent(pathEpoch: 2))
    }
}
