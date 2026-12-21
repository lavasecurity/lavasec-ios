#!/usr/bin/env python3
"""Run upgrade cleanup against a fake Keychain. Preserve legacy offline recovery data."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / 'LavaSecApp/AccountSessionKeychainStore.swift').read_text()
source = source[source.index('enum LegacyAccountCleanup'):]
fixture = r'''
import Foundation
enum AccountSessionKeychainStoreError: Error {
    case unexpectedItemData
    case unhandledStatus(Int32)
}
struct GenericKeychainStore {
    let service: String
    let unexpectedItemData: AccountSessionKeychainStoreError
    let unhandledStatus: (Int32) -> AccountSessionKeychainStoreError
    static var removed = [String]()
    static var locked = true
    func delete(account: String) throws {
        if service == "auth" {
            precondition(account == "OAuth")
            Self.removed.append("auth/OAuth")
            return
        }
        precondition(service == "com.lavasec.account-session")
        if Self.locked && account == "supabase-session-apple" { throw unexpectedItemData }
        Self.removed.append(account)
    }
}
@main struct Upgrade {
    static func main() {
        LegacyAccountCleanup.retireSessions()
        precondition(GenericKeychainStore.removed == ["supabase-session", "supabase-session-google", "auth/OAuth"])
        GenericKeychainStore.locked = false
        GenericKeychainStore.removed.removeAll()
        LegacyAccountCleanup.retireSessions()
        precondition(GenericKeychainStore.removed == ["supabase-session", "supabase-session-apple", "supabase-session-google", "auth/OAuth"])
        print("Upgrade removes only the three legacy sessions and the provider session and retries after a locked item")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='lava-upgrade-') as directory:
    swift = Path(directory) / 'Cleanup.swift'
    swift.write_text(fixture + source)
    subprocess.run(['swiftc', '-parse-as-library', str(swift), '-o', str(swift.with_suffix(''))], check=True)
    subprocess.run([str(swift.with_suffix(''))], check=True)

# The upgrade, setup and local restore paths replace the old remote deletion harness.
for test in ['NativeBackupLifecycleTests.py', 'NativeBackupSetupConsentTests.py']:
    subprocess.run(['python3', str(root / 'Tests' / test)], check=True)
