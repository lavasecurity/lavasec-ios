import XCTest

final class BackupSetupSourceTests: XCTestCase {
    func testRecoveryConfirmationsKeepSeparateBindingsInSharedDividedRows() throws {
        let source = try readSource(.reactNativeAccountBackupFlow)
        XCTAssertTrue(source.contains("setup.consent"))
        XCTAssertTrue(source.contains("saved,understands:s.understands"))
        XCTAssertTrue(source.contains("saved:s.saved,understands"))
        XCTAssertFalse(source.contains("if(s.copied)"))
    }

    func testExportWaitsForFilesAndUsesAnIndependentPasskeyHandle() throws {
        let setup = try readSource(.backupSetupView)
        XCTAssertTrue(sourceContainsInOrder(["try await backup.export(", "recoveryPhrase = \"\"", "setupComplete = true"], in: setup))
        let controller = try readSource(.backupController)
        XCTAssertTrue(controller.contains("let handle = UUID().uuidString"))
        XCTAssertTrue(controller.contains("guard !withPasskey || verified != nil"))
        XCTAssertTrue(controller.contains("coordinator.assertPasskeyPRFOutput("))
    }

    func testPRFUsabilityIsDecidedByTheMatchingAssertion() throws {
        let coordinator = try readSource(.backupPasskeyCoordinator)
        XCTAssertTrue(coordinator.contains("ASAuthorizationPublicKeyCredentialPRFRegistrationInput.checkForSupport"))
        XCTAssertFalse(coordinator.contains("registration.prf"))
        XCTAssertTrue(sourceContainsInOrder([
            "let assertion = try await performAssertion(request)",
            "guard assertion.credentialID == credentialIDData",
            "guard let prf = assertion.prf",
            "throw BackupPasskeyError.prfUnavailable",
            "return prf.first.withUnsafeBytes"
        ], in: coordinator))
        let controller = try readSource(.backupController)
        XCTAssertTrue(sourceContainsInOrder([
            "let output = try await assertCredential(registered)",
            "guard output.count == 32", "verified = (registered, output)"
        ], in: controller))
    }

    func testPasskeySetupSplitsRegistrationAndValidationIntoSteps() throws {
        let source = try readSource(.backupSetupView)
        XCTAssertTrue(source.contains("try await backup.registerBackupPasskey()"))
        XCTAssertTrue(source.contains("try await backup.validateBackupPasskey()"))
        XCTAssertTrue(source.contains("step = .validatePasskey"))
        XCTAssertTrue(source.contains("guard !busy, step == .validatePasskey, !retired, mayAccessCredentials()"))
    }

    func testSetupOffersExplicitPasskeyChoice() throws {
        let source = try readSource(.reactNativeAccountBackupFlow)
        XCTAssertTrue(source.contains("Set up with Passkey"))
        XCTAssertTrue(source.contains("Set up without Passkey"))
        XCTAssertTrue(source.contains("action:'setup.begin',passkey:true"))
        XCTAssertTrue(source.contains("action:'setup.begin',passkey:false"))
    }

    func testPasskeyCopyReferencesSelectedPasswordManager() throws {
        let source = try readSource(.reactNativeAccountBackupFlow)
        XCTAssertTrue(source.contains("Restore with your password manager."))
        XCTAssertFalse(source.contains("lets Lava help restore on a new device"))
    }

    func testRecoveryPhraseAcknowledgmentsGateFinalActionWithoutCopy() throws {
        let source = try readSource(.backupSetupView)
        XCTAssertTrue(source.contains("var consent = BackupSetupConsent()"))
        XCTAssertTrue(source.contains("!recoveryPhrase.isEmpty && consent.canFinish"))
        XCTAssertTrue(source.contains("guard canAdvance, !busy, !retired, mayAccessCredentials()"))
        XCTAssertTrue(source.contains("authorized: mayAccessCredentials"))
        XCTAssertTrue(source.contains("consent.recordCopy()"))
        XCTAssertFalse(source.contains("consent.savedRecoveryPhrase = true"))
        XCTAssertFalse(source.contains("consent.understandsNoRecovery = true"))
    }

    func testUnknownOrChangedSetupMethodInvalidatesPhraseAndConsentBeforeSelection() throws {
        let source = try readSource(.backupSetupView)
        let begin = try sourceBlock(in: source, startingAt: "func beginSetup(with mode:", endingBefore: "func validatePasskey()")
        let invalidation = try sourceBlock(in: begin, startingAt: "if selectedPasskeyMode != mode", endingBefore: "selectedPasskeyMode = mode")
        XCTAssertTrue(invalidation.contains("recoveryPhrase = \"\""))
        XCTAssertTrue(invalidation.contains("consent.reset()"))
        XCTAssertTrue(invalidation.contains("ensureRecoveryPhrase()"))
    }

    func testRecoveryWordsRemainFullyDisclosedAtAccessibilitySizes() throws {
        let source = try readSource(.reactNativeBackupCredentials)
        XCTAssertTrue(source.contains("dynamicTypeSize.isAccessibilitySize ? 1 : 2"))
        XCTAssertTrue(source.contains("@ScaledMetric(relativeTo: .caption) private var numberWidth"))
        XCTAssertTrue(source.contains(".fixedSize(horizontal: false, vertical: true)"))
        XCTAssertFalse(source.contains(".minimumScaleFactor"))
    }

    func testRecoveryPhraseCopyUsesLocalOnlyExpiringPasteboard() throws {
        let source = try readSource(.backupSetupView)
        XCTAssertTrue(source.contains("UIPasteboard.OptionsKey.localOnly"))
        XCTAssertTrue(source.contains("UIPasteboard.OptionsKey.expirationDate"))
        XCTAssertTrue(source.contains("Date().addingTimeInterval(600)"))
        XCTAssertFalse(source.contains("UIPasteboard.general.string = recoveryPhrase"))
    }

    func testCredentialCopyButtonUsesTheCurrentSetupCopyAdmission() throws {
        let source = try readSource(.reactNativeBackupCredentials)
        XCTAssertTrue(source.contains(".disabled(!session.canCopyPhrase)"))
        XCTAssertTrue(source.contains("accountBackupSession?.mayAccessCredentials == true { session.copyPhrase() }"))
    }

    func testSetupCopyAvoidsDeviceKeyLabel() throws {
        let source = try readSource(.reactNativeAccountBackupFlow)
        XCTAssertFalse(source.contains("'This device'"))
        XCTAssertFalse(source.contains("A local unlock key stays on this device."))
        XCTAssertFalse(source.contains("'Device key'"))
    }

    func testOverviewCopyAndFactRowsMatchSettingsScale() throws {
        let source = try readSource(.reactNativeAccountBackupFlow)
        XCTAssertTrue(source.contains("Encrypted on this device. Only you can unlock your backup."))
        XCTAssertTrue(source.contains("<Copy role=\"section\" color={labelColor}>{title}</Copy>"))
        XCTAssertTrue(source.contains("<FormParagraph textRole=\"body\" style={{color:colors.secondaryText}}>{detail}</FormParagraph>"))
        XCTAssertTrue(source.contains("size={24} pointSize={17} dynamicTypeRamp=\"headline\" weight=\"semibold\""))
        XCTAssertFalse(source.contains("stores a recovery secret"))
    }

    func testConfirmCopyAvoidsTerminalPeriodsAndClarifiesRecoveryLimits() throws {
        let source = try readSource(.reactNativeAccountBackupFlow)
        XCTAssertTrue(source.contains("I have saved my recovery phrase in a secure, accessible place"))
        XCTAssertTrue(source.contains("I understand that if I lose every unlock method, I may not be able to restore my backup"))
        XCTAssertFalse(source.contains("I have saved my recovery phrase in a secure, accessible place."))
    }

    func testPasskeyChoiceButtonsUseMatchingHeights() throws {
        let source = try readSource(.reactNativeAccountBackupFlow)
        XCTAssertTrue(source.contains("<LavaActionButton title={title} role={role}"))
        XCTAssertTrue(source.contains("'Set up without Passkey'"))
        XCTAssertTrue(try readSource(.lavaTokens).contains("static let actionButtonHeight: CGFloat = 44"))
    }

    func testPasskeySetupUsesIOSPlatformCredentialProvider() throws {
        let source = try readSource(.backupPasskeyCoordinator)

        XCTAssertTrue(source.contains("ASAuthorizationPlatformPublicKeyCredentialProvider"))
        XCTAssertTrue(source.contains("relyingPartyIdentifier: BackupPasskeyConfiguration.relyingPartyIdentifier"))
        XCTAssertTrue(source.contains("createCredentialRegistrationRequest"))
        XCTAssertTrue(source.contains("ASAuthorizationPlatformPublicKeyCredentialRegistration"))
    }

    func testPasskeyEscrowServiceIsRemoved() throws {
        let controllerSource = try readSource(.backupController)

        // The server-escrow path is gone: no recovery-secret storage, no recovery service.
        XCTAssertFalse(controllerSource.contains("storeRecoverySecret"))
        XCTAssertFalse(controllerSource.contains("backupPasskeyRecoveryService"))

        let serviceURL = expectedAbsentSourceFileURL(.backupPasskeyRecoveryService)
        XCTAssertFalse(FileManager.default.fileExists(atPath: serviceURL.path))
    }

    func testPasskeyAssociationFailuresUseActionableCopy() throws {
        let source = try readSource(.backupPasskeyCoordinator)

        XCTAssertTrue(source.contains("webCredentialsAssociationUnavailable"))
        XCTAssertTrue(source.contains("webcredentials association"))
        XCTAssertTrue(source.contains("Delete and reinstall the latest app build"))
        XCTAssertTrue(source.contains("set up without Passkey"))
    }

    func testPasskeyAuthorizationErrorsUseFriendlyCopy() throws {
        let source = try readSource(.backupPasskeyCoordinator)

        XCTAssertTrue(source.contains("case canceled"))
        XCTAssertTrue(source.contains("Passkey was canceled."))
        XCTAssertTrue(source.contains("case noMatchingCredential"))
        XCTAssertTrue(source.contains("No matching passkey was found. Use Recovery or set up Passkey again."))
        XCTAssertTrue(source.contains("case authorizationFailed"))
        XCTAssertTrue(source.contains("Passkey could not be used. Try again, or continue without Passkey."))
        XCTAssertTrue(source.contains("ASAuthorizationError.Code.canceled"))
        XCTAssertTrue(source.contains("ASAuthorizationError.Code.notHandled"))
        XCTAssertTrue(source.contains("ASAuthorizationError.Code.failed"))
        XCTAssertFalse(source.contains("return error"))
    }

    func testPasskeyDomainAssociationIsDeclared() throws {
        let entitlements = try readSource(.appEntitlements)

        // The iOS half of the passkey / webcredentials association. The server half
        // (the apple-app-site-association file + _headers) now lives in lavasec-web
        // and is validated in that repo.
        XCTAssertTrue(entitlements.contains("webcredentials:lavasecurity.app"))
    }

    func testBundleIdentifiersMatchProductionAndQAApplePlan() throws {
        let project = try readSource(.xcodeProject)

        XCTAssertTrue(project.contains("PRODUCT_BUNDLE_IDENTIFIER = com.lavasec.app;"))
        XCTAssertTrue(project.contains("PRODUCT_BUNDLE_IDENTIFIER = com.lavasec.app.tunnel;"))
        XCTAssertTrue(project.contains("PRODUCT_BUNDLE_IDENTIFIER = com.lavasec.dev.qa;"))
        XCTAssertTrue(project.contains("PRODUCT_BUNDLE_IDENTIFIER = com.lavasec.dev.qa.tunnel;"))
        XCTAssertFalse(project.contains("PRODUCT_BUNDLE_IDENTIFIER = com.lavasec;"))
        XCTAssertFalse(project.contains("PRODUCT_BUNDLE_IDENTIFIER = com.lavasec.tunnel;"))
        XCTAssertFalse(project.contains("PRODUCT_BUNDLE_IDENTIFIER = com.lavasec.qa;"))
        XCTAssertFalse(project.contains("PRODUCT_BUNDLE_IDENTIFIER = com.lavasec.qa.tunnel;"))
        // The TestFlight release workflow that also pins these bundle ids now lives
        // in the private lavasec-runner repo, so that cross-check moved there.
    }

    func testSetupFlowIsFullSheetWithFooterActions() throws {
        let source = try readSource(.reactNativeAccountBackupFlow)
        XCTAssertTrue(source.contains("<FlowSheet footer={footer}>"))
        XCTAssertTrue(try readSource(.reactNativeAppFlows).contains("backupSetup"))
        XCTAssertTrue(try readSource(.reactNativeAccountBackupAdapter).contains("toolbarAction('Back','back'"))
        XCTAssertFalse(try readSource(.backupSetupView).contains("struct BackupSetupView: View"))
    }


    func testPickerReleasesRejectedPresentationsAndDisconnectedScenes() throws {
        let picker = try readSource(.accountBackupSettingsView)
        XCTAssertTrue(picker.contains("UIScene.didDisconnectNotification"))
        XCTAssertTrue(picker.contains("picker.presentingViewController"))
        XCTAssertTrue(picker.contains("guard active === picker, let pending"))
        XCTAssertTrue(picker.contains("NotificationCenter.default.removeObserver"))
    }
}
