import Foundation
import LavaSecKit
import LavaSecAppServices
import Security

enum AccountSessionKeychainStoreError: Error, LocalizedError, Sendable {
    case unexpectedItemData
    case unhandledStatus(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unexpectedItemData:
            "The saved account session could not be read.".lavaLocalized
        case .unhandledStatus(let status):
            "Keychain returned status %@.".lavaLocalizedFormat(String(status))
        }
    }
}

/// Upgraded installations may still have provider sessions. Remove only those
/// specific records after protected data is available. Never delete the last
/// encrypted snapshot or its unlock material as a side effect of an upgrade.
enum LegacyAccountCleanup {
    static func retireSessions() {
        let keychain = GenericKeychainStore(
            service: "com.lavasec.account-session",
            unexpectedItemData: AccountSessionKeychainStoreError.unexpectedItemData,
            unhandledStatus: AccountSessionKeychainStoreError.unhandledStatus
        )
        for name in ["supabase-session", "supabase-session-apple", "supabase-session-google"] {
            try? keychain.delete(account: name)
        }
        // GoogleSignIn 9.1 stored its own session via GTMAppAuth 5.0 with this
        // exact generic-password service/account pair, separate from Lava's session.
        let provider = GenericKeychainStore(
            service: "auth",
            unexpectedItemData: AccountSessionKeychainStoreError.unexpectedItemData,
            unhandledStatus: AccountSessionKeychainStoreError.unhandledStatus
        )
        try? provider.delete(account: "OAuth")
    }
}
