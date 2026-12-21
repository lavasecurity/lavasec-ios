import XCTest

final class BackupRestoreSourceTests: XCTestCase {
    func testDNSConsentUsesThePlainFormSwitchAndNativeAuthoritativeCommand() throws {
        let source = try readSource(.reactNativeAccountBackupFlow)
        XCTAssertTrue(source.contains("<FlowConsentToggle testID=\"backup.restore.consent\""))
        XCTAssertTrue(source.contains("labelColor={labelColor} disabled={s.busy} onChange={value=>command({action:'restore.consent',value})}"))
        XCTAssertFalse(source.contains("<Toggle title=\"I confirm these DNS changes\""))
    }

    func testRecoveryModeUsesPasteToWordSlots() throws {
        let source = try readSource(.reactNativeBackupCredentials)
        XCTAssertTrue(source.contains("Paste full phrase"))
        XCTAssertTrue(source.contains("ForEach(0..<BackupRecoveryPhrase.wordCount"))
        let restore = try readSource(.backupRestoreView)
        XCTAssertTrue(restore.contains("var recoveryWords: [String] { recoveryInput.words }"))
        XCTAssertTrue(restore.contains("recoveryInput.setPastedPhrase(value)"))
    }

    func testMatchingPasskeyComesFirstAndRecoveryIsAlwaysAvailable() throws {
        let restore = try readSource(.backupRestoreView)
        XCTAssertTrue(restore.contains("file.passkey == nil ? [.recoveryCode] : [.passkey, .recoveryCode]"))
        XCTAssertTrue(restore.contains("mode = methods[0]"))
        let controller = try readSource(.backupController)
        XCTAssertTrue(controller.contains("try file.unlock(prfOutput: output)"))
        XCTAssertTrue(controller.contains("try file.unlock(phrase: secret)"))
        XCTAssertTrue(controller.contains("saltInput: credential.salt"))
    }

    func testRestoreShowsStatusIndicatorPanelInsteadOfMessageLine() throws {
        let source = try readSource(.reactNativeAccountBackupFlow)
        XCTAssertTrue(source.contains("s.status&&<Info title={s.status.title}"))
        XCTAssertTrue(try readSource(.backupRestoreView).contains("Restore cancelled"))
        XCTAssertTrue(try readSource(.backupRestoreView).contains("Restore failed"))
    }

    func testRecoveryEntryUsesTextInputScaffoldWithSpaceToAdvance() throws {
        let source = try readSource(.reactNativeBackupCredentials)
        XCTAssertTrue(source.contains("LavaTextInputPanel"))
        XCTAssertTrue(source.contains("LavaTextEditorInputRow("))
        XCTAssertTrue(source.contains("@FocusState private var focusedWord: Int?"))
        XCTAssertTrue(source.contains(".focused($focusedField, equals: fieldIndex)"))
        XCTAssertTrue(source.contains("replacingOccurrences(of: \" \", with: \"\")"))
    }

    func testRestoreCancellationIsDistinctFromFailure() throws {
        let source = try readSource(.backupRestoreView)

        XCTAssertTrue(source.contains("if let passkeyError = error as? BackupPasskeyError, case .canceled = passkeyError"))
        XCTAssertTrue(source.contains("return .cancelled"))
    }

    func testWrongRecoveryPhraseUsesFriendlyMessage() throws {
        let source = try readSource(.backupController)

        XCTAssertTrue(source.contains("case invalidRecoveryPhrase"))
        XCTAssertTrue(source.contains("That recovery phrase did not unlock this backup. Check the words and try again."))
        XCTAssertTrue(source.contains("throw EncryptedBackupError.invalidRecoveryPhrase"))
    }

    func testRestoreFlowIsFullSheetWithFooterAction() throws {
        let source = try readSource(.reactNativeAccountBackupFlow)
        XCTAssertTrue(source.contains("<FlowSheet footer={action(s.busy?'Restoring':s.review?'Restore Backup':'Review Backup'"))
        XCTAssertFalse(try readSource(.backupRestoreView).contains("struct BackupRestoreView: View"))
    }

}
