import XCTest

final class BackupRestoreReviewSourceTests: XCTestCase {
    func testUnlockOnlyPresentsReviewAndConfirmationIsASeparateAction() throws {
        let source = try readSource(.backupRestoreView)
        let prepare = try sourceBlock(in: source, startingAt: "func prepareRestore()", endingBefore: "func confirmRestore()")
        XCTAssertTrue(prepare.contains("backup.prepareEncryptedBackupRestore("))
        XCTAssertTrue(prepare.contains("review = prepared"))
        XCTAssertFalse(prepare.contains("confirmPreparedBackupRestore("))
        XCTAssertTrue(source.contains("backup.confirmPreparedBackupRestore(id: review.id, resolverChangeConfirmed: resolverChangeConfirmed)"))
    }

    func testReviewRendersBothSidesOfRecordingAndDNSChanges() throws {
        let source = try readSource(.backupRestoreView)
        XCTAssertTrue(source.contains("let a = plan.previousConfiguration, b = plan.configuration"))
        for field in ["keepFilteringCounts", "keepDomainDiagnostics", "keepNetworkActivity", "keepLavaGuardProgress"] {
            XCTAssertTrue(source.contains("a.\(field)")); XCTAssertTrue(source.contains("b.\(field)"))
        }
        XCTAssertTrue(source.contains("savedCustomDNS(a), savedCustomDNS(b)"))
        XCTAssertTrue(source.contains("c.customResolverName"))
        XCTAssertTrue(source.contains("c.fallbackCustomResolverName"))
        XCTAssertTrue(source.contains("!$0.plan.requiresResolverConfirmation || resolverChangeConfirmed"))
    }

    func testLibraryReviewShowsOrderEvenWhenPerFilterContentsAreUnchanged() throws {
        let source = try readSource(.backupRestoreView)
        XCTAssertTrue(source.contains("orderedFilters(plan.previousLibrary)"))
        XCTAssertTrue(source.contains("orderedFilters(plan.library)"))
        let order = try sourceBlock(in: source, startingAt: "private func orderedFilters(", endingBefore: "private func blocklistName(")
        XCTAssertTrue(order.contains("library.filters.enumerated()")); XCTAssertFalse(order.contains("sorted"))
    }

    func testReviewShowsUnlocksSeparatelyFromTheRecordingPreference() throws {
        let source = try readSource(.backupRestoreView)
        XCTAssertTrue(source.contains("unlocks(a.lavaGuardUnlocks), unlocks(b.lavaGuardUnlocks)"))
    }

    func testReviewUsesTheReviewedCustomNamesAndDisclosesContentVersionChanges() throws {
        let source = try readSource(.backupRestoreView)
        XCTAssertTrue(source.contains("blocklistName(for: $0, in: change.before)"))
        XCTAssertTrue(source.contains("blocklistName(for: $0, in: change.after)"))
        XCTAssertTrue(source.contains("if !change.changedCustomContentVersionIDs.isEmpty"))
        let name = try sourceBlock(in: source, startingAt: "private func blocklistName(",
                                    endingBefore: "private func domains(")
        let customName = try XCTUnwrap(name.range(of: "filter?.customBlocklists.first(where:")?.lowerBound)
        let fallback = try XCTUnwrap(name.range(of: "?? viewModel.blocklistName(for: id)")?.lowerBound)
        XCTAssertLessThan(customName, fallback)
    }

    func testCustomSourceReviewExposesTheParsingFormatOnBothSides() throws {
        let source = try readSource(.backupRestoreView)
        XCTAssertTrue(source.contains("$0.parseFormat.rawValue"))
        XCTAssertTrue(source.contains("customSources(change.before?.customBlocklists ?? [])"))
        XCTAssertTrue(source.contains("customSources(change.after?.customBlocklists ?? [])"))
    }

    func testReviewSeparatesDomainAdditionsAndRemovalsFromUnchangedEntries() throws {
        let source = try readSource(.backupRestoreView)
        for field in ["addedAllowedDomains", "removedAllowedDomains", "addedBlockedDomains", "removedBlockedDomains"] { XCTAssertTrue(source.contains("change.selectionDiff.\(field)")) }
        XCTAssertTrue(source.contains("if !added.isEmpty")); XCTAssertTrue(source.contains("if !removed.isEmpty"))
        XCTAssertTrue(source.contains("domains(Set(added))")); XCTAssertTrue(source.contains("domains(Set(removed))"))
    }

    func testReviewIsConsumedBeforeApplyAndCannotEnableCloudBackup() throws {
        let confirm = try sourceBlock(in: readSource(.backupController), startingAt: "func confirmPreparedBackupRestore(")
        XCTAssertTrue(sourceContainsInOrder(["pending.review.id == id", "hub.isConfigurationReplacementCurrent",
            "try hub.validateBackupRestorePlan", "self.pending = nil", "try Task.checkCancellation()",
            "try await hub.applyReviewedBackup", "await hub.notifyTunnelSnapshotUpdatedAfterRestore()"], in: confirm))
        XCTAssertFalse(confirm.contains("saveEnvelope"))
    }

    func testDurableApplyFailurePreservesBackupCommitAndReportsPartialCompletion() throws {
        let hub = try readAppViewModelSource()
        let apply = try sourceBlock(in: hub, startingAt: "func applyReviewedBackup(",
                                    endingBefore: "// MARK: - LavaSecurity+ hub bridge")
        let durable = try sourceBlock(in: apply,
                                      startingAt: "if configuration.configurationGeneration > generationBeforeRestorePersist",
                                      endingBefore: "} else {")
        XCTAssertTrue(durable.contains("completion = .filteringNeedsAttention"))
        XCTAssertFalse(durable.contains("throw error"))
        XCTAssertTrue(apply.contains("return completion"))
        let view = try readSource(.backupRestoreView)
        XCTAssertTrue(view.contains("restoreStatus = completion == .complete ? .success : .restoredNeedsAttention"))
        XCTAssertTrue(view.contains("\"Backup restored\""))
        XCTAssertTrue(view.contains("\"Filtering could not update.\""))
    }

    func testDismissalAndCancelledUnlockDiscardOnlyTheirOwnReview() throws {
        let source = try readSource(.backupRestoreView)
        XCTAssertTrue(source.contains("restoreTask?.cancel()"))
        XCTAssertTrue(source.contains("if let review { backup.discardPreparedBackupRestore(id: review.id) }"))
        XCTAssertTrue(source.contains("guard !Task.isCancelled, !retired, isCurrentVisit()"))
        XCTAssertTrue(source.contains("backup.discardPreparedBackupRestore(id: prepared.id)"))
        let discard = try sourceBlock(in: try readSource(.backupController), startingAt: "func discardPreparedBackupRestore(", endingBefore: "func confirmPreparedBackupRestore(")
        XCTAssertTrue(discard.contains("if pending?.review.id == id")); XCTAssertTrue(discard.contains("pending = nil"))
    }


    func testFailedRestoreRevertsStagedEditsAndDisclosesSavedDNSRows() throws {
        let hub = try readSource(.appViewModelHubBridges)
        XCTAssertTrue(sourceContainsInOrder(["libraryOriginatesFromLaunchReseed = suppressionBeforeRestore",
            "configuration = configurationBeforeRestore", "library = libraryBeforeRestore",
            "filterDrafts.restoreSessions(draftsBeforeRestore)", "if error is SharedFilterStatePersistence.StaleBaseGenerationError"], in: hub))
        XCTAssertTrue(sourceContainsInOrder(["configuration = plan.configuration", "previous?.cacheIdentity != source.cacheIdentity",
            "cachedBlockRuleSets[source.id] = nil", "rebuildEnabledBlockRules()", "preparedSnapshotForCurrentConfiguration()",
            "coversEnabledBlocklists(in: configuration)", "FilterRuleBudget.fitsTierBudget", "preparedSnapshot: snapshot",
            "if outcome != .published", "(cachedBlockRuleSets, localCustomRuleCounts) = previousCaches"], in: hub))
        let restore = try readSource(.backupRestoreView)
        XCTAssertTrue(restore.contains("dnsResolutionSelections.enumerated()"))
        XCTAssertTrue(restore.contains("state(selection.isEnabled)"))
    }
}
