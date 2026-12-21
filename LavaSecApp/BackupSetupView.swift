import LavaSecAppServices
import Combine
import UIKit
import UniformTypeIdentifiers

/// Native credential and transaction owner for the React-owned setup flow.
@MainActor
final class BackupSetupSession: ObservableObject {
    @Published private(set) var step: BackupSetupStep = .overview
    @Published private(set) var selectedPasskeyMode: BackupSetupPasskeyMode?
    @Published private(set) var recoveryPhrase = ""
    @Published private(set) var consent = BackupSetupConsent()
    @Published private(set) var isPreparingPasskey = false
    @Published private(set) var isValidatingPasskey = false
    @Published private(set) var isFinishingSetup = false
    @Published private(set) var setupComplete = false
    @Published private(set) var errorMessage: String?
    private let backup: BackupController
    // Passwords can finish before Lava becomes active again. Keep the result
    // for this visit, while credential access still requires an authorized read.
    private let isCurrentVisit: () -> Bool
    private let mayAccessCredentials: () -> Bool
    private var setupFeedbackID: UUID?
    private var retired = false
    private var task: Task<Void, Never>?

    init(
        backup: BackupController,
        isCurrentVisit: @escaping () -> Bool,
        mayAccessCredentials: @escaping () -> Bool
    ) {
        self.backup = backup
        self.isCurrentVisit = isCurrentVisit
        self.mayAccessCredentials = mayAccessCredentials
        ensureRecoveryPhrase()
    }
    var busy: Bool { isPreparingPasskey || isValidatingPasskey || isFinishingSetup }
    var canClose: Bool { !busy }
    var blocksInteractiveDismiss: Bool { !canClose || step == .validatePasskey }
    var canBack: Bool { !busy && [.validatePasskey, .recoveryPhrase].contains(step) }
    var canAdvance: Bool { step == .recoveryPhrase && selectedPasskeyMode != nil && !recoveryPhrase.isEmpty && consent.canFinish }
    /// Copy remains available while the current setup retains its recovery phrase.
    var canCopyPhrase: Bool { !retired && mayAccessCredentials() && step == .recoveryPhrase && !recoveryPhrase.isEmpty }
    var recoveryWords: [String] { BackupRecoveryPhrase.words(from: recoveryPhrase) }
    func retire() {
        guard !retired else { return }; retired = true; task?.cancel(); task = nil
        if let setupFeedbackID { LavaFeedbackCoordinator.shared.finish("backup.setup", setupFeedbackID, .failed, cancelled: true) }
        setupFeedbackID = nil; consent.reset(); recoveryPhrase = ""; backup.clearPendingBackupPasskey()
    }
    func back() { guard canBack else { return }; if step == .validatePasskey { cancelPasskeyValidation() } else { step = .overview } }
    func setConsent(saved: Bool, understands: Bool) { guard !busy, step == .recoveryPhrase else { return }; consent.savedRecoveryPhrase = saved; consent.understandsNoRecovery = understands }
    func copyPhrase() {
        guard canCopyPhrase else { return }
        UIPasteboard.general.setItems([[UTType.plainText.identifier: recoveryPhrase]], options: [UIPasteboard.OptionsKey.localOnly: true, UIPasteboard.OptionsKey.expirationDate: Date().addingTimeInterval(600)])
        consent.recordCopy(); ProtectionHapticFeedback.play(.selectionConfirmed)
    }
    func beginSetup(with mode: BackupSetupPasskeyMode) {
        guard !busy, step == .overview, !retired, mayAccessCredentials() else { return }
        if selectedPasskeyMode != mode { recoveryPhrase = ""; consent.reset(); ensureRecoveryPhrase() }
        selectedPasskeyMode = mode; errorMessage = nil
        guard mode == .withPasskey else { backup.clearPendingBackupPasskey(); step = .recoveryPhrase; return }
        isPreparingPasskey = true
        task = Task { [weak self] in
            guard let self else { return }
            defer { isPreparingPasskey = false }
            let failure: String?
            do { try await backup.registerBackupPasskey(); failure = nil } catch { failure = error.localizedDescription }
            guard !Task.isCancelled, !retired, isCurrentVisit(), step == .overview else { return }
            if let failure {
                selectedPasskeyMode = nil
                errorMessage = failure
            } else {
                step = .validatePasskey
            }
        }
    }
    func validatePasskey() {
        guard !busy, step == .validatePasskey, !retired, mayAccessCredentials() else { return }
        errorMessage = nil; isValidatingPasskey = true
        task = Task { [weak self] in
            guard let self else { return }
            defer { isValidatingPasskey = false }
            let failure: String?
            do { try await backup.validateBackupPasskey(); failure = nil } catch { failure = error.localizedDescription }
            guard !Task.isCancelled, !retired, isCurrentVisit(), step == .validatePasskey else { return }
            if let failure { errorMessage = failure } else { step = .recoveryPhrase }
        }
    }
    func cancelPasskeyValidation() {
        guard !busy, step == .validatePasskey else { return }; backup.clearPendingBackupPasskey(); selectedPasskeyMode = nil; errorMessage = nil; step = .overview
    }
    func advance() {
        guard canAdvance, !busy, !retired, mayAccessCredentials() else { return }
        isFinishingSetup = true
        let feedbackID = LavaFeedbackCoordinator.shared.begin("backup.setup"); setupFeedbackID = feedbackID
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await backup.export(phrase: recoveryPhrase, withPasskey: selectedPasskeyMode == .withPasskey, authorized: mayAccessCredentials)
                guard !Task.isCancelled, !retired else { return }
                backup.clearPendingBackupPasskey()
                recoveryPhrase = ""
                consent.reset()
                isFinishingSetup = false
                step = .complete
                setupComplete = true
                LavaFeedbackCoordinator.shared.finish("backup.setup", feedbackID, .succeeded)
                setupFeedbackID = nil
                if mayAccessCredentials() { LavaAccessibilityAnnouncer.announce("Backup is ready".lavaLocalized) }
            } catch {
                guard !retired else { return }
                isFinishingSetup = false
                if mayAccessCredentials() { errorMessage = error is CancellationError ? nil : error.localizedDescription }
                let cancelled: Bool
                if let passkeyError = error as? BackupPasskeyError, case .canceled = passkeyError { cancelled = true } else { cancelled = error is CancellationError }
                LavaFeedbackCoordinator.shared.finish("backup.setup", feedbackID, .failed, cancelled: cancelled); setupFeedbackID = nil
            }
        }
    }
    private func ensureRecoveryPhrase() {
        guard step != .complete, recoveryPhrase.isEmpty else { return }
        do { recoveryPhrase = try BackupRecoveryPhrase.generate(); consent.reset() } catch { errorMessage = error.localizedDescription }
    }
}

enum BackupSetupStep: String {
    case overview, validatePasskey, recoveryPhrase, complete
    var title: String {
        switch self {
        case .overview: "Export Backup"
        case .validatePasskey: "Confirm your passkey"
        case .recoveryPhrase: "Save your recovery phrase"
        case .complete: "Backup is ready"
        }
    }
}
