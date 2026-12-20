import XCTest

/// Cross-process ownership pins; backup cryptography and persistence retain their
/// executable controller/storage suites, while RN flow behavior is tested in Jest.
final class AccountBackupSessionSourceTests: XCTestCase {
    func testCredentialAtomUsesSafeNativeContainmentForHostedSwiftUI() throws {
        let source = try readSource(.reactNativeBackupCredentials)
        XCTAssertTrue(source.contains("LavaNativeContainment.update(controller, in: self)"))
        XCTAssertTrue(source.contains("LavaNativeContainment.remove(controller)"))
        XCTAssertTrue(source.contains("guard bounds.width > 0, let controller, controller.parent != nil else { return }"))
        XCTAssertFalse(source.contains("addChild(controller)"))
        XCTAssertFalse(source.contains("addSubview(hosted.view)"))
    }

    func testPresentationProjectionContainsNoUnlockMaterial() throws {
        let source = try readSource(.reactNativeAppAccountBackup)
        let projection = try sourceBlock(in: source, startingAt: "func projection()", endingBefore: "extension LavaAppBridge")
        for secret in ["recoveryPhrase", "recoveryWords", "credentialID", "prfOutput", "restoreSecret"] {
            XCTAssertFalse(projection.contains(secret), secret)
        }
        XCTAssertFalse(projection.contains("bridge.model.account"))
        XCTAssertTrue(projection.contains("r?.reviewProjection()"))
    }

    func testCommandsRecheckVisitAfterAuthentication() throws {
        let source = try readSource(.reactNativeAppAccountBackup)
        let command = try sourceBlock(in: source, startingAt: "func accountBackupCommand(")
        XCTAssertTrue(sourceContainsInOrder([
            "try await authorize(.appSettings",
            "self.flow?.id == flow.id, canReadPresentation(.appSettings)",
            "let owner = accountBackupOwner(flow)",
            "guard owner.isCurrent"
        ], in: command))
    }

    func testCloseRetiresOnlyTheExistingCurrentOwnerBeforeAuthentication() throws {
        let source = try readSource(.reactNativeAppAccountBackup)
        let command = try sourceBlock(in: source, startingAt: "func accountBackupCommand(")
        XCTAssertTrue(sourceContainsInOrder([
            #"input["id"] as? String == flow.id.uuidString"#,
            #"["backupSetup", "backupRestore"].contains(flow.name)"#,
            #"if action == "close""#
        ], in: command))
        let cleanup = try sourceBlock(in: command, startingAt: #"if action == "close""#, endingBefore: "try await authorize(.appSettings")
        XCTAssertTrue(sourceContainsInOrder([
            "if let owner = accountBackupSession",
            "owner.id == flow.id", "owner.kind == flow.name", "owner.isCurrent",
            "owner.setup?.canClose != false, owner.restore?.isRestoring != true",
            "retireAccountBackup(flow.id); self.flow = nil", "return NSNull()"
        ], in: cleanup))
        XCTAssertFalse(cleanup.contains("accountBackupOwner("))
        XCTAssertFalse(cleanup.contains("authorize("))
        XCTAssertTrue(source.contains("bridge?.flow?.id == id"))
        let flows = try readSource(.reactNativeAppFlows)
        XCTAssertTrue(flows.contains(#"accountBackupCommand(["id": flow.id.uuidString, "command": ["action": "close"]])"#))
    }

    func testCredentialAtomRetainsOnlyAdmittedAllOffFrame() throws {
        let source = try readSource(.reactNativeBackupCredentials)
        XCTAssertTrue(source.contains("UIApplication.willResignActiveNotification"))
        XCTAssertTrue(source.contains("UIApplication.protectedDataWillBecomeUnavailableNotification"))
        XCTAssertTrue(source.contains("exactOwner, hasAcceptedDisplay, !bridge.security.backgroundPrivacyCoverRequired"))
        XCTAssertTrue(source.contains("controller?.viewIfLoaded?.isUserInteractionEnabled = false; controller?.viewIfLoaded?.accessibilityElementsHidden = true"))
        XCTAssertTrue(source.contains("hasAcceptedDisplay = false; controller?.viewIfLoaded?.isHidden = true"))
        XCTAssertTrue(source.contains("session.setPastedPhrase($0)"))
        XCTAssertTrue(source.contains("if mayInteract()"))
    }

    func testSessionPublicationRefreshesNativeDismissalGates() throws {
        let bridge = try sourceBlock(in: readSource(.reactNativeAppBridge), startingAt: "func publish() -> String", endingBefore: "private func publishPrivacyBoundary()")
        XCTAssertTrue(sourceContainsInOrder(["objectWillChange.send()", "let value = snapshot()"], in: bridge))
        let host = try readSource(.reactNativeAppHost)
        XCTAssertTrue(host.contains("bridgeStateSubscription = LavaAppBridge.shared.objectWillChange.sink"))
        XCTAssertTrue(host.contains("self?.updateFlowModalState()"))
        XCTAssertTrue(host.contains("bridge.accountBackupBlocksDismissal(flow.id)"))
        XCTAssertTrue(host.contains("bridge.importSession?.canDismiss == false"))
    }

    func testNativeSessionsFenceAsyncCompletionsAndDiscardExactPreparedReview() throws {
        let setup = try readSource(.backupSetupView)
        let bridge = try readSource(.reactNativeAppAccountBackup)
        XCTAssertTrue(bridge.contains("isCurrentVisit: { [weak self] in self?.isCurrent == true }"))
        XCTAssertTrue(bridge.contains("mayAccessCredentials: { [weak self] in self?.mayAccessCredentials == true }"))
        XCTAssertTrue(setup.contains("guard !Task.isCancelled, !retired, isCurrentVisit(), step == .overview"))
        XCTAssertTrue(setup.contains("guard !Task.isCancelled, !retired, isCurrentVisit(), step == .validatePasskey"))
        let restore = try readSource(.backupRestoreView)
        // A passkey assertion can complete before Lava is active again: the completion is
        // fenced on the visit, and the read fence still guards entry and the projection.
        XCTAssertTrue(restore.contains("guard !Task.isCancelled, !retired, isCurrentVisit() else { backup.discardPreparedBackupRestore(id: prepared.id)"))
        XCTAssertTrue(restore.contains("if error is CancellationError || !isCurrentVisit() { restoreStatus = .cancelled }"))
        XCTAssertTrue(restore.contains("guard canContinue, review == nil, !retired, isCurrent() else { return }"))
        XCTAssertTrue(bridge.contains("isCurrentVisit: { [weak self] in self?.isCurrent == true }, isCurrent: { [weak self] in self?.mayAccessCredentials == true }"))
        XCTAssertTrue(bridge.contains("contains(flow.name), canReadPresentation(.appSettings) else { return nil }"))
        XCTAssertTrue(restore.contains("backup.discardPreparedBackupRestore(id: prepared.id)"))
        XCTAssertTrue(restore.contains("backup.discardPreparedBackupRestore(id: review.id)"))
        XCTAssertTrue(restore.contains("restoreTask?.cancel()"))
    }

    func testInlineSystemTextPreservesNativeWrappingWithoutOwningTheInfoPanel() throws {
        let native = try readSource(.reactNativeInlineSymbolText)
        XCTAssertTrue(native.contains("Text(Image(systemName: symbol)).foregroundColor"))
        XCTAssertTrue(native.contains(#"+ Text(" \(title)").foregroundColor"#))
        XCTAssertTrue(native.contains(".fixedSize(horizontal: false, vertical: true)"))
        XCTAssertTrue(native.contains("host.sizeThatFits(in: CGSize(width: bounds.width"))
        XCTAssertTrue(native.contains("self.measurementID == id, self.reportedID == id"))
        XCTAssertTrue(native.contains("self.bounds.width == accepted.width"))
        XCTAssertFalse(native.contains("LavaInfoPanel"))
        XCTAssertFalse(native.contains("description:"))
        let adapter = try readSource(.reactNativeInlineSymbolTextAdapter)
        XCTAssertTrue(adapter.contains("value.measurementID===current.current"))
        XCTAssertTrue(adapter.contains("Math.abs(value.width-width)<.5"))
        let flow = try readSource(.reactNativeFlowInfo)
        XCTAssertTrue(flow.contains("return <Panel warning={warning}>"))
        XCTAssertTrue(flow.contains("<InlineSymbolText title={title} symbol={icon??''}"))
        XCTAssertTrue(flow.contains("fontSize={17} fontWeight=\"semibold\""))
    }
}
