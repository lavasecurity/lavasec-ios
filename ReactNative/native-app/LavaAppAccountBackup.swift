import Combine
import UIKit
import LavaSecAppServices

/// Native operation/credential ownership survives read concealment, but never a
/// replacement visit. React receives only the current presentation.
@MainActor
final class LavaAccountBackupSession {
    let id: UUID
    let kind: String
    var setup: BackupSetupSession?
    var restore: BackupRestoreSession?
    private weak var bridge: LavaAppBridge?
    private var subscriptions = Set<AnyCancellable>()
    private(set) var retired = false
    init(flow: LavaAppNativeFlow, bridge: LavaAppBridge) {
        id = flow.id; kind = flow.name; self.bridge = bridge
        if kind == "backupSetup" {
            setup = BackupSetupSession(
                backup: bridge.model.backup,
                isCurrentVisit: { [weak self] in self?.isCurrent == true },
                mayAccessCredentials: { [weak self] in self?.mayAccessCredentials == true }
            )
        }
        if kind == "backupRestore", let file = flow.backupFile {
            restore = BackupRestoreSession(backup: bridge.model.backup, viewModel: bridge.model, file: file, isCurrentVisit: { [weak self] in self?.isCurrent == true }, isCurrent: { [weak self] in self?.mayAccessCredentials == true })
        }
        let sources = [setup?.objectWillChange, restore?.objectWillChange].compactMap { $0 }
        for source in sources { source.sink { [weak self] _ in Task { @MainActor [weak self] in guard let self, isCurrent else { return }; _ = bridge.publish() } }.store(in: &subscriptions) }
    }
    var isCurrent: Bool { !retired && bridge?.flow?.id == id  }
    var mayAccessCredentials: Bool { isCurrent && bridge?.canReadPresentation(.appSettings) == true }
    var blocksDismissal: Bool { setup?.blocksInteractiveDismiss == true || restore?.isRestoring == true }
    func retire() { guard !retired else { return }; retired = true; subscriptions.removeAll(); setup?.retire(); restore?.retire() }
    func projection() -> [String: Any] {
        guard bridge != nil else { return [:] }
        let s = setup, r = restore
        let status: Any
        if let r, r.restoreStatus != .choosing { status = ["title": r.restoreStatus.title.lavaLocalized, "detail": r.restoreStatus.detail.lavaLocalized, "tone": r.restoreStatus.tone] }
        else { status = NSNull() }
        let supportsPasskey: Bool; if #available(iOS 18.0, *) { supportsPasskey = true } else { supportsPasskey = false }
        return ["kind": kind, "title": (s.map { $0.step.title } ?? "Restore Backup").lavaLocalized,
            "busy": s?.busy ?? r?.isRestoring ?? false,
            "canBack": s?.canBack ?? (r?.review != nil && r?.isRestoring != true), "canClose": s?.canClose ?? (r?.isRestoring != true),
            "success": s?.setupComplete == true || r?.restoreStatus == .success || r?.restoreStatus == .restoredNeedsAttention,
            "step": s?.step.rawValue ?? "overview", "error": s?.errorMessage ?? "", "copied": s?.consent.copiedRecoveryPhrase ?? false,
            "canContinue": s?.canAdvance ?? r?.canContinue ?? false, "supportsPasskey": supportsPasskey,
            "selectedPasskey": s?.selectedPasskeyMode == .withPasskey,
            "saved": s?.consent.savedRecoveryPhrase ?? false, "understands": s?.consent.understandsNoRecovery ?? false,
            "mode": r?.mode.rawValue ?? "recoveryCode", "modes": (r?.methods ?? []).map { ["id": $0.rawValue, "title": $0.title.lavaLocalized, "unavailable": $0.isUnavailable] },
            "status": status, "review": r?.reviewProjection().map { $0 as Any } ?? NSNull(),
            "resolverConfirmationRequired": r?.review?.plan.requiresResolverConfirmation ?? false, "resolverConfirmed": r?.resolverChangeConfirmed ?? false]
    }
}

extension LavaAppBridge {
    func accountBackupOwner(_ flow: LavaAppNativeFlow) -> LavaAccountBackupSession {
        if let accountBackupSession, accountBackupSession.id == flow.id { return accountBackupSession }
        accountBackupSession?.retire()
        let owner = LavaAccountBackupSession(flow: flow, bridge: self); accountBackupSession = owner; return owner
    }
    func accountBackupProjection(_ flow: LavaAppNativeFlow) -> [String: Any]? {
        guard ["backupSetup", "backupRestore"].contains(flow.name), canReadPresentation(.appSettings) else { return nil }
        let owner = accountBackupOwner(flow)
        guard owner.isCurrent else { return nil }; return owner.projection()
    }
    func retireAccountBackup(_ id: UUID) { guard accountBackupSession?.id == id else { return }; accountBackupSession?.retire(); accountBackupSession = nil }
    func accountBackupBlocksDismissal(_ id: UUID) -> Bool { accountBackupSession?.id == id && accountBackupSession?.blocksDismissal == true }
    func accountBackupCommand(_ input: [String: Any]) async throws -> Any {
        guard let flow, input["id"] as? String == flow.id.uuidString,
              ["backupSetup", "backupRestore"].contains(flow.name), let command = input["command"] as? [String: Any], let action = command["action"] as? String else { throw CommandError("The app screen closed before this action started.") }
        // Close retires the existing backup visit without recovering a
        // read grant or creating a credential owner. In-flight work still blocks it.
        // pinned: AccountBackupSessionSourceTests.testCloseRetiresOnlyTheExistingCurrentOwnerBeforeAuthentication
        if action == "close" {
            if let owner = accountBackupSession {
                guard owner.id == flow.id, owner.kind == flow.name, owner.isCurrent else { throw CommandError("The app screen closed before this action started.") }
                guard owner.setup?.canClose != false, owner.restore?.isRestoring != true else { return false }
            }
            retireAccountBackup(flow.id); self.flow = nil
            return NSNull()
        }
        try await authorize(.appSettings, "Encrypted Backup")
        guard self.flow?.id == flow.id, canReadPresentation(.appSettings) else { throw CommandError("Read access changed.") }
        let owner = accountBackupOwner(flow)
        guard owner.isCurrent else { throw CommandError("The app screen closed before this action started.") }
        switch action {
        case "back": owner.setup?.back(); owner.restore?.backToMethods()
        case "setup.begin":
            guard let setup = owner.setup, let passkey = command["passkey"] as? Bool else { throw CommandError("Invalid app command.") }; setup.beginSetup(with: passkey ? .withPasskey : .withoutPasskey)
        case "setup.validate": owner.setup?.validatePasskey()
        case "setup.cancelValidation": owner.setup?.cancelPasskeyValidation()
        case "setup.copy": owner.setup?.copyPhrase()
        case "setup.consent":
            guard let saved = command["saved"] as? Bool, let understands = command["understands"] as? Bool else { throw CommandError("Invalid app command.") }; owner.setup?.setConsent(saved: saved, understands: understands)
        case "setup.finish": owner.setup?.advance()
        case "restore.mode":
            guard let raw = command["mode"] as? String, let mode = BackupRestoreMode(rawValue: raw) else { throw CommandError("Invalid app command.") }; owner.restore?.setMode(mode)
        case "restore.consent": guard let value = command["value"] as? Bool else { throw CommandError("Invalid app command.") }; owner.restore?.setResolverConfirmed(value)
        case "restore.prepare": owner.restore?.prepareRestore()
        case "restore.confirm": owner.restore?.confirmRestore()
        default: throw CommandError("Invalid app command.")
        }
        return NSNull()
    }
}
