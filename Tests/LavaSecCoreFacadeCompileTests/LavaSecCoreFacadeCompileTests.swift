import LavaSecCore
import Foundation
import XCTest

final class LavaSecCoreFacadeCompileTests: XCTestCase {
    func testDNSQuestionExposesNumericTypeAcrossTheModuleBoundary() throws {
        let query = Data([0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0,
                          7] + Array("example".utf8) + [3] + Array("com".utf8) + [0, 0, 255, 0, 1])
        XCTAssertEqual(try DNSMessage.parseQuestion(from: query).rawRecordType, 255)
    }

    func testFacadeReexportsEveryRealLayer() {
        let layerTypes: [Any.Type] = [
            AppConfiguration.self,
            PinnedPublicHTTPSFetcher.self,
            DNSMessage.self,
            BlocklistParser.self,
            GuardianMascotAnimationPlan.self,
            EncryptedBackupState.self,
        ]

        XCTAssertEqual(layerTypes.count, 6)
    }
}
