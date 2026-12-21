#!/usr/bin/env python3
"""Run production setup presentation transitions with isolated file picker/feedback I/O."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / 'LavaSecApp/BackupSetupView.swift').read_text()

def body(marker):
    start = source.index('    ' + marker)
    pos = source.index('{', start) + 1
    depth = 1
    while depth:
        depth += (source[pos] == '{') - (source[pos] == '}')
        pos += 1
    return source[start:pos].replace('private ', '', 1)

methods = '\n'.join(body(marker) for marker in [
    'var busy:', 'var canClose:', 'var blocksInteractiveDismiss:', 'var canAdvance:', 'var canCopyPhrase:',
    'func copyPhrase()', 'func advance()',
])
consent = (root / 'Sources/LavaSecAppServices/BackupSetupConsent.swift').read_text()
swift = r'''
import Foundation
struct UTType { let identifier: String; static let plainText = UTType(identifier: "public.plain-text") }
@MainActor final class UIPasteboard {
    enum OptionsKey { case localOnly, expirationDate }
    static let general = UIPasteboard()
    var writes = 0
    func setItems(_ items: [[String: Any]], options: [OptionsKey: Any]) { writes += 1 }
}
enum ProtectionHapticFeedback { case selectionConfirmed; static func play(_ value: Self) {} }
struct Progress { enum State: Equatable { case pending, uploading, failed, complete, unavailable }; let id: UUID; var state: State }
enum BackupSetupStep { case recoveryPhrase, complete, validatePasskey }
enum BackupSetupPasskeyMode { case withPasskey, withoutPasskey }
enum BackupPasskeyError: Error { case canceled }
extension String { var lavaLocalized: String { self } }
@MainActor enum LavaAccessibilityAnnouncer { static var count = 0; static func announce(_ value: String) { count += 1 } }
@MainActor enum LavaFeedbackCoordinator {
    static var shared = LavaFeedbackCoordinatorState()
}
@MainActor struct LavaFeedbackCoordinatorState {
    enum Outcome { case failed, succeeded }
    func begin(_ value: String) -> UUID { UUID() }
    func finish(_ value: String, _ id: UUID, _ outcome: Outcome, cancelled: Bool = false) {}
}
@MainActor final class PickerDouble {
    var interrupt: (() -> Void)?
    var starts = 0
    func clearPendingBackupPasskey() {}
    func export(phrase: String, withPasskey: Bool, authorized: () -> Bool) async throws {
        precondition(authorized() && !phrase.isEmpty && !withPasskey)
        starts += 1
        if starts == 1 { interrupt?(); throw CancellationError() }
    }
}
@MainActor final class Subject {
    var step = BackupSetupStep.recoveryPhrase
    var selectedPasskeyMode: BackupSetupPasskeyMode? = .withoutPasskey
    var recoveryPhrase = "synthetic recovery phrase"
    var consent = BackupSetupConsent()
    var isPreparingPasskey = false; var isValidatingPasskey = false; var isFinishingSetup = false
    var retired = false; var current = true; var setupComplete = false
    var errorMessage: String?; var setupAttemptID: UUID?; var setupFeedbackID: UUID?
    var task: Task<Void, Never>?
    let backup = PickerDouble()
    func mayAccessCredentials() -> Bool { current }
'''
swift += methods + r'''
}
@main struct Main {
    @MainActor static var assertions = 0
    @MainActor static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        assertions += 1
        if !condition() { fatalError(message) }
    }
    @MainActor static func main() async {
        let s = Subject()
        s.consent.savedRecoveryPhrase = true; s.consent.understandsNoRecovery = true
        let phrase = s.recoveryPhrase
        s.copyPhrase()
        check(s.canCopyPhrase && UIPasteboard.general.writes == 1, "The accepted recovery phrase can be copied")
        s.backup.interrupt = { [weak s] in s?.current = false }
        s.advance(); s.advance()
        check(s.busy, "Finish must synchronously prevent repeat activation")
        check(!s.canClose && s.blocksInteractiveDismiss, "Local setup must finish before dismissal")
        await s.task?.value
        check(!s.current && s.setupFeedbackID == nil, "Lock during export releases feedback")
        check(s.backup.starts == 1 && !s.busy && !s.setupComplete, "Cancel cannot report success")
        check(s.canClose && s.recoveryPhrase == phrase && s.consent.canFinish, "Cancel permits retry")
        s.current = false; s.copyPhrase(); s.advance()
        check(!s.canCopyPhrase && UIPasteboard.general.writes == 1 && !s.busy, "Replaced visits cannot copy or export")
        s.current = true; s.advance(); s.advance()
        await s.task?.value
        check(s.backup.starts == 2 && s.setupComplete && !s.busy, "Only one retry commits")
        check(s.recoveryPhrase.isEmpty && !s.consent.canFinish && !s.canCopyPhrase, "Completion clears credentials")
        check(LavaAccessibilityAnnouncer.count == 1, "Completion is announced once")
        print("Backup setup presentation: \(assertions) executable assertions passed")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='lava-backup-setup-') as tmp:
    folder = Path(tmp)
    (folder / 'Consent.swift').write_text(consent)
    (folder / 'Main.swift').write_text(swift)
    subprocess.run(['swiftc', '-parse-as-library', str(folder / 'Consent.swift'), str(folder / 'Main.swift'), '-o', str(folder / 'test')], check=True)
    subprocess.run([str(folder / 'test')], check=True)
