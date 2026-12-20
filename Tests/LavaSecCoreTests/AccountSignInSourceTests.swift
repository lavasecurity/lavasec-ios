import XCTest

final class AccountSignInSourceTests: XCTestCase {
    func testFileBackupHasNoSignInOrRemoteCommands() throws {
        let bridge = try readSource(.reactNativeAppBridge)
        let backup = try readSource(.backupController)
        for old in ["account.apple", "account.google", "account.signOut", "account.delete", "backup.refresh", "backup.now", "backup.disable", "backup.delete"] {
            XCTAssertFalse(bridge.contains(old), old)
        }
        for remote in ["Supabase", "URLSession", "BackupSyncService", "currentBackupSession", "serverRecoveryShare"] {
            XCTAssertFalse(backup.contains(remote), remote)
        }
        XCTAssertTrue(bridge.contains("model.backup.chooseFile()"))
        XCTAssertTrue(backup.contains("PortableBackupFile.seal("))
        XCTAssertTrue(backup.contains("PortableBackupFile.read(from:"))
    }

    func testNativeDisabledRowsRemainReadable() throws {
        let style = try sourceBlock(in: readSource(.lavaScaffold),
            startingAt: "struct LavaCondensedRowButtonStyle: ButtonStyle",
            endingBefore: "struct LavaPlainCard<Content: View>: View")
        XCTAssertTrue(style.contains("@Environment(\\.isEnabled) private var isEnabled"))
        XCTAssertTrue(style.contains(".opacity(isEnabled && configuration.isPressed ? 0.6 : 1)"))
        XCTAssertTrue((try readSource(.reactNativeCustomEntryScreen)).contains("<ListRow title=\"Upgrade\""))
    }

}
