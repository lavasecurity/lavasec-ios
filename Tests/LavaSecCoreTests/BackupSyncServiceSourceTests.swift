import XCTest

final class BackupSyncServiceSourceTests: XCTestCase {
    func testFilesReplaceAutomaticWritesAndNeverPersistSecrets() throws {
        let model = try readAppViewModelSource()
        XCTAssertFalse(model.contains("backup.scheduleAutomaticBackupAfterConfigurationChange()"))
        let source = try readSource(.backupController)
        XCTAssertFalse(source.contains("saveDeviceSecret("))
        XCTAssertFalse(source.contains("backupEnvelopeStore"))
        XCTAssertTrue(source.contains(".completeFileProtection"))
        XCTAssertTrue(source.contains("defer { try? FileManager.default.removeItem(at: url) }"))
        XCTAssertTrue(source.contains("stopAccessingSecurityScopedResource()"))
        XCTAssertTrue(source.contains("try await picker.select"))
    }
}
