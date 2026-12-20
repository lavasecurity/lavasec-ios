import XCTest

/// Structural invariants for the Focus-driven headless warm switch. The switch engine now lives in
/// LavaSecFilterPipeline (`HeadlessFocusFilterSwitchEngine`, LAV-100 Phase 4 — relocated out of the app
/// target so the App Intents extension can drive it with no `AppViewModel`); the foreground reconcile + the
/// foreground-activity publisher + the manual `switchToFilter` stay in `AppViewModel`. The engine has
/// real unit tests (`HeadlessFocusFilterSwitchEngineTests`); these pin its safety-critical wiring as
/// source text (the app-target reconcile is not reachable from `swift test`).
final class FocusFilterSwitchWiringSourceTests: XCTestCase {
    // Engine gates, marker durability, publication and rollback execute in
    // HeadlessFocusFilterSwitchEngineTests. Keep only app/process wiring here.

    func testInactiveAutomatedPreparationFailureDoesNotRollBackSharedSelection() throws {
        let app = try readAppViewModelSource()
        let block = try sourceBlock(
            in: app,
            startingAt: "// Only the current owner may roll back.",
            endingBefore: "private func switchPublicationMatchesLiveConfiguration("
        )
        let inactivityGate = try XCTUnwrap(block.range(of:
            "if !publicationStarted, !stampsForegroundSwitch, UIApplication.shared.applicationState != .active {")?.lowerBound)
        let failureHandling = try XCTUnwrap(block.range(of: "let keepsLocalRecords =")?.lowerBound)
        let rollback = try XCTUnwrap(block.range(
            of: "configuration = applyingFilterPlan(from: previousConfiguration, onto: configuration)",
            range: failureHandling..<block.endIndex)?.lowerBound)
        XCTAssertLessThan(inactivityGate, rollback,
                          "A preparation failure after inactivity must leave the durable selection to the headless writer.")
        let deferred = String(block[inactivityGate..<rollback])
        XCTAssertTrue(deferred.contains("pendingSwitchFilterID = nil"))
        XCTAssertTrue(deferred.contains("return"))
        XCTAssertTrue(deferred.contains("if publicationStarted {"),
                      "A post-write failure must still restore the local selection and roll back durably.")
        XCTAssertTrue(deferred.contains("let rollbackGeneration = configuration.configurationGeneration"))
        XCTAssertTrue(block.contains("persistConfigurationOnly(rejectsAdvancedBeyond: rollbackGeneration)"),
                      "The app rollback must use the same cross-process generation fence as the headless engine.")
    }

    func testForegroundReconcileAppliesThenCompareAndClears() throws {
        let app = try readAppViewModelSource()
        let block = try sourceBlock(
            in: app,
            startingAt: "func reconcilePendingFilterSwitch() async {",
            endingBefore: "func persistSharedState("
        )
        XCTAssertTrue(block.contains("guard !isHeadless, UIApplication.shared.applicationState == .active else { return }"),
                      "A resident background app must not start the foreground cold-rebuild path.")
        XCTAssertTrue(block.contains("guard !isReconcilingPendingFilterSwitch else {"),
                      "Reconcile must guard against overlapping runs.")
        XCTAssertTrue(block.contains("pendingReconcileRerun = true"),
                      "A blocked wake trigger must request a rerun.")
        XCTAssertTrue(block.contains("} while pendingReconcileRerun"),
                      "The in-flight reconcile must loop while a rerun is pending.")
        XCTAssertTrue(block.contains("var remainingReconcilePasses = 2"),
                      "Each synchronous drain must be bounded to the initial pass + one rerun.")
        XCTAssertTrue(block.contains("if pendingReconcileRerun {"),
                      "After the bounded loop, a still-queued rerun must be handled, not dropped.")
        XCTAssertTrue(block.contains("Task { @MainActor [weak self] in await self?.reconcilePendingFilterSwitch() }"),
                      "A queued rerun left at the cap must re-dispatch a fresh reconcile (Codex round-17).")
        XCTAssertTrue(block.contains("PendingFilterSwitchStore.current(in: defaults)"))
        XCTAssertTrue(block.contains("await switchToFilter(id: request.targetFilterID, stampsForegroundSwitch: false)"),
                      "Reconcile must apply via switchToFilter WITHOUT stamping the foreground-switch timestamp.")
        XCTAssertTrue(block.contains("logFocusSwitchEvent(\"reconcile-apply\""),
                      "Reconcile must log each apply for failure-loop observability.")

        XCTAssertFalse(block.contains("guard configuration.hasLavaSecurityPlus"),
                       "Reconcile must NOT Plus-gate the apply — Focus auto-switch is free for all tiers.")
        XCTAssertTrue(block.contains("projectionURL: LavaSecAppGroup.securityGateProjectionURL"))
        let gateIdx = try XCTUnwrap(block.range(of: "SecurityProtectedSurfaceStorage.isProtected(.filterEditing")?.lowerBound)
        // The supersession decision itself (incl. the `<=` exact-tie rule) lives in the SHARED
        // PendingFilterSwitchStore.isSupersededByForegroundSwitch — one behaviorally-tested
        // implementation for this reconcile and the BGTask drain, so the two can never drift.
        XCTAssertTrue(block.contains("PendingFilterSwitchStore.isSupersededByForegroundSwitch(request, in: defaults)"),
                      "Reconcile must decide supersession through the shared predicate, not an inline rule.")
        let staleDropIdx = try XCTUnwrap(block.range(of: "PendingFilterSwitchStore.isSupersededByForegroundSwitch(request, in: defaults)")?.lowerBound)
        XCTAssertFalse(block.contains("scheduleAutomaticBackupAfterConfigurationChange()"))
        let alreadyActiveIdx = try XCTUnwrap(block.range(of: "guard request.targetFilterID != library.activeFilterID else")?.lowerBound)
        let notifyIdx = try XCTUnwrap(block.range(of: "await notifyTunnelSnapshotUpdated()", range: alreadyActiveIdx..<block.endIndex)?.lowerBound)
        let alreadyActiveClearIdx = try XCTUnwrap(block.range(of: "PendingFilterSwitchStore.clearIfMatches(request, in: defaults", range: alreadyActiveIdx..<block.endIndex)?.lowerBound)
        XCTAssertLessThan(notifyIdx, alreadyActiveClearIdx,
                          "The already-active branch must re-notify the tunnel BEFORE clearing the marker.")

        let applyIdx = try XCTUnwrap(block.range(of: "await switchToFilter(id: request.targetFilterID, stampsForegroundSwitch: false)")?.lowerBound)
        XCTAssertLessThan(gateIdx, applyIdx, "The gate + supersession checks must precede applying the switch.")
        XCTAssertLessThan(staleDropIdx, applyIdx, "The stale-marker supersession check must precede applying the switch.")
        XCTAssertTrue(block.contains("guard !isForegroundManualSwitchInFlight else {"),
                      "Reconcile must not apply while a manual switch is in flight (round-18).")
        XCTAssertTrue(block.contains("\"reconcile-deferred-manual-switch-in-flight\""),
                      "The in-flight-manual-switch deferral must be logged.")
        let inFlightDeferIdx = try XCTUnwrap(block.range(of: "guard !isForegroundManualSwitchInFlight else {")?.lowerBound)
        XCTAssertLessThan(inFlightDeferIdx, applyIdx, "The in-flight-manual-switch deferral must precede the apply.")
        XCTAssertTrue(block.contains("guard library.activeFilterID == request.targetFilterID else {"),
                      "Reconcile must verify the switch took effect before clearing the marker.")
        let successGuardIdx = try XCTUnwrap(block.range(of: "guard library.activeFilterID == request.targetFilterID else {", range: applyIdx..<block.endIndex)?.lowerBound)
        let clearIdx = try XCTUnwrap(block.range(of: "PendingFilterSwitchStore.clearIfMatches(request, in: defaults", range: successGuardIdx..<block.endIndex)?.lowerBound)
        XCTAssertLessThan(applyIdx, successGuardIdx, "The success check must follow the apply.")
        XCTAssertLessThan(successGuardIdx, clearIdx, "The marker is cleared only after confirming the switch took effect.")

        // ADOPT a cross-process (extension) commit before deciding: when the on-disk generation is NEWER than
        // ours, the extension switched the filter on disk while this resident app was suspended. Reload to
        // adopt it, then — only on an ACTUAL active-filter change — run the full warm-switch tail. Otherwise
        // the already-active check compares stale in-memory state and cold-recompiles (recompile-on-return).
        XCTAssertTrue(block.contains("SharedFilterStatePersistence.onDiskConfigurationGeneration(at: configurationURL) > configuration.configurationGeneration"),
                      "Reconcile must detect a newer on-disk generation (a cross-process commit) before deciding.")
        // Adopt only a COMPLETED commit: the pointer (flipped LAST) must name the on-disk active filter's
        // artifact. CRUCIALLY this is a guard→return (DEFER), not an if-condition (fall-through): a mid-commit
        // (config-leads-pointer) state must NOT fall through to switchToFilter below, which would race the
        // extension's in-flight commit and cold-recompile (Codex P2). The kept marker + next reconcile adopt it.
        XCTAssertTrue(block.contains("guard let pointerToken = FilterArtifactStore(directoryURL: containerURL).loadArtifactPointer()?.token,")
                        && block.contains("SharedFilterStatePersistence.onDiskActiveFilterCompiledToken(at: filterLibraryURL) == pointerToken"),
                      "The completeness check must be a guard (defer-on-incomplete), requiring the pointer to name the on-disk active filter's token.")
        XCTAssertTrue(block.contains("loadPersistedConfiguration()"),
                      "Reconcile must reload persisted state to adopt a newer on-disk commit.")
        // Re-validate completeness AFTER the reload (closes the check-then-reload TOCTOU: a back-to-back commit
        // can land between the pre-check and the reload). If disk is mid-commit, defer (return) — don't act.
        XCTAssertTrue(block.contains("guard library.filter(id: library.activeFilterID)?.lastCompiledToken")
                        && block.contains("== FilterArtifactStore(directoryURL: containerURL).loadArtifactPointer()?.token else {"),
                      "The adopt must re-validate the reloaded active filter's token against the live pointer and defer if mid-commit.")
        let adoptIdx = try XCTUnwrap(block.range(of: "loadPersistedConfiguration()")?.lowerBound)
        XCTAssertLessThan(adoptIdx, alreadyActiveIdx, "The disk adopt must precede the already-active check.")
        XCTAssertLessThan(adoptIdx, applyIdx, "The disk adopt must precede the switchToFilter fallback.")
        let adoptGateIdx = try XCTUnwrap(block.range(of: "if !isForegroundManualSwitchInFlight,")?.lowerBound)
        XCTAssertLessThan(adoptGateIdx, adoptIdx, "The disk adopt must be skipped while a user switch is in flight.")
        XCTAssertTrue(block.contains("let previousActiveID = library.activeFilterID"),
                      "The adopt must capture the pre-load active filter id to detect a real change.")
        // Gate on an ACTUAL active-filter change (Codex P2): a bare gen-bump rollback (active unchanged) must
        // be a no-op, else a superseded-then-failed switch leaves the rehydration flag stuck.
        XCTAssertTrue(block.contains("if library.activeFilterID != previousActiveID {"),
                      "The tail must run only when the adopt actually changed the active filter.")
        XCTAssertTrue(block.contains("await applyCommittedOnDiskActiveFilter(adoptToken: adoptToken, restoreRequest: restoreRequest)"),
                      "On an actual active-filter change the adopt must run the full warm-switch tail.")
        XCTAssertTrue(block.contains("let adoptToken = configurationReplacementGate.begin()"),
                      "The adopt tail must run under a fresh replacement epoch (begin() — no preparation cover, no recompile).")

        // The adopt TAIL mirrors switchToFilter's warm tail (NOT a piecemeal patch — Codex found 4 gaps doing
        // it piecemeal): apply the on-disk warm snapshot synchronously, rehydrate per-source caches, clear the
        // non-active detail target, notify the tunnel, restore protection. NO persistSharedState (the extension
        // already persisted + flipped) and NO lastForegroundSwitch stamp.
        let adoptTail = try sourceBlock(
            in: app,
            startingAt: "private func applyCommittedOnDiskActiveFilter(",
            endingBefore: "// The headless Focus warm-switch orchestration"
        )
        XCTAssertTrue(adoptTail.contains("warmReusableSnapshotForSwitch(target: target, configuration: configuration)")
                        && adoptTail.contains("applyReusablePreparedSnapshot(reusable)"),
                      "The adopt tail must apply the on-disk filter's warm snapshot synchronously.")
        XCTAssertTrue(adoptTail.contains("configurationReplacementGate.isCurrent(adoptToken)"),
                      "The adopt tail must bail if a newer switch superseded it during the async warm load.")
        XCTAssertTrue(adoptTail.contains("hasPendingWarmSwitchCacheRehydration = true")
                        && adoptTail.contains("rehydrateRuleSetCachesAfterWarmSwitch(switchToken: adoptToken"),
                      "The adopt tail must defer in-place edits + rehydrate the per-source caches.")
        XCTAssertTrue(adoptTail.contains("filterEditTargetID = nil"),
                      "The adopt tail must clear the non-active detail target so the now-active filter isn't treated as non-active.")
        XCTAssertTrue(adoptTail.contains("await notifyTunnelSnapshotUpdated()")
                        && adoptTail.contains("await restoreProtectionIfNeeded(restoreRequest)"),
                      "The adopt tail must notify the tunnel + restore protection (mirrors switchToFilter's tail).")
        XCTAssertFalse(adoptTail.contains("persistSharedState(") || adoptTail.contains("recordForegroundSwitch("),
                       "The adopt tail must NOT re-persist or stamp lastForegroundSwitch — the extension already committed.")
        // Canary: the negative pins above key on these identifiers - if a rename removes
        // one from the pinned source, those pins pass vacuously. Fail here instead, then
        // re-anchor both sides to the new name.
        XCTAssertTrue(app.contains("hasLavaSecurityPlus"))
    }

    func testForegroundSwitchStampIsGuardedAndSingleSited() throws {
        let app = try readAppViewModelSource()
        XCTAssertTrue(app.contains("func switchToFilter(id: String, stampsForegroundSwitch: Bool = true) async"),
                      "switchToFilter must accept a stampsForegroundSwitch flag (default true for genuine user switches).")
        XCTAssertTrue(app.contains("if stampsForegroundSwitch {"),
                      "The lastForegroundSwitch stamp must be guarded so a reconcile-driven apply can't poison it.")
        XCTAssertEqual(app.components(separatedBy: "PendingFilterSwitchStore.recordForegroundSwitch(").count - 1, 1,
                       "Exactly one stamp site (inside switchToFilter, guarded) — no other path may stamp.")
        let switchBlock = try sourceBlock(
            in: app,
            startingAt: "func switchToFilter(id: String, stampsForegroundSwitch: Bool = true) async {",
            endingBefore: "enum SwitchPublication"
        )
        let persistIdx = try XCTUnwrap(switchBlock.range(of: "let publishOutcome = try await persistSharedState(")?.lowerBound)
        let postPersistGateIdx = try XCTUnwrap(switchBlock.range(of: "guard configurationReplacementGate.isCurrent(switchToken),", range: persistIdx..<switchBlock.endIndex)?.lowerBound)
        let stampIdx = try XCTUnwrap(switchBlock.range(of: "PendingFilterSwitchStore.recordForegroundSwitch(")?.lowerBound)
        XCTAssertLessThan(persistIdx, stampIdx, "The stamp must follow the persist (only stamp a switch that durably landed).")
        XCTAssertLessThan(postPersistGateIdx, stampIdx, "The stamp must follow the post-persist gate re-check (only stamp a switch that still owns the gate).")
        XCTAssertTrue(switchBlock.contains("PendingFilterSwitchStore.recordForegroundSwitch(at: switchInitiatedAt"),
                      "The stamp must use the captured initiation instant (switchInitiatedAt), not completion time.")
        XCTAssertFalse(switchBlock.contains("PendingFilterSwitchStore.recordForegroundSwitch(at: Date()"),
                       "The stamp must NOT use a fresh Date() at the commit point (that is completion, not initiation, time).")
        let initiatedCaptureIdx = try XCTUnwrap(switchBlock.range(of: "let switchInitiatedAt = Date()")?.lowerBound)
        let firstPrepareIdx = try XCTUnwrap(switchBlock.range(of: "try await prepareSwitchPublication(")?.lowerBound)
        XCTAssertLessThan(initiatedCaptureIdx, firstPrepareIdx,
                          "switchInitiatedAt must be captured BEFORE the async prepare so it reflects when the user started the switch.")
        XCTAssertLessThan(initiatedCaptureIdx, stampIdx, "The initiation instant must be captured before it is stamped.")
        XCTAssertTrue(switchBlock.contains("isForegroundManualSwitchInFlight = true"),
                      "A genuine user switch must mark itself in flight so the reconcile defers to it (round-18).")
        XCTAssertTrue(switchBlock.contains("isForegroundManualSwitchInFlight = false"),
                      "The in-flight flag must be cleared on exit (defer).")
        XCTAssertTrue(switchBlock.contains("Task { @MainActor [weak self] in await self?.reconcilePendingFilterSwitch() }"),
                      "switchToFilter must re-dispatch a reconcile on exit so a deferred Focus marker isn't stranded (round-18).")
        let inFlightSetIdx = try XCTUnwrap(switchBlock.range(of: "isForegroundManualSwitchInFlight = true")?.lowerBound)
        XCTAssertLessThan(inFlightSetIdx, firstPrepareIdx,
                          "The in-flight flag must be set BEFORE the async prepare (so a reconcile during prepare sees it).")
    }

    func testForegroundActiveMachineryIsRemoved() throws {
        // The state-agnostic switch (no 5-min defer) means the whole foreground-active flag machinery is
        // gone — the app no longer tracks/publishes it. Pin its removal so it can't be reintroduced.
        let app = try readAppViewModelSource()
        XCTAssertFalse(app.contains("setForegroundActive("),
                       "The foreground-active flag is gone — the headless switch is state-agnostic now.")
        XCTAssertFalse(app.contains("refreshForegroundActivityPublication"),
                       "The foreground-active publisher must be removed.")
        XCTAssertFalse(app.contains("foregroundActivityHeartbeatTask"),
                       "The 60s foreground-active heartbeat must be removed (it wrote an unread flag).")
        XCTAssertFalse(app.contains("markAppForegroundActivity"),
                       "markAppForegroundActivity must be removed.")
        let core = try readSource(.focusFilterSwitchCoordination)
        XCTAssertFalse(core.contains("public enum AppForegroundActivityState"),
                       "The AppForegroundActivityState type must be removed.")
    }

    func testForegroundWarmAndReconcileWiredToScenePhase() throws {
        let root = try readSource(.rootView)
        XCTAssertFalse(root.contains("markAppForegroundActivity"),
                       "RootView must no longer set a foreground-active flag (state-agnostic switch).")
        // Becoming active + on appear keep the non-active filters warm so a closed-app switch commits instantly.
        XCTAssertEqual(root.components(separatedBy: "viewModel.warmNonActiveFiltersOnAppForeground()").count - 1, 2,
                       "Becoming active and on appear must warm the non-active filters.")
        XCTAssertTrue(root.contains("await viewModel.reconcilePendingFilterSwitch()"),
                      "A pending Focus switch must be reconciled when the app foregrounds.")
    }

    /// `logFocusSwitchEvent` is called UNCONDITIONALLY from the foreground reconcile, so its DECLARATION
    /// must sit outside every `#if` (only its body may be gated) — otherwise a Release build drops the
    /// declaration and fails to compile.
    func testLogFocusSwitchEventDeclaredOutsideAnyConditionalCompilation() throws {
        let app = try readAppViewModelSource()
        var depth = 0
        var found = false
        var foundAtDepthZero = false
        for rawLine in app.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("func logFocusSwitchEvent(") {
                found = true
                foundAtDepthZero = (depth == 0)
            }
            if line.hasPrefix("#if") {
                depth += 1
            } else if line.hasPrefix("#endif") {
                depth -= 1
            }
        }
        XCTAssertTrue(found, "logFocusSwitchEvent must exist.")
        XCTAssertTrue(foundAtDepthZero,
                      "logFocusSwitchEvent's declaration must be OUTSIDE any #if (only its body gated) or Release won't compile.")
    }

    /// `PendingFilterSwitchStore`'s compare-and-clear is safe ONLY because every IN-APP mutator runs on
    /// the @MainActor. The extension adds a SECOND writer process, so the doc must flag that the
    /// cross-process safety now rests on the focus-switch flock + the marker semantics; pin that the
    /// invariant stays documented (review #5).
    func testPendingSwitchStoreSerializationInvariantIsDocumented() throws {
        let coord = try readSource(.focusFilterSwitchCoordination)
        // EVERY marker mutation takes the shared flock so the cross-process record-vs-clear TOCTOU can't
        // drop a just-recorded request (Codex P2): record (extension/intent process), recordIfMatches (the
        // BGTask replay's compare-and-record — the compare and the write must be one flock-held slice, or
        // an intent's record could land between them and be erased), and clearIfMatches (foreground + the
        // drain's moot-marker clears). Pin the shared lock parameter and the mutation count.
        XCTAssertTrue(coord.contains("FilterPublishLock.withExclusiveLock(at: lockURL)"),
                      "Marker mutations must run under the shared marker flock.")
        XCTAssertEqual(coord.components(separatedBy: "FilterPublishLock.withExclusiveLock(at: lockURL)").count - 1, 3,
                       "record, recordIfMatches, AND clearIfMatches must all take the shared marker flock.")
        XCTAssertTrue(coord.contains("App Intents EXTENSION as a second"),
                      "The doc must flag that the extension is a second writer process (why the flock is needed).")
        // The app side resolves the SAME lock file the engine/extension uses.
        let app = try readAppViewModelSource()
        XCTAssertTrue(app.contains("lockURL: pendingFilterSwitchMarkerLockURL"),
                      "The foreground reconcile must pass the shared marker lock to clearIfMatches.")
        XCTAssertTrue(app.contains("LavaSecAppGroup.pendingFilterSwitchMarkerLockFilename"),
                      "The app must resolve the shared marker lock file constant.")
    }

    func testFocusSwitchEntryDrivesTheSharedEngineThroughOneFactory() throws {
        // The single entry: FocusSwitchEnvironment (Shared/, compiled into BOTH the app and the extension)
        // builds the environment and drives the SAME FilterPipeline engine — no app-target reimpl.
        let envFactory = try readSource(.focusSwitchEnvironment)
        XCTAssertTrue(envFactory.contains("static func performSwitch(")
                        && envFactory.contains("feedback: OutcomeFeedback")
                        && envFactory.contains(") async -> HeadlessFocusSwitchOutcome"),
                      "FocusSwitchEnvironment must expose the single performSwitch entry, taking the per-caller OutcomeFeedback.")
        XCTAssertTrue(envFactory.contains("source: feedback == .systemOwnedDialog ? .shortcut : .focus"))
        XCTAssertTrue(envFactory.contains("HeadlessFocusFilterSwitchEngine.performSwitch(toFilterID: filterID, env: env,"),
                      "FocusSwitchEnvironment.performSwitch must drive the shared FilterPipeline engine.")
        XCTAssertTrue(envFactory.contains("LavaSecAppGroup.focusFilterSwitchLockFilename"),
                      "The environment must wire the dedicated focus-switch lock file.")
        XCTAssertTrue(envFactory.contains("LavaSecAppGroup.configurationWriteLockFilename"),
                      "The environment must wire the cross-process config-write lock (P4c).")
        XCTAssertTrue(envFactory.contains("LavaSecAppGroup.focusDiagnosticOrderingLockFilename"),
                      "The environment must wire the terminal diagnostic-ordering lock.")

        // The dedicated cross-process flock that serializes concurrent headless switches lives IN the
        // engine, so the extension gets it (no app-target dependency).
        let engine = try readSource(.headlessFocusFilterSwitchEngine)
        XCTAssertTrue(engine.contains("flock(descriptor, LOCK_EX)"),
                      "The engine must serialize concurrent headless switches with an exclusive flock.")
        XCTAssertTrue(engine.contains("open(lockURL.path, O_CREAT | O_RDWR"),
                      "O_CREAT only (never createFile) so the flock binds to a shared inode.")

        // The dead app-target LavaWarmSwitchService must be gone (the extension calls the engine directly).
        let app = try readAppViewModelSource()
        XCTAssertFalse(app.contains("enum LavaWarmSwitchService"),
                       "LavaWarmSwitchService must be removed — the App Intents extension drives the engine directly.")
    }

    /// The headless poster and the foreground observer MUST use the same source constants for the Darwin
    /// names, or a rename would silently desync them. The foreground observer stays in the app; the engine
    /// posts the foreground reconcile nudge, while the poll remains the tunnel's adoption mechanism.
    func testDarwinNudgeObserverAndPosterShareTheConstant() throws {
        let app = try readAppViewModelSource()
        XCTAssertTrue(app.contains("focusPendingSwitchObserver = DarwinNotificationObserver("),
                      "The foreground reconcile observer must be registered.")
        XCTAssertTrue(app.contains("name: FocusFilterSwitchSignal.darwinNotificationName"),
                      "The foreground reconcile observer must register the shared Darwin name constant.")
        // The engine's default poster uses the shared notifier for the foreground reconcile nudge.
        let engine = try readSource(.headlessFocusFilterSwitchEngine)
        XCTAssertTrue(engine.contains("DarwinProtectionSignalNotifier().postNotification(named: $0)"),
                      "The engine's default signal poster must use the shared Darwin notifier.")
        XCTAssertTrue(engine.contains("FocusFilterSwitchSignal.darwinNotificationName"),
                      "The engine must post the shared foreground-nudge name on defer.")
    }

    /// P4d: the always-on tunnel adopts a Focus-committed switch by POLLING the on-disk configuration
    /// generation (an extension→idle-tunnel Darwin is unreliable — 0/14 device probes). Pin the dedicated
    /// poll: a ~60s timer, started on tunnel-up and stopped on tunnel-down, that reloads through the
    /// EXISTING reload entry when the generation advances — and assert NO Darwin observer was reintroduced.
    func testTunnelPollsConfigGenerationAndReusesExistingReload() throws {
        let tunnel = try readPacketTunnelProviderSource()
        XCTAssertTrue(tunnel.contains("startFocusConfigurationPoll()"),
                      "The tunnel must start the Focus config poll on tunnel-up.")
        XCTAssertTrue(tunnel.contains("stopFocusConfigurationPoll()"),
                      "The tunnel must stop the Focus config poll on tunnel-down.")
        XCTAssertTrue(tunnel.contains("func reloadSnapshotIfConfigurationGenerationAdvanced()"),
                      "The poll tick must compare the on-disk generation and reload on an advance.")
        XCTAssertTrue(tunnel.contains("requestSnapshotReload(reason: \"focus-config-poll\", force: true)"),
                      "The poll must drive the EXISTING requestSnapshotReload(force:true), not a new reload path.")
        XCTAssertTrue(tunnel.contains("focusConfigurationPollInterval: TimeInterval = 60"),
                      "The poll interval should be ~60s (prompt closed-app switch, negligible cost).")
        // The deliberately-removed, unreliable tunnel-side Darwin observer must NOT be reintroduced.
        XCTAssertFalse(tunnel.contains("CFNotificationCenterAddObserver"),
                       "The tunnel must not re-add a Darwin observer (0/14 device probes — use the poll).")
        // P2 fix: the poll watermark is advanced only on a successful ADOPT (in the snapshot load), never on
        // mere observation — else a poll firing in the extension's config-leads-pointer window would skip
        // the retry. The poll tick must NOT self-assign the watermark.
        // The end marker is the NEXT provider file's header banner, not `private func `. The poll
        // tick is the last declaration in `Provider/PacketTunnelProvider+FocusConfigPoll.swift`,
        // and the access-level widenings the file split required mean the next `private func` is
        // now two files away — that delimiter grew this block from 114 to 494 lines, so the
        // assertions below could be satisfied by another concern's code. The banner ends the block
        // at the file boundary, which is what "the poll body" has always meant.
        let pollBlock = try sourceBlock(
            in: tunnel,
            startingAt: "func reloadSnapshotIfConfigurationGenerationAdvanced() {",
            endingBefore: "// One concern of `PacketTunnelProvider`"
        )
        let beginBlock = try sourceBlock(
            in: tunnel,
            startingAt: "private func nextSnapshotReloadGeneration() -> UInt64",
            endingBefore: "/// Clear the in-flight marker"
        )
        let finishBlock = try sourceBlock(
            in: tunnel,
            startingAt: "private func clearSnapshotReloadInFlight(ifCurrentGeneration generation: UInt64)",
            endingBefore: "func isCurrentSnapshotReloadGeneration"
        )
        let currentBlock = try sourceBlock(
            in: tunnel,
            startingAt: "func isCurrentSnapshotReloadGeneration(_ generation: UInt64)",
            endingBefore: "func invalidateSnapshotReloadGeneration"
        )
        let invalidateBlock = try sourceBlock(
            in: tunnel,
            startingAt: "func invalidateSnapshotReloadGeneration(reason: String)",
            endingBefore: "func loadSnapshotInBackground"
        )
        let watermarkBlock = try sourceBlock(
            in: tunnel,
            startingAt: "func advanceFocusConfigurationWatermark(",
            endingBefore: "/// One poll tick"
        )
        let watermarkAsyncBlock = try sourceBlock(
            in: watermarkBlock,
            startingAt: "dnsStateQueue.async { [weak self] in",
            endingBefore: "\n        }\n    }"
        )
        let finishAsyncBlock = try sourceBlock(
            in: finishBlock,
            startingAt: "dnsStateQueue.async { [weak self] in",
            endingBefore: "\n        }\n    }"
        )
        XCTAssertFalse(pollBlock.isEmpty, "The poll-body extraction must not be empty (guards the assertions below).")

        // PST-7 defense-in-depth: this existing 60s poll must also pick up a mid-session diagnostics-clear
        // whose IPC message was dropped, so the clear is applied MID-SESSION and not only at the next tunnel
        // start. It MUST use `force: false` — force:true was the PST-1 bug (it re-wiped accumulated history on
        // every apply); force:false respects the durable applied-marker so a re-run over an already-satisfied
        // clear is a no-op. The call must sit BEFORE the config-generation guards so it fires every tick.
        XCTAssertTrue(pollBlock.contains("applyDiagnosticsControlIfNeeded(force: false)"),
                      "The poll tick must pick up a mid-session diagnostics-clear via applyDiagnosticsControlIfNeeded(force: false).")
        XCTAssertFalse(pollBlock.contains("applyDiagnosticsControlIfNeeded(force: true)"),
                       "The poll tick must NEVER force:true — that was the PST-1 re-wipe bug (force:false respects the durable marker).")
        let diagApplyIdx = try XCTUnwrap(pollBlock.range(of: "applyDiagnosticsControlIfNeeded(force: false)")?.lowerBound)
        let inFlightReadIdx = try XCTUnwrap(
            pollBlock.range(
                of: "let reloadInFlight = snapshotReloadCoordinator.assumeIsolated { $0.isReloadInFlight }"
            )?.lowerBound
        )
        XCTAssertLessThan(diagApplyIdx, inFlightReadIdx,
                          "The diagnostics apply must run BEFORE the config-generation guards so it fires every tick regardless of a Focus switch.")

        XCTAssertFalse(pollBlock.contains("lastObservedConfigurationGeneration = "),
                       "The poll must NOT advance the watermark on observation (only the adopt point may).")
        // The watermark advances via one guarded helper, called at BOTH adopt points: a full snapshot decode
        // AND the resident-already-satisfies early return (else a config-only / equivalent-filter bump would
        // never advance it, causing a 60s reload and DNS-reset loop).
        XCTAssertTrue(tunnel.contains("self.lastObservedConfigurationGeneration = max(self.lastObservedConfigurationGeneration, adoptedGeneration)"),
                      "The watermark helper must advance to the adopted generation, guarded by the live reload token.")
        XCTAssertEqual(tunnel.components(separatedBy: "self.advanceFocusConfigurationWatermark(").count - 1, 2,
                       "The watermark must advance at BOTH adopt points (full decode + resident-satisfies early return).")
        let watermarkMutation = "self.lastObservedConfigurationGeneration = "
            + "max(self.lastObservedConfigurationGeneration, adoptedGeneration)"
        let watermarkGenerationGuard = "guard self.isCurrentSnapshotReloadGeneration(generation) "
            + "else { return }"
        let watermarkGuardIdx = try XCTUnwrap(
            watermarkAsyncBlock.range(of: watermarkGenerationGuard)?.lowerBound
        )
        let watermarkMutationIdx = try XCTUnwrap(
            watermarkAsyncBlock.range(of: watermarkMutation)?.lowerBound
        )
        XCTAssertLessThan(
            watermarkGuardIdx,
            watermarkMutationIdx,
            "The async watermark mutation must remain fenced by the live reload generation."
        )
        XCTAssertEqual(
            watermarkBlock.components(separatedBy: watermarkMutation).count - 1,
            1,
            "The sole watermark mutation must remain inside the dnsStateQueue.async closure."
        )
        XCTAssertFalse(
            watermarkBlock.contains("Task {"),
            "Watermark advancement must remain in the same dnsStateQueue FIFO as reload completion."
        )

        // The poll must NOT seed the watermark from the on-disk generation at start — that
        // generation may reflect a closed-app switch not yet ADOPTED, and seeding from it would suppress the
        // retry forever. The watermark is left to the startup load's adopt point.
        XCTAssertFalse(tunnel.contains("lastObservedConfigurationGeneration = loadConfiguration()?.configurationGeneration ?? 0"),
                       "startFocusConfigurationPoll must NOT seed the watermark from an unadopted on-disk generation.")

        // The poll must NOT permanently bound a non-adopting generation. A bound
        // suppressed same-generation pointer-flip retries — a pre-flip recompile that transiently failed would
        // record gen N, then the poll would skip N even after the extension flipped current.json for N,
        // stranding the tunnel fail-closed (the extension can't send a provider reload). The retry-until-adopt
        // contract (in-flight-gated) is what correctly picks up the flip, so there is NO non-adopting bound.
        XCTAssertFalse(tunnel.contains("lastNonAdoptingReloadGeneration"),
                       "The poll must NOT bound a non-adopting generation (it would suppress same-generation flip retries).")
        XCTAssertFalse(tunnel.contains("recordNonAdoptingReloadGeneration"),
                       "The non-adopting-generation bound must be fully removed.")

        // The poll must NOT re-request while the latest reload is still running — re-requesting
        // bumps the reload generation and invalidates the in-flight load (a >interval load would never adopt).
        XCTAssertTrue(pollBlock.contains("guard !reloadInFlight else { return }"),
                      "The poll must skip a tick while a snapshot reload is already in flight.")
        XCTAssertTrue(beginBlock.contains("DispatchQueue.getSpecific(key: dnsStateQueueSpecificKey) == true"),
                      "The begin adapter must retain its already-on-queue check.")
        XCTAssertTrue(beginBlock.contains("return dnsStateQueue.sync"),
                      "Off-queue begins must synchronously hop to dnsStateQueue before actor access.")
        XCTAssertTrue(
            beginBlock.contains("return snapshotReloadCoordinator.assumeIsolated { $0.begin() }"),
            "The reload chokepoint must delegate ownership to the coordinator."
        )
        XCTAssertTrue(tunnel.contains("defer { self.clearSnapshotReloadInFlight(ifCurrentGeneration: generation) }"),
                      "The detached load must clear the in-flight marker via defer on every exit path.")
        let coordinatorFinish = "self.snapshotReloadCoordinator.assumeIsolated { $0.finish(generation) }"
        XCTAssertTrue(
            finishAsyncBlock.contains(coordinatorFinish),
            "Coordinator completion must remain inside the dnsStateQueue.async closure."
        )
        XCTAssertEqual(
            finishBlock.components(separatedBy: coordinatorFinish).count - 1,
            1,
            "The sole coordinator finish must remain inside the dnsStateQueue.async closure."
        )
        XCTAssertFalse(
            finishBlock.contains("Task {"),
            "Completion must not use an unsequenced task hop that can overtake the Focus watermark."
        )
        XCTAssertFalse(finishBlock.contains("Task.detached"),
                       "Completion must remain a dnsStateQueue FIFO operation.")
        XCTAssertEqual(tunnel.components(separatedBy: ".finish(generation)").count - 1, 1,
                       "The coordinator finish must have one queue-confined provider chokepoint.")
        XCTAssertTrue(
            currentBlock.contains("DispatchQueue.getSpecific(key: dnsStateQueueSpecificKey) == true"),
            "The current-generation adapter must retain its already-on-queue check."
        )
        XCTAssertTrue(currentBlock.contains("return dnsStateQueue.sync"),
                      "Off-queue generation reads must synchronously hop to dnsStateQueue.")
        XCTAssertTrue(
            currentBlock.contains(
                "return snapshotReloadCoordinator.assumeIsolated { $0.isCurrent(generation) }"
            ),
            "The live-token adapter must read only coordinator state."
        )
        XCTAssertTrue(
            invalidateBlock.contains("DispatchQueue.getSpecific(key: dnsStateQueueSpecificKey) == true"),
            "The invalidate adapter must retain its already-on-queue check."
        )
        XCTAssertTrue(invalidateBlock.contains("dnsStateQueue.async"),
                      "Off-queue invalidation must enqueue on dnsStateQueue.")
        XCTAssertTrue(
            invalidateBlock.contains(
                "let generation = snapshotReloadCoordinator.assumeIsolated { $0.invalidate() }"
            ),
            "Teardown invalidation must supersede work and clear ownership through the coordinator."
        )
        XCTAssertTrue(invalidateBlock.contains("\"generation\": \"\\(generation)\""),
                      "Invalidation logging must preserve the coordinator's returned generation.")
    }

    /// Codex review (lavasec-ios#29): the foreground manual switch must treat an `.abortedSuperseded`
    /// artifact-publish (a concurrent cross-process Focus commit won the active-filter race, so the flip
    /// was degrade-aborted and the live pointer names the Focus target) as a DEFERRED, non-winning switch —
    /// not a false success. It must surface the PublishOutcome from persistSharedState and, on abort,
    /// dismiss the cover + return early (no foreground-switch stamp, no "Success" toast), letting the
    /// re-dispatched reconcile adopt the genuinely-newer on-disk selection.
    func testForegroundSwitchTreatsAbortedSupersededFlipAsDeferredNotSuccess() throws {
        let app = try readAppViewModelSource()

        // persistSharedState must SURFACE the publish outcome (not discard it) so the caller can react.
        XCTAssertTrue(app.contains("@discardableResult\n    func persistSharedState("),
                      "persistSharedState must be @discardableResult so the 13 non-switch callers stay byte-identical while switchToFilter can read the outcome.")
        XCTAssertTrue(app.contains(") async throws -> FilterSnapshotPreparationService.PublishOutcome {"),
                      "persistSharedState must return the PublishOutcome of the artifact flip.")
        XCTAssertTrue(app.contains("publishOutcome = try await persistPreparedSnapshotArtifacts("),
                      "The flip outcome must be captured, not discarded.")

        let block = try sourceBlock(
            in: app,
            startingAt: "func switchToFilter(id: String, stampsForegroundSwitch: Bool = true) async {",
            endingBefore: "private func prepareSwitchPublication("
        )
        XCTAssertTrue(block.contains("let publishOutcome = try await persistSharedState(")
                        && block.contains("preparedSnapshot: publication.preparedSnapshot"),
                      "switchToFilter must capture persistSharedState's outcome.")
        XCTAssertTrue(block.contains("if case .abortedSuperseded = publishOutcome {"),
                      "switchToFilter must branch on an aborted (cross-process-superseded) flip.")

        // The abort branch must precede the success path (stamp + 'Success'), and early-return.
        let gateIdx = try XCTUnwrap(block.range(of: "guard configurationReplacementGate.isCurrent(switchToken),")?.lowerBound)
        let abortIdx = try XCTUnwrap(block.range(of: "if case .abortedSuperseded = publishOutcome {")?.lowerBound)
        let stampIdx = try XCTUnwrap(block.range(of: "PendingFilterSwitchStore.recordForegroundSwitch(at: switchInitiatedAt")?.lowerBound)
        let successToastIdx = try XCTUnwrap(block.range(of: "message: \"Success\"")?.lowerBound)
        XCTAssertLessThan(gateIdx, abortIdx,
                          "The in-process supersession gate guard must precede the cross-process abort dismiss, so a newer in-process cover-driving switch is never clobbered (Codex #29 follow-up).")
        XCTAssertLessThan(abortIdx, stampIdx, "The aborted-flip branch must come before the foreground-switch stamp.")
        XCTAssertLessThan(abortIdx, successToastIdx, "The aborted-flip branch must come before the Success toast.")
        let abortArm = try sourceBlock(in: block, startingAt: "if case .abortedSuperseded = publishOutcome {", endingBefore: "// Stamp the foreground switch time")
        XCTAssertTrue(abortArm.contains("return"),
                      "The aborted-flip branch must early-return (defer to the reconcile) rather than stamping success.")
        XCTAssertTrue(abortArm.contains("isFilterPreparationScreenPresented = false"),
                      "The aborted-flip branch must dismiss the preparation cover.")
        let staleWriteArm = try sourceBlock(
            in: block,
            startingAt: "if failureError is SharedFilterStatePersistence.StaleBaseGenerationError {",
            endingBefore: "let keepsLocalRecords ="
        )
        XCTAssertTrue(staleWriteArm.contains("library.setActiveFilter(id: previousActiveID)"))
        XCTAssertTrue(staleWriteArm.contains("isFilterPreparationScreenPresented = false"))
        XCTAssertTrue(staleWriteArm.contains("filterPreparationState = .idle"))
        XCTAssertTrue(staleWriteArm.contains("return"))
        XCTAssertFalse(staleWriteArm.contains("persistConfigurationOnly("))
        XCTAssertFalse(staleWriteArm.contains(".failed("))
        XCTAssertFalse(staleWriteArm.contains("ProtectionHapticFeedback.play"))
    }

    /// A Focus-driven reconcile apply (`switchToFilter(stampsForegroundSwitch: false)`) must be SILENT —
    /// no full-screen preparation cover, no "Success" modal, no haptic — mirroring the committed-adopt
    /// path (`applyCommittedOnDiskActiveFilter`). Surfacing that modal for an automation the user did not
    /// initiate is what popped a "Success" page every time the app was opened after a Focus switch. Pin
    /// that every cover-driving UI mutation in the switch is gated on the stampsForegroundSwitch-derived
    /// flag, so a genuine user switch still shows the cover while the reconcile replay does not.
    func testProgrammaticFocusApplySuppressesPreparationCover() throws {
        let app = try readAppViewModelSource()
        let block = try sourceBlock(
            in: app,
            startingAt: "func switchToFilter(id: String, stampsForegroundSwitch: Bool = true) async {",
            endingBefore: "enum SwitchPublication"
        )

        // The cover-suppression flag is DERIVED from stampsForegroundSwitch (only the reconcile passes
        // false), so a user switch keeps the cover and the automated replay drops it — no new call arg.
        XCTAssertTrue(block.contains("let presentsPreparationCover = stampsForegroundSwitch"),
                      "switchToFilter must derive presentsPreparationCover from stampsForegroundSwitch.")

        // A silent apply drives no cover, so it claims the replacement gate as a non-cover-driver.
        XCTAssertTrue(block.contains("configurationReplacementGate.begin(ownsPreparationCover: presentsPreparationCover)"),
                      "A silent Focus apply must claim the replacement gate as a non-cover-driver.")

        // Every cover / Success-state / haptic mutation must sit behind the flag: the initial cover
        // presentation, the saving-progress churn, the gone/frozen failure arm, the Success block, and
        // the catch-failure arm — five gates in switchToFilter today.
        XCTAssertGreaterThanOrEqual(
            block.components(separatedBy: "if presentsPreparationCover {").count - 1, 5,
            "The initial cover, the saving-progress churn, the gone/frozen failure arm, the Success block, and the catch-failure arm must each be gated on presentsPreparationCover.")

        // The Success confirmation ("message: \"Success\"" + the success haptic) must be NESTED inside a
        // gate, not merely preceded by one: take the nearest preceding gate-open and verify the gate has
        // not closed before the Success line (opens >= closes on the span between them).
        let successIdx = try XCTUnwrap(block.range(of: "message: \"Success\"")?.lowerBound)
        let gateOpen = try XCTUnwrap(
            block.range(of: "if presentsPreparationCover {", options: .backwards, range: block.startIndex..<successIdx),
            "The Success cover + haptic must be preceded by an if presentsPreparationCover gate.")
        let between = block[gateOpen.upperBound..<successIdx]
        XCTAssertGreaterThanOrEqual(
            between.filter { $0 == "{" }.count, between.filter { $0 == "}" }.count,
            "The Success cover + haptic must be NESTED inside the if presentsPreparationCover block (the gate must not close before it).")

        // The cold-compile progress is silenced too by threading the flag into prepareSwitchPublication.
        XCTAssertTrue(block.contains("presentsPreparationCover: presentsPreparationCover"),
                      "switchToFilter must pass presentsPreparationCover into prepareSwitchPublication.")

        // Beyond suppressing the state write, a silent apply must not PAY the presenter's phase-
        // visibility holds — those sleeps only pace an on-screen cover, so on a coverless Focus apply
        // they are dead time that keeps the previous filter active longer. The presenter is built with
        // the flag, and both present() and holdCurrentPhaseIfNeeded() short-circuit their sleeps on it.
        XCTAssertTrue(block.contains("FilterPreparationProgressPresenter(presentsCover: presentsPreparationCover)"),
                      "switchToFilter must build the presenter with presentsCover: presentsPreparationCover so a silent apply skips the holds.")
        let presenterBlock = try sourceBlock(
            in: app,
            startingAt: "final class FilterPreparationProgressPresenter {",
            endingBefore: "func sleep("
        )
        XCTAssertTrue(presenterBlock.contains("guard presentsCover else { return }"),
                      "present() must skip its phase-hold sleep when no cover is presented.")
        XCTAssertTrue(presenterBlock.contains("guard presentsCover, phaseStartedAt != nil"),
                      "holdCurrentPhaseIfNeeded() must skip its hold when no cover is presented.")

        let prepareBlock = try sourceBlock(
            in: app,
            startingAt: "private func prepareSwitchPublication(",
            endingBefore: "func warmReusableSnapshotForSwitch("
        )
        XCTAssertTrue(prepareBlock.contains("presentsPreparationCover: Bool"),
                      "prepareSwitchPublication must accept the presentsPreparationCover flag.")
        XCTAssertTrue(prepareBlock.contains("if presentsPreparationCover, self.configurationReplacementGate.isCurrent(switchToken),"),
                      "prepareSwitchPublication must gate its cold-compile progress churn on the flag.")

        // The reconcile is the caller that passes stampsForegroundSwitch:false (⇒ silent).
        let reconcileBlock = try sourceBlock(
            in: app,
            startingAt: "func reconcilePendingFilterSwitch() async {",
            endingBefore: "func persistSharedState("
        )
        XCTAssertTrue(reconcileBlock.contains("await switchToFilter(id: request.targetFilterID, stampsForegroundSwitch: false)"),
                      "The reconcile replay must drive the silent (stampsForegroundSwitch:false) apply.")
    }

    func testSwitchPreparationProgressKeepsEntryIdentityAcrossWarmLookup() throws {
        let app = try readAppViewModelSource()
        let entry = try sourceBlock(
            in: app,
            startingAt: "func switchToFilter(id: String, stampsForegroundSwitch: Bool = true) async {",
            endingBefore: "enum SwitchPublication"
        )
        XCTAssertTrue(sourceContainsInOrder([
            "let switchToken = configurationReplacementGate.begin(ownsPreparationCover: presentsPreparationCover)",
            "preparationAttemptID = filterDrafts.preparationPresentation.id",
            "try await prepareSwitchPublication(",
            "switchToken: switchToken",
            "preparationAttemptID: preparationAttemptID"
        ], in: entry))
        let preparation = try sourceBlock(
            in: app,
            startingAt: "private func prepareSwitchPublication(",
            endingBefore: "func warmReusableSnapshotForSwitch("
        )
        XCTAssertTrue(preparation.contains("switchToken: Int"))
        XCTAssertTrue(preparation.contains("preparationAttemptID: UUID?"))
        // A warm lookup suspends. Reading the current epoch or attempt afterward
        // could adopt a newer replacement's authority instead of this switch's.
        XCTAssertFalse(preparation.contains("configurationReplacementGate.epoch"))
        XCTAssertFalse(preparation.contains("= filterDrafts.preparationPresentation.id"))
        XCTAssertTrue(sourceContainsInOrder([
            "await warmReusableSnapshotForSwitch(",
            "reportProgress:",
            "self.configurationReplacementGate.isCurrent(switchToken)",
            "self.filterDrafts.preparationPresentation.id == preparationAttemptID",
            "self.filterPreparationState = state"
        ], in: preparation))
    }

    // MARK: - Source introspection helpers
}
