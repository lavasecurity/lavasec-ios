#!/usr/bin/env python3
"""Exercise the native setup's actual mode/phrase/consent transitions without UIKit.

Pass --setup-source PATH to replay a retained pre-fix source snapshot. Passkey
ceremonies and phrase generation are deterministic doubles; navigation and the
consent gates use the unmodified production methods.
"""
from pathlib import Path
import argparse
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--setup-source', type=Path, default=root / 'LavaSecApp/BackupSetupView.swift')
args = parser.parse_args()
source = args.setup_source.read_text()

def declaration(text, marker):
    start = text.index(marker)
    cursor = text.index('{', start) + 1
    depth = 1
    while depth:
        if text[cursor] == '{': depth += 1
        elif text[cursor] == '}': depth -= 1
        cursor += 1
    return text[start:cursor]

methods = '\n'.join(declaration(source, marker).replace('private ', '', 1) for marker in [
    'var canAdvance:', 'var canCopyPhrase:', 'func beginSetup(', 'func validatePasskey()',
    'func cancelPasskeyValidation()', 'private func ensureRecoveryPhrase()',
])
mode = declaration((root / 'LavaSecApp/BackupPasskeyCoordinator.swift').read_text(), 'enum BackupSetupPasskeyMode:')
consent = (root / 'Sources/LavaSecAppServices/BackupSetupConsent.swift').read_text()
stubs = r'''
enum BackupSetupStep { case overview, validatePasskey, recoveryPhrase, upload, complete }
@MainActor enum BackupRecoveryPhrase {
    static var sequence = 0
    static func generate() throws -> String { sequence += 1; return "synthetic phrase \(sequence)" }
}
enum FixtureError: Error { case passkeyCancelled }
@MainActor final class BackupDouble {
    var failsRegistration = false
    var failsValidation = false
    var beforeCompletion: (() -> Void)?
    func clearPendingBackupPasskey() {}
    func registerBackupPasskey() async throws {
        beforeCompletion?()
        if failsRegistration { throw FixtureError.passkeyCancelled }
    }
    func validateBackupPasskey() async throws {
        beforeCompletion?()
        if failsValidation { throw FixtureError.passkeyCancelled }
    }
}
@MainActor final class Subject {
    var retired = false
    var readable = true
    var currentVisit = true
    var busy: Bool { isPreparingPasskey || isValidatingPasskey }
    var task: Task<Void, Never>?
    func isCurrentVisit() -> Bool { !retired && currentVisit }
    func mayAccessCredentials() -> Bool { isCurrentVisit() && readable }
    // Pre-fix sources replayed via --setup-source used this name for read access.
    func isCurrent() -> Bool { mayAccessCredentials() }
    var step = BackupSetupStep.overview
    var selectedPasskeyMode: BackupSetupPasskeyMode?
    var recoveryPhrase = ""
    var consent = BackupSetupConsent()
    var isPreparingPasskey = false
    var isValidatingPasskey = false
    var errorMessage: String?
    let backup = BackupDouble()
    func go(to step: BackupSetupStep) { self.step = step }
'''
tests = r'''
}
@main struct Main {
    @MainActor static func settle(_ subject: Subject) async {
        while subject.isPreparingPasskey || subject.isValidatingPasskey { await Task.yield() }
    }
    @MainActor static func acceptedPasskeyAttempt() async -> Subject {
        let subject = Subject()
        subject.ensureRecoveryPhrase()
        subject.beginSetup(with: .withPasskey)
        await settle(subject)
        subject.validatePasskey()
        await settle(subject)
        precondition(subject.step == .recoveryPhrase)
        subject.consent.savedRecoveryPhrase = true
        subject.consent.understandsNoRecovery = true
        precondition(subject.canAdvance && !subject.consent.copiedRecoveryPhrase,
                     "Both acknowledgments must allow setup without copying")
        return subject
    }
    @MainActor static func verifyNewAttempt(_ subject: Subject, oldPhrase: String, oldID: UUID) {
        precondition(subject.step == .recoveryPhrase)
        precondition(subject.recoveryPhrase != oldPhrase && !subject.recoveryPhrase.isEmpty,
                     "A changed or unknown setup method must generate a new phrase")
        precondition(subject.consent.attemptID != oldID && !subject.consent.copiedRecoveryPhrase,
                     "A new attempt clears the optional copy state")
        precondition(!subject.consent.savedRecoveryPhrase && !subject.consent.understandsNoRecovery)
        precondition(!subject.canAdvance, "A new attempt requires both acknowledgments again")
    }
    @MainActor static func main() async {
        do {
            let subject = Subject()
            // Passwords can complete both requests before the app becomes active.
            subject.backup.beforeCompletion = { [weak subject] in subject?.readable = false }
            subject.readable = false
            subject.beginSetup(with: .withPasskey)
            precondition(!subject.busy && subject.selectedPasskeyMode == nil, "Cannot start setup while covered")
            subject.readable = true
            subject.beginSetup(with: .withPasskey)
            await settle(subject)
            precondition(subject.step == .validatePasskey, "Registration was lost while Passwords covered Lava")
            subject.validatePasskey()
            precondition(!subject.busy, "Cannot start validation while covered")
            subject.readable = true
            subject.validatePasskey()
            await settle(subject)
            precondition(subject.step == .recoveryPhrase && !subject.canAdvance,
                         "Validation must survive the same interruption without bypassing consent")
            precondition(!subject.canCopyPhrase, "The recovery phrase must stay protected while covered")
            subject.readable = true
            precondition(subject.canCopyPhrase, "The same visit can copy the phrase after returning")
        }
        do {
            let subject = Subject()
            subject.backup.beforeCompletion = { [weak subject] in subject?.readable = false }
            subject.backup.failsRegistration = true
            subject.beginSetup(with: .withPasskey)
            await settle(subject)
            precondition(subject.step == .overview && subject.selectedPasskeyMode == nil && subject.errorMessage != nil)
            subject.readable = true
            subject.backup.failsRegistration = false
            subject.beginSetup(with: .withPasskey)
            await settle(subject)
            subject.readable = true
            subject.backup.failsValidation = true
            subject.validatePasskey()
            await settle(subject)
            precondition(subject.step == .validatePasskey && subject.errorMessage != nil,
                         "A failed validation must remain visible on return and allow retry")
            subject.readable = true
            subject.backup.failsValidation = false
            subject.validatePasskey()
            await settle(subject)
            precondition(subject.step == .recoveryPhrase && subject.errorMessage == nil)
        }
        do {
            let subject = Subject()
            subject.backup.beforeCompletion = { [weak subject] in subject?.currentVisit = false }
            subject.beginSetup(with: .withPasskey)
            await settle(subject)
            precondition(subject.step == .overview && subject.errorMessage == nil,
                         "A replaced visit cannot accept a late registration")
        }
        do {
            let subject = await acceptedPasskeyAttempt()
            let oldPhrase = subject.recoveryPhrase
            let oldID = subject.consent.attemptID
            subject.consent.recordCopy()
            precondition(subject.canAdvance, "Optional copy must preserve the acknowledgments")
            subject.step = .overview // Recovery's ordinary Back retains this attempt.
            subject.beginSetup(with: .withPasskey)
            await settle(subject)
            subject.cancelPasskeyValidation()
            precondition(subject.selectedPasskeyMode == nil)
            subject.beginSetup(with: .withoutPasskey)
            verifyNewAttempt(subject, oldPhrase: oldPhrase, oldID: oldID)
        }
        do {
            let subject = await acceptedPasskeyAttempt()
            let oldPhrase = subject.recoveryPhrase
            let oldID = subject.consent.attemptID
            subject.step = .overview
            subject.backup.failsRegistration = true
            subject.beginSetup(with: .withPasskey)
            await settle(subject)
            precondition(subject.selectedPasskeyMode == nil)
            subject.beginSetup(with: .withoutPasskey)
            verifyNewAttempt(subject, oldPhrase: oldPhrase, oldID: oldID)
        }
        do {
            let subject = await acceptedPasskeyAttempt()
            let oldPhrase = subject.recoveryPhrase
            let oldConsent = subject.consent
            subject.step = .overview
            subject.beginSetup(with: .withPasskey)
            await settle(subject)
            subject.validatePasskey()
            await settle(subject)
            precondition(subject.recoveryPhrase == oldPhrase && subject.consent == oldConsent)
            precondition(subject.canAdvance, "Ordinary Back within the same attempt preserves explicit consent")
        }
        do {
            let subject = await acceptedPasskeyAttempt()
            let oldPhrase = subject.recoveryPhrase
            let oldID = subject.consent.attemptID
            subject.step = .overview
            subject.beginSetup(with: .withoutPasskey)
            verifyNewAttempt(subject, oldPhrase: oldPhrase, oldID: oldID)
        }
        print("PASS: backup passkey interruptions, visit replacement, setup changes and recovery consent")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='lava-backup-consent-') as directory:
    path = Path(directory)
    swift = path / 'Consent.swift'
    swift.write_text(consent + mode + stubs + methods + tests)
    env = os.environ.copy()
    env['CLANG_MODULE_CACHE_PATH'] = '/tmp/lava-backup-consent-clang'
    subprocess.run(['swiftc', '-parse-as-library', '-swift-version', '6', '-warnings-as-errors', str(swift), '-o', str(path / 'tests')], check=True, env=env)
    subprocess.run([str(path / 'tests')], check=True, env=env)
