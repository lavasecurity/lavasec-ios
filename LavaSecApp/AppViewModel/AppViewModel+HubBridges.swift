import Darwin
import Foundation
import Combine
import SwiftUI
import UIKit
@preconcurrency import CoreHaptics
@preconcurrency import NetworkExtension
@preconcurrency import UserNotifications
import LavaSecKit
import LavaSecFilterPipeline
import LavaSecAppServices

// MARK: - Catalog sync bridge

// CatalogController owns only single-flight/cancellation and sync presentation. The one bridge
// method `applyCatalogSyncResult` (AppViewModel+LavaGuardProgress.swift) remains the complete
// AppViewModel transaction boundary for shared catalog metadata,
// artifact publication, persistence, cache recovery, tunnel notification, warming, and protection.
extension AppViewModel: CatalogSyncTransactionBridging {}

// MARK: - Backup hub bridge

extension AppViewModel: BackupHubBridging {
    func makeBackupConfigurationPayload() throws -> BackupConfigurationPayload {
        guard !sharedStateUnavailableAtLoad else { throw LavaSecAppError.sharedStateUnavailable }
        return BackupConfigurationPayload(
            configuration: configuration,
            catalogVersionHint: catalogVersion,
            filterLibrary: library
        )
    }

    func beginConfigurationReplacement() -> Int {
        configurationReplacementGate.begin()
    }

    func isConfigurationReplacementCurrent(_ token: Int) -> Bool {
        configurationReplacementGate.isCurrent(token)
    }

    func notifyTunnelSnapshotUpdatedAfterRestore() async {
        await notifyTunnelSnapshotUpdated()
    }

    func prepareBackupRestorePlan(_ payload: BackupConfigurationPayload) throws -> BackupRestorePlan {
        try BackupRestorePlan(
            payload: payload, currentConfiguration: configuration, currentLibrary: library,
            supportsDNSOverQUIC: supportsDNSOverQUIC
        )
    }

    func validateBackupRestorePlan(_ plan: BackupRestorePlan, resolverChangeConfirmed: Bool) throws {
        guard !sharedStateUnavailableAtLoad, let containerURL = LavaSecAppGroup.containerURL else {
            throw LavaSecAppError.sharedStateUnavailable
        }
        guard SharedFilterStatePersistence.onDiskConfigurationGeneration(
            at: containerURL.appendingPathComponent(LavaSecAppGroup.configurationFilename)
        ) == plan.previousConfiguration.configurationGeneration else {
            throw BackupRestorePlanError.staleReview
        }
        try plan.validateConfirmation(
            currentConfiguration: configuration, currentLibrary: library,
            resolverChangeConfirmed: resolverChangeConfirmed
        )
    }

    /// Applies the confirmed, validated pair through the existing config-first persistence owner.
    func applyReviewedBackup(
        _ plan: BackupRestorePlan, replacementToken: Int, resolverChangeConfirmed: Bool
    ) async throws -> BackupRestoreCompletion {
        do {
            guard isConfigurationReplacementCurrent(replacementToken) else {
                throw EncryptedBackupError.supersededByConcurrentConfigurationChange
            }
            try validateBackupRestorePlan(plan, resolverChangeConfirmed: resolverChangeConfirmed)
        } catch {
            throw ReviewedBackupApplyError.rejectedBeforeWrite(error)
        }
        let configurationBeforeRestore = configuration
        let libraryBeforeRestore = library
        let draftsBeforeRestore = filterDrafts.sessions
        let previousCaches = (cachedBlockRuleSets, localCustomRuleCounts)
        let previousRules = (blockRules, compiledRuleCount, protectedRuleCount, compiledBlocklistRuleCount)
        configuration = plan.configuration
        library = plan.library
        // Never publish the previous filter's merged rules under the restored identity.
        // A custom source ID can survive a URL, parser or content change between exports.
        for source in configuration.customBlocklists {
            let previous = configurationBeforeRestore.customBlocklists.first { $0.id == source.id }
            if previous?.cacheIdentity != source.cacheIdentity || hasPendingWarmSwitchCacheRehydration {
                cachedBlockRuleSets[source.id] = nil
                localCustomRuleCounts[source.id] = nil
            }
        }
        rebuildEnabledBlockRules()
        let snapshot = preparedSnapshotForCurrentConfiguration()
        let ready = snapshot.summary.coversEnabledBlocklists(in: configuration)
            && FilterRuleBudget.fitsTierBudget(recordedTotal: snapshot.summary.tierBudgetRuleCount,
                                               maxFilterRules: configuration.limits.maxFilterRules)
        // Restore replaces the whole library, so every per-filter draft + the detail target are
        // stale — wipe them so a preserved edit can't overwrite the just-restored state.
        filterDrafts.resetSessions()
        // A reviewed import replaces any launch-time recovery seed.
        // Clear its durable marker only after the pair lands (INV-PERSIST-2).
        // pinned: RebootFirstUnlockGuardSourceTests.testAutomaticBackupIsSuppressedWhileLibraryOriginatesFromLaunchReseed
        let suppressionBeforeRestore = libraryOriginatesFromLaunchReseed
        // Artifact publication can throw after the pair lands, so generation advancement,
        // rather than the thrown error alone, determines durable ownership (INV-PERSIST-2).
        // pinned: RebootFirstUnlockGuardSourceTests.testAutomaticBackupIsSuppressedWhileLibraryOriginatesFromLaunchReseed
        let generationBeforeRestorePersist = configuration.configurationGeneration
        var completion: BackupRestoreCompletion = ready ? .complete : .filteringNeedsAttention
        do {
            let outcome = try await persistSharedState(
                preparedSnapshot: snapshot,
                prioritizesConfigurationDurability: true,
                expectedConfigurationGeneration: plan.previousConfiguration.configurationGeneration
            )
            if outcome != .published { completion = .filteringNeedsAttention }
        } catch {
            if configuration.configurationGeneration > generationBeforeRestorePersist {
                // The restored pair IS durably down (a post-pair step failed) — the on-disk
                // library is user-authoritative, so the suppression and its marker lift
                // despite the error.
                clearLibraryOriginatesFromLaunchReseed()
                if !configuration.keepLavaGuardProgress { clearSudokuGameState() }
                completion = .filteringNeedsAttention
            } else {
                // No complete pair was confirmed. Retain reseed suppression; a config-only
                // partial write is reconciled by the normal next-launch migration.
                libraryOriginatesFromLaunchReseed = suppressionBeforeRestore
                // No staged edits may leak into a later ordinary save after a failed restore.
                configuration = configurationBeforeRestore
                library = libraryBeforeRestore
                filterDrafts.restoreSessions(draftsBeforeRestore)
                (cachedBlockRuleSets, localCustomRuleCounts) = previousCaches
                (blockRules, compiledRuleCount, protectedRuleCount, compiledBlocklistRuleCount) = previousRules
                if error is SharedFilterStatePersistence.StaleBaseGenerationError {
                    throw ReviewedBackupApplyError.rejectedBeforeWrite(BackupRestorePlanError.staleReview)
                }
                throw error
            }
        }
        if !configuration.keepLavaGuardProgress { clearSudokuGameState() }
        // The restored pair is durably on disk — drop the suppression and its marker.
        clearLibraryOriginatesFromLaunchReseed()
        // The rebuild above already updated the compiled count for this selection.
        reconcileTierBudgetStatusAfterPlanOrRestoreChange()
        return completion
    }
}

// MARK: - LavaSecurity+ hub bridge

extension AppViewModel: LavaSecurityPlusHubBridging {
    var hasLavaSecurityPlus: Bool {
        configuration.hasLavaSecurityPlus
    }

    /// Applies the entitlement outcome to the persisted plan. The paid flag drives
    /// app-side tier limits and UI; the tunnel never reads isPaid for FEATURE gating,
    /// but it does enforce the derived `limits.maxFilterRules` as the INV-TIER-1
    /// serve cap. Persist the flag so the status survives launches, but do NOT signal
    /// a configuration reload — that reapplies tunnel network settings (a visible
    /// reconnect) and would fire spuriously on every entitlement change. (Moved with
    /// the code from the pre-peel applyLavaSecurityPlusEntitlement; the controller
    /// keeps the do/catch + paywall message semantics around this call.)
    func persistPaidPlanFlag(_ isPaid: Bool) throws {
        // ROLLED BACK ON A FAILED WRITE, like every other in-memory mutation that precedes a
        // persist here. Without it this method leaves `configuration` describing a write that
        // did not happen: `isPaid` false and `chainedUpstreamEnabled` cleared in memory while
        // disk still says otherwise. Staging's own re-check then reads the in-memory value,
        // reports "chaining was switched off" and tells the operator to stage again — about a
        // rotation that IS still enabled on disk and will latch at the next restart
        // (Codex, PR #519). Rolling back is the fix rather than having staging re-read the
        // durable state, because the divergence is what is wrong: the same argument the
        // staging path's own rollback comment makes.
        let previousIsPaid = configuration.isPaid
        let previousChainedUpstreamEnabled = configuration.chainedUpstreamEnabled
        configuration.isPaid = isPaid
        // INV-CHAIN-2 convergence. A lapse makes chaining unavailable, and a stored flag that
        // can never be honoured is worse than none: Settings would read on while nothing
        // happens. Reconcile BEFORE the persist below so the lapse and the disable land as a
        // single atomic configuration write — a second write here would mean a second
        // generation bump, a second cross-process lock, and a second backup schedule for one
        // Bool, and would leave a window where the flag outlives the entitlement on disk.
        //
        // Safety does not depend on this. The tunnel's start latch refuses chained mode on an
        // ineligible device independently (INV-CHAIN-1), so this is convergence of the stored
        // preference, not enforcement.
        // pinned: ChainedUpstreamReconcileSourceTests.testALapseClearsTheChainingFlagInTheSameWrite
        reconcileChainedUpstreamAfterEligibilityChange(reason: "plan-changed")
        do {
            try persistConfigurationOnly()
        } catch {
            // READ BEFORE RESTORING. The reconcile emits `chained-upstream-disabled` exactly
            // when it turned the flag off, which is visible only while the flag is still off
            // — after the restore, `previousChainedUpstreamEnabled && !configuration...` is
            // `x && !x` and can never fire. The first version of this retraction did the
            // check after the restore and was dead code: it claimed to fix the misleading
            // log and changed nothing (Codex and Kilo, PR #519, independently).
            //
            // Not simply `previousChainedUpstreamEnabled` either, which is the tempting
            // one-token fix: `persistPaidPlanFlag(true)` also runs this reconcile, and an
            // already-enabled upstream that stays enabled logs no disable — so that
            // condition would retract an event nobody wrote.
            let didDisable = previousChainedUpstreamEnabled && !configuration.chainedUpstreamEnabled
            configuration.isPaid = previousIsPaid
            configuration.chainedUpstreamEnabled = previousChainedUpstreamEnabled
            // AND RETRACT THE BREADCRUMB. `reconcileChainedUpstreamAfterEligibilityChange`
            // has already written `chained-upstream-disabled` to the device log by this
            // point, so a rollback that restores only the flags leaves diagnostics asserting
            // a disable that did not survive — misdirecting an investigation of this exact
            // failed write (Codex, PR #519). A compensating event rather than deferring the
            // original: the reconcile mutates and the CALLER persists, so it cannot know
            // whether the write landed, and every other caller would have to learn to log.
            // The log is append-only, so retraction is the honest shape.
            if didDisable {
                logVPNDebugEvent("chained-upstream-disable-rolled-back", details: [
                    "reason": "plan-changed",
                ])
            }
            throw error
        }
        // INV-TIER-1 downgrade reconciliation: a lapse shrinks the budget under the
        // ACTIVE filter with no compile anywhere on the path (this call is the entire
        // downgrade), so surface the over-budget state on the existing status surface
        // now — deliberately deferred-in-effect, still no reload/reconnect: the
        // publish/reuse/serve gates make the cap bite at the next natural compile
        // point, this line just tells the user why before that happens. An
        // already-resident tunnel snapshot keeps serving until that point (the
        // INV-TIER-1 resident carve-out) — extra filtering, never fail-open.
        reconcileTierBudgetStatusAfterPlanOrRestoreChange()
        if previousIsPaid != configuration.isPaid || previousChainedUpstreamEnabled != configuration.chainedUpstreamEnabled {
            refreshDNSSettingsPresentation()
        }
    }
}

// MARK: - Diagnostics hub bridge

// The hub side of the Phase D4 diagnostics/bug-report peel (DiagnosticsController owns
// the store lifecycle, clears, bug-report draft/send, and rage-shake routing; see
// DiagnosticsHubBridging's protocol doc in DiagnosticsController.swift). Conformance
// lives in this file so the bridge can reach the hub's own state — the
// compiler-enforced boundary is the protocol surface, which is exactly the diagnostics
// cluster's historical non-diagnostics couplings: the two config keep-flags (read +
// persist-only write), the VPN-status file-ownership signal, tunnel messaging, the
// vpnMessage banner, the cross-feature clears (network activity, LavaGuard progress),
// the report-surfaces refresh, the compiled-snapshot capture, and the wide-hub-state
// bug-report bundle ASSEMBLY kept hub-side by design (bridge-width judgement: peeling
// it would have needed a sprawling read surface — configuration, catalog, health,
// status, rule counts — for one function). `refreshReports`,
// `clearNetworkActivityLog(notifyTunnel:)`, `clearLavaGuardProgress()`, and
// `isAccountDeveloper` are witnessed by the hub's existing members in the class's other files.
extension AppViewModel: DiagnosticsHubBridging {
    var keepsDomainDiagnostics: Bool {
        configuration.keepDomainDiagnostics
    }

    var keepsFilteringCounts: Bool {
        configuration.keepFilteringCounts
    }

    /// True while the tunnel may still write diagnostics.json (UX-4 / PST-3): the whole
    /// NON-stopped lifecycle, not just `.connected` — see the ownership comment in the
    /// controller's `refreshDiagnostics`.
    var isProtectionStopPending: Bool {
        isProtectionStopPendingStatus(vpnStatus)
    }

    /// Writes the keep-counts flag and persists config-only. The flag only gates the
    /// app/tunnel's local-log recording; the controller keeps the reload-message +
    /// clear semantics around this call (moved with the code from the pre-peel
    /// setKeepFilteringCounts).
    func persistKeepFilteringCountsFlag(_ keepFilteringCounts: Bool) throws {
        configuration.keepFilteringCounts = keepFilteringCounts
        try persistConfigurationOnly()
    }

    /// Same funnel for the keep-domain-history flag (pre-peel setKeepDomainDiagnostics).
    func persistKeepDomainDiagnosticsFlag(_ keepDomainDiagnostics: Bool) throws {
        configuration.keepDomainDiagnostics = keepDomainDiagnostics
        try persistConfigurationOnly()
    }

    /// Relay onto the hub-owned provider-message channel (the full-signature
    /// sendTunnelMessage — internal since the class spans files — keeps its default fallback
    /// copy + latency tracing; the explicit
    /// nil operationID selects that overload — same defaults as every pre-peel call
    /// site — instead of recursing into this wrapper).
    func sendTunnelMessage(_ message: String) async {
        await sendTunnelMessage(message, operationID: nil)
    }

    /// The clears' failure surface stays the hub's banner (vpnMessage), exactly where
    /// the pre-peel clear flows wrote it.
    func presentVPNMessage(_ message: String, isError: Bool) {
        vpnMessage = message
        vpnMessageIsError = isError
    }

    func currentFilterSnapshot() -> FilterSnapshot {
        currentSnapshot()
    }

    /// The bug-report bundle ASSEMBLY — a SNAPSHOT of wide hub state, kept hub-side by
    /// design (Phase D4 bridge-width judgement). The controller passes in everything it
    /// owns (`BugReportBundleInputs`): the prepared heavy inputs (UR-5 cache) plus the
    /// live local-observability reads (its DiagnosticsStore, the LAV-92/93 gap record,
    /// the incident-ledger report view). Body otherwise verbatim from the pre-peel
    /// makeBugReportBundle(context:inputs:).
    func makeBugReportBundle(
        context: BugReportContext,
        inputs: BugReportBundleInputs
    ) -> BugReportBundle {
        let identity = PreparedFilterSnapshotIdentity.make(
            configuration: configuration,
            catalog: currentCatalog
        )
        let snapshotVersion = String(identity.fingerprint.prefix(12))
        let affectedSiteDecision = BugReportAffectedSiteFilterDecision.make(
            rawAffectedSite: context.normalizedAffectedSite,
            snapshot: inputs.snapshot
        )

        let focusDiagnostics = focusDiagnosticsUnderConsent
        return BugReportBundle(
            context: context,
            app: BugReportAppSnapshot(
                version: Self.bundleInfoValue("CFBundleShortVersionString"),
                build: Self.bundleInfoValue("CFBundleVersion")
            ),
            device: BugReportDeviceSnapshot(
                iosVersion: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
                deviceFamily: Self.deviceFamilyDescription(UIDevice.current.userInterfaceIdiom),
                locale: Locale.current.identifier
            ),
            vpn: BugReportVPNSnapshot(
                status: vpnStatusReportDescription(vpnStatus),
                resolverPreset: configuration.resolverDiagnosticDisplayName,
                health: tunnelHealth
            ),
            filters: BugReportFilterSummary(
                catalogVersion: catalogVersion,
                enabledListIDs: configuration.enabledBlocklistIDs.sorted(),
                snapshotVersion: snapshotVersion,
                compiledRuleCount: compiledRuleCount,
                blocklistRuleCount: compiledBlocklistRuleCount,
                customBlocklistCount: configuration.customBlocklists.count,
                enabledCustomBlocklistCount: configuration.customBlocklists.filter {
                    configuration.enabledBlocklistIDs.contains($0.id)
                }.count,
                affectedSiteDecision: affectedSiteDecision
            ),
            diagnostics: inputs.diagnostics,
            localHistoryEnabled: configuration.keepDomainDiagnostics,
            debugLogEntries: inputs.debugLogEntries,
            selfReconnectTimes: inputs.selfReconnectTimes,
            // Privacy-safe Focus-switch diagnostic (LAV-100 Phase 4): the extension records the last
            // attempt's outcome to the shared app group, so a closed-app failure is debuggable from the
            // (Release) bug report without a device or the QA device log.
            lastFocusSwitch: focusDiagnostics.last,
            lastFocusFailure: focusDiagnostics.failure,
            recentFilterSwitches: focusDiagnostics.recent,
            selfReconnectGap: inputs.selfReconnectGap,
            recentIncidents: inputs.recentIncidents
        )
    }
}

// MARK: - Customization hub bridge

// The hub side of the Phase D5 customization peel (CustomizationController owns the
// preference cluster; see CustomizationHubBridging's protocol doc in
// CustomizationController.swift). Conformance lives in this file so the bridge can
// reach the hub's own state — the compiler-enforced boundary is the protocol
// surface, which is exactly the customization cluster's historical non-customization
// couplings: the configuration's Plus flag / unlock ledger / keep-progress flag and the
// hub-owned LavaGuard progress (availability inputs), the Live Activity device-class
// gate + reconcile, and the contextual notification-permission request.
// `hasLavaSecurityPlus` (shared with LavaSecurityPlusHubBridging), `lavaGuardProgress`
// (the stored @Published in AppViewModel.swift), `canOfferLiveActivities`, and
// `reconcileLiveActivity()` (AppViewModel+LiveActivity.swift)
// are witnessed by the hub's existing members.
extension AppViewModel: CustomizationHubBridging {
    var lavaGuardUnlocks: LavaGuardAchievementLedger {
        configuration.lavaGuardUnlocks
    }

    var keepsLavaGuardProgress: Bool {
        configuration.keepLavaGuardProgress
    }

    /// The contextual permission request for an enabled Customization → Notifications
    /// toggle — the same hub-owned controller onboarding's request goes through, so
    /// there is one notification-authorization path.
    @discardableResult func requestNotificationAuthorization() async -> Bool {
        await protectionUserNotifications.requestAuthorization()
    }
}

// Read-only inputs for the independently owned draft editor.
extension AppViewModel: FilterDraftContextProviding {
    func draftRuleBudgetRejection(for ids: Set<String>) -> String? {
        enabledIDsExceedSoftRuleBudget(ids) ? filterRuleBudgetMessage() : nil
    }

    func draftCustomBlocklistDisplayKey(for source: CustomBlocklistSource) -> String {
        customBlocklistDisplayKey(for: source)
    }
}

// MARK: - Library presentation bridge

// Read-only state plus complete existing native operations. The screen never gets
// a configuration setter, write lock, replacement token, or persistence primitive.
extension AppViewModel: FilterLibraryHubBridging {
    func applyLibraryFilter(id: String) async {
        await switchToFilter(id: id, stampsForegroundSwitch: true)
    }
    var libraryMaximumFilters: Int { configuration.limits.maxFilters }
    var libraryHasPlus: Bool { configuration.hasLavaSecurityPlus }
    var libraryChanges: AnyPublisher<Void, Never> { objectWillChange.eraseToAnyPublisher() }
}
