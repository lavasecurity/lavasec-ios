import UniformTypeIdentifiers
import Foundation
import LavaSecAppServices
import SwiftUI

import UIKit

/// The hub identifies rejections that provably occurred before any configuration write.
enum ReviewedBackupApplyError: Error {
    case rejectedBeforeWrite(Error)
}

/// Returned only after the reviewed configuration/library pair is durable.
enum BackupRestoreCompletion: Equatable {
    case complete
    case filteringNeedsAttention
}

enum EncryptedBackupError: Error, LocalizedError {
    case invalidFile
    case invalidRecoveryPhrase
    case invalidPasskeyUnlock
    case supersededByConcurrentConfigurationChange
    // The unlock secret was correct but the backup PAYLOAD is a newer schema this build can't
    // decode (PST-5, Codex #218). Distinct from the invalid-unlock errors so the user is told to
    // update the app, not that their device key / phrase / passkey is wrong.
    case unsupportedBackupSchema

    var errorDescription: String? {
        switch self {
        case .supersededByConcurrentConfigurationChange:
            "Your filter changed while the backup was restoring. Try the restore again.".lavaLocalized
        case .unsupportedBackupSchema:
            "This backup was created by a newer version of Lava. Update the app to restore it.".lavaLocalized
        case .invalidFile:
            "Could not open this backup file.".lavaLocalized
        case .invalidRecoveryPhrase:
            "That recovery phrase did not unlock this backup. Check the words and try again.".lavaLocalized
        case .invalidPasskeyUnlock:
            "That Passkey did not unlock this backup. Use Recovery instead.".lavaLocalized
        }
    }
}

/// Public review data contains no unlock material; confirmation names this exact preparation.
struct BackupRestoreReview: Identifiable {
    let id: UUID
    let plan: BackupRestorePlan
}

@MainActor
protocol BackupHubBridging: AnyObject {
    func makeBackupConfigurationPayload() throws -> BackupConfigurationPayload
    func beginConfigurationReplacement() -> Int
    func isConfigurationReplacementCurrent(_ token: Int) -> Bool
    func prepareBackupRestorePlan(_ payload: BackupConfigurationPayload) throws -> BackupRestorePlan
    func validateBackupRestorePlan(_ plan: BackupRestorePlan, resolverChangeConfirmed: Bool) throws
    func applyReviewedBackup(_ plan: BackupRestorePlan, replacementToken: Int, resolverChangeConfirmed: Bool) async throws -> BackupRestoreCompletion
    func notifyTunnelSnapshotUpdatedAfterRestore() async
}

/// The app owns configuration. Each file operation owns its temporary credentials.
@MainActor
final class BackupController: ObservableObject {
    private unowned let hub: any BackupHubBridging
    private let coordinator = BackupPasskeyCoordinator()
    private var registered: PortableBackupFile.Passkey?
    private var verified: (credential: PortableBackupFile.Passkey, output: Data)?
    private var pending: (review: BackupRestoreReview, token: Int)?
    private var generation = UUID()
    private var applying = false
    private let picker = BackupDocumentPicker()

    init(hub: any BackupHubBridging) { self.hub = hub }

    func clearPendingBackupPasskey() {
        generation = UUID()
        registered = nil
        verified = nil
    }

    func registerBackupPasskey() async throws {
        clearPendingBackupPasskey()
        let visit = generation
        // Distinct handles prevent a new export replacing an older file's credential.
        let handle = UUID().uuidString
        let credentialID = try await coordinator.registerPasskey(
            userID: handle, name: "Lava • " + String(handle.prefix(8)),
            challenge: try BackupPasskeyCoordinator.makeChallengeString()
        )
        try Task.checkCancellation()
        guard visit == generation else { throw CancellationError() }
        registered = .init(credentialID: credentialID, salt: try BackupPasskeyCoordinator.makePRFSalt())
    }

    private func assertCredential(_ credential: PortableBackupFile.Passkey) async throws -> Data {
        try await coordinator.assertPasskeyPRFOutput(
            credentialID: credential.credentialID, challenge: BackupPasskeyCoordinator.makeChallengeString(),
            saltInput: credential.salt
        )
    }

    func validateBackupPasskey() async throws {
        guard let registered else { throw BackupPasskeyError.invalidCredentialID }
        let visit = generation
        let output = try await assertCredential(registered)
        try Task.checkCancellation()
        guard visit == generation else { throw CancellationError() }
        guard output.count == 32 else { throw BackupPasskeyError.prfUnavailable }
        verified = (registered, output)
    }

    func export(phrase: String, withPasskey: Bool, authorized: () -> Bool) async throws {
        let visit = generation
        guard !withPasskey || verified != nil else { throw BackupPasskeyError.prfUnavailable }
        let credential = withPasskey ? verified : nil
        let payload = try hub.makeBackupConfigurationPayload()
        let bytes = try await Task.detached(priority: .userInitiated) {
            try PortableBackupFile.seal(payload, phrase: phrase, passkey: credential)
        }.value
        try Task.checkCancellation()
        guard authorized(), visit == generation else { throw CancellationError() }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Lava-\(UUID().uuidString).lava-backup")
        defer { try? FileManager.default.removeItem(at: url) }
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
        _ = try await picker.select(UIDocumentPickerViewController(forExporting: [url], asCopy: true))
    }

    func chooseFile() async throws -> PortableBackupFile {
        let url = try await picker.select(UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: false))
        try Task.checkCancellation()
        do {
            return try await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                var error: NSError?
                var result: Result<PortableBackupFile, Error>?
                NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { local in
                    result = Result {
                        guard try local.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                            throw EncryptedBackupError.invalidFile
                        }
                        let handle = try FileHandle(forReadingFrom: local)
                        defer { try? handle.close() }
                        return try PortableBackupFile.read(from: handle)
                    }
                }
                guard let result, error == nil else { throw EncryptedBackupError.invalidFile }
                return try result.get()
            }.value
        } catch PortableBackupFile.Failure.unsupportedVersion {
            throw EncryptedBackupError.unsupportedBackupSchema
        } catch { throw EncryptedBackupError.invalidFile }
    }

    func prepareEncryptedBackupRestore(
        file: PortableBackupFile, secret: String, mode: BackupRestoreMode
    ) async throws -> BackupRestoreReview {
        guard !applying else { throw BackupRestorePlanError.staleReview }
        pending = nil
        let token = hub.beginConfigurationReplacement()
        let output: Data?
        if mode == .passkey {
            guard let credential = file.passkey else { throw EncryptedBackupError.invalidPasskeyUnlock }
            output = try await assertCredential(credential)
        } else { output = nil }
        try Task.checkCancellation()
        let payload: BackupConfigurationPayload
        do {
            payload = try await Task.detached(priority: .userInitiated) {
                if let output { return try file.unlock(prfOutput: output) }
                return try file.unlock(phrase: secret)
            }.value
        } catch BackupConfigurationPayloadError.unsupportedSchemaVersion {
            throw EncryptedBackupError.unsupportedBackupSchema
        } catch {
            if mode == .passkey { throw EncryptedBackupError.invalidPasskeyUnlock }
            throw EncryptedBackupError.invalidRecoveryPhrase
        }
        try Task.checkCancellation()
        guard hub.isConfigurationReplacementCurrent(token) else { throw BackupRestorePlanError.staleReview }
        let review = BackupRestoreReview(id: UUID(), plan: try hub.prepareBackupRestorePlan(payload))
        pending = (review, token)
        return review
    }

    func discardPreparedBackupRestore(id: UUID) {
        if pending?.review.id == id { pending = nil }
    }

    func confirmPreparedBackupRestore(id: UUID, resolverChangeConfirmed: Bool) async throws -> BackupRestoreCompletion {
        guard !applying, let pending, pending.review.id == id,
              hub.isConfigurationReplacementCurrent(pending.token) else { throw BackupRestorePlanError.staleReview }
        try hub.validateBackupRestorePlan(pending.review.plan, resolverChangeConfirmed: resolverChangeConfirmed)
        self.pending = nil
        applying = true
        defer { applying = false }
        try Task.checkCancellation()
        let completion: BackupRestoreCompletion
        do {
            completion = try await hub.applyReviewedBackup(
                pending.review.plan, replacementToken: pending.token, resolverChangeConfirmed: resolverChangeConfirmed
            )
        } catch ReviewedBackupApplyError.rejectedBeforeWrite(let underlying) { throw underlying }
        await hub.notifyTunnelSnapshotUpdatedAfterRestore()
        return completion
    }
}
