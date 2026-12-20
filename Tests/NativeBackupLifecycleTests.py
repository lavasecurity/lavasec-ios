#!/usr/bin/env python3
"""Exercise the production local apply boundary without a device or a network."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / 'LavaSecApp/BackupController.swift').read_text()
methods = source[source.index('    func discardPreparedBackupRestore('):]
fixture = r'''
import Foundation
struct BackupRestorePlan {}
struct BackupRestoreReview { let id = UUID(); let plan = BackupRestorePlan() }
enum BackupRestorePlanError: Error { case staleReview, dns }
enum BackupRestoreCompletion { case complete, filteringNeedsAttention }
enum ReviewedBackupApplyError: Error { case rejectedBeforeWrite(Error) }
@MainActor final class Hub {
    var token = 1
    var applies = 0
    var notifications = 0
    func isConfigurationReplacementCurrent(_ value: Int) -> Bool { value == token }
    func validateBackupRestorePlan(_ plan: BackupRestorePlan, resolverChangeConfirmed: Bool) throws {
        if !resolverChangeConfirmed { throw BackupRestorePlanError.dns }
    }
    func applyReviewedBackup(_ plan: BackupRestorePlan, replacementToken: Int, resolverChangeConfirmed: Bool) async throws -> BackupRestoreCompletion {
        precondition(resolverChangeConfirmed && replacementToken == token)
        applies += 1
        return .filteringNeedsAttention
    }
    func notifyTunnelSnapshotUpdatedAfterRestore() async { notifications += 1 }
}
@main struct Lifecycle {
    @MainActor static func main() async throws {
        let app = Subject()
        let review = BackupRestoreReview()
        app.pending = (review, 1)
        app.discardPreparedBackupRestore(id: UUID())
        let denied = try? await app.confirmPreparedBackupRestore(id: review.id, resolverChangeConfirmed: false)
        precondition(denied == nil && app.hub.applies == 0)
        app.hub.token = 2
        let stale = try? await app.confirmPreparedBackupRestore(id: review.id, resolverChangeConfirmed: true)
        precondition(stale == nil && app.hub.applies == 0)
        app.pending = (review, 2)
        let result = try await app.confirmPreparedBackupRestore(id: review.id, resolverChangeConfirmed: true)
        precondition(result == .filteringNeedsAttention && app.pending == nil)
        let replay = try? await app.confirmPreparedBackupRestore(id: review.id, resolverChangeConfirmed: true)
        precondition(replay == nil && app.hub.applies == 1 && app.hub.notifications == 1)
        app.pending = (review, 2)
        app.discardPreparedBackupRestore(id: review.id)
        precondition(app.pending == nil)
        print("Restore requires consent and a current, single-use review")
    }
}
@MainActor final class Subject {
    var pending: (review: BackupRestoreReview, token: Int)?
    var applying = false
    let hub = Hub()
'''
with tempfile.TemporaryDirectory(prefix='lava-restore-') as directory:
    swift = Path(directory) / 'Lifecycle.swift'
    swift.write_text(fixture + methods)
    subprocess.run(['swiftc', '-parse-as-library', str(swift), '-o', str(swift.with_suffix(''))], check=True)
    subprocess.run([str(swift.with_suffix(''))], check=True)
