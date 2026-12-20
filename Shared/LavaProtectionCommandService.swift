import ActivityKit
import CoreFoundation
import Darwin
import Foundation
import LavaSecKit
import NetworkExtension

enum LavaProtectionCommandService {
    private static let commandCoordinator = LavaProtectionCommandCoordinator()
    private static let liveActivityUpdateCoordinator = LavaProtectionLiveActivityUpdateCoordinator()

    // The lease expires only as crash recovery. Both restart and automatic restore renew it while
    // their async operation remains live, so neither can age out underneath long filter preparation.
    // A killed owner releases the other path after at most this short stale window.
    private static let protectionLifecycleLeaseDuration: TimeInterval = 30
    private static let protectionLifecycleLeaseRenewalIntervalNanoseconds: UInt64 = 5_000_000_000
    // A peer may be suspended while holding the short shared-state flock. Direct Restart owns the
    // longer mutation fence while reconciling that transient conflict, but it must not retain that
    // fence indefinitely: ten busy probes give an ordinary transaction roughly one second to finish,
    // then Restart fails closed and leaves its durable deadline/lease to expire.
    private static let protectionLifecycleStateLockMaximumBusyAttempts = 10
    private static let protectionLifecycleStateLockRetryDelayNanoseconds: UInt64 = 100_000_000

    static func currentExternalRestartGeneration(now: Date? = nil) -> String? {
        (try? withProtectionLifecycleTransaction(now: now) { store, _ in
            try store.currentExternalRestartGeneration()
        }) ?? nil
    }

    /// Strict generation capture for work that will mutate NetworkExtension only after an
    /// asynchronous gate resolves. The wrapper preserves a legitimate initial `nil`; storage/lock
    /// failure throws and therefore cannot be mistaken for that initial generation.
    static func captureExternalRestartGeneration(
        now: Date? = nil
    ) throws -> ProtectionExternalRestartGenerationSnapshot {
        try withProtectionLifecycleTransaction(now: now) { store, _ in
            try store.captureExternalRestartGeneration()
        }
    }

    static func claimAutomaticRestoreLease(
        expectedExternalRestartGeneration: String?,
        now: Date? = nil
    ) -> ProtectionLifecycleLease? {
        (try? withProtectionLifecycleTransaction(now: now) { store, _ in
            try store.claimAutomaticRestore(
                expectedExternalRestartGeneration: expectedExternalRestartGeneration,
                leaseDuration: protectionLifecycleLeaseDuration
            )
        }) ?? nil
    }

    @discardableResult
    static func renewProtectionLifecycleLease(
        _ lease: ProtectionLifecycleLease,
        now: Date? = nil
    ) -> Bool {
        (try? withProtectionLifecycleTransaction(now: now) { store, _ in
            try store.renew(lease, leaseDuration: protectionLifecycleLeaseDuration)
        }) ?? false
    }

    /// Extends a live lease while the caller already owns the long-running lifecycle fence.
    /// A false store result is the actual owner/token CAS loss; only the short state-lock's typed
    /// `.busy` result is retried, and its async delay remains cancellation-aware.
    private static func renewProtectionLifecycleLeaseWithRetry(
        _ lease: ProtectionLifecycleLease
    ) async throws {
        let renewal = try await ProtectionLifecycleStateTransaction.retryingBusyRenewal(
            maximumBusyAttempts: protectionLifecycleStateLockMaximumBusyAttempts,
            retryDelayNanoseconds: protectionLifecycleStateLockRetryDelayNanoseconds
        ) {
            try withProtectionLifecycleTransaction(now: nil) { store, _ in
                try store.renew(lease, leaseDuration: protectionLifecycleLeaseDuration)
            }
        }
        switch renewal {
        case .renewed:
            return
        case .ownershipLost:
            throw RestartError.lifecycleLeaseLost
        }
    }

    @discardableResult
    static func releaseProtectionLifecycleLease(
        _ lease: ProtectionLifecycleLease,
        now: Date? = nil
    ) async -> Bool {
        await Task.detached(priority: .utility) {
            (try? await ProtectionLifecycleStateTransaction.retryingBusy(
                maximumBusyAttempts: protectionLifecycleStateLockMaximumBusyAttempts,
                retryDelayNanoseconds: protectionLifecycleStateLockRetryDelayNanoseconds
            ) {
                try withProtectionLifecycleTransaction(now: now) { store, _ in
                    try store.release(lease)
                }
            }) ?? false
        }.value
    }

    static func startProtectionLifecycleLeaseRenewal(
        _ lease: ProtectionLifecycleLease
    ) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: protectionLifecycleLeaseRenewalIntervalNanoseconds)
                } catch {
                    return
                }
                do {
                    try await renewProtectionLifecycleLeaseWithRetry(lease)
                } catch {
                    return
                }
            }
        }
    }

    private static func withProtectionLifecycleTransaction<T>(
        now: Date?,
        _ body: (ProtectionLifecycleLeaseStore, Date) throws -> T
    ) throws -> T {
        guard let containerURL = LavaSecAppGroup.containerURL else {
            throw ProtectionLifecycleStateTransactionError.missingContainer
        }
        let lockURL = containerURL.appendingPathComponent(
            LavaSecAppGroup.protectionCommandLockFilename
        )
        return try ProtectionLifecycleStateTransaction.withRequiredExclusiveLock(at: lockURL) {
            // Production callers omit `now`, so the clock is sampled only after the nonblocking
            // flock acquisition succeeds. Explicit values remain available for deterministic tests.
            let transactionNow = now ?? Date()
            let storage = try ProtectionFileKeyValueStorage(
                fileURL: containerURL.appendingPathComponent(
                    LavaSecAppGroup.protectionLifecycleStateFilename
                )
            )
            let store = ProtectionLifecycleLeaseStore(
                storage: storage,
                // The required cross-process file lock already encloses the complete fresh-read /
                // mutate / atomic-write transaction. The package store remains independently
                // testable and must not try to acquire a second lock here.
                lock: ProtectionNoopCriticalSectionLock(),
                clock: LavaProtectionCommandClock(now: transactionNow)
            )
            let result = try body(store, transactionNow)
            try storage.persistIfNeeded()
            return result
        }
    }

    private static func protectionLifecycleMutationLockURL() throws -> URL {
        guard let containerURL = LavaSecAppGroup.containerURL else {
            throw ProtectionLifecycleStateTransactionError.missingContainer
        }
        return containerURL.appendingPathComponent(
            LavaSecAppGroup.protectionLifecycleMutationLockFilename
        )
    }

    private static func acquireProtectionLifecycleMutationFence(
        wait: Bool
    ) throws -> ProtectionLifecycleMutationFenceHandle? {
        try ProtectionLifecycleMutationFence.acquire(
            lockFileURL: protectionLifecycleMutationLockURL(),
            wait: wait
        )
    }


    /// Holds the shared kernel fence for one complete ordinary in-app lifecycle action. Direct
    /// Restart acquires this same fence before its generation-rotating claim, so a busy restart
    /// performs no work and leaves the generation unchanged. Foreground actions retry with
    /// nonblocking probes so an already-accepted Restart can finish before the user's queued action
    /// runs; the MainActor is never blocked on `flock`.
    @MainActor
    static func withExclusiveProtectionLifecycleMutation<T>(
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        try await ProtectionLifecycleMutationFence.withExclusiveMutation(
            lockFileURL: protectionLifecycleMutationLockURL(),
            waitUntilAvailable: true,
            operation: operation
        )
    }

    /// Uses the same mutation inode for a fresh foreground on-demand read and its synchronous
    /// cache/reducer admission. The admission can spawn an arm, but must not await it here.
    @MainActor
    static func refreshOnDemandStateForForegroundRepair<Snapshot>(
        validateOwnership: @escaping @MainActor () -> Bool,
        readState: @escaping @MainActor () async throws -> Snapshot,
        applyState: @escaping @MainActor (Snapshot) -> Void
    ) async throws {
        try await ProtectionOnDemandArm.refreshForForegroundRepair(
            lockFileURL: protectionLifecycleMutationLockURL(),
            validateOwnership: validateOwnership,
            readState: readState,
            applyState: applyState
        )
    }

    /// Runs an automatic-restore preference/tunnel mutation only while its logical lease and
    /// non-expiring kernel fence are both owned. The fence is acquired before the lease renewal,
    /// matching the explicit-restart lock order and preventing inversion.
    @MainActor
    static func withProtectionLifecyclePreferenceMutation(
        validateOwnership: @escaping @MainActor () -> Bool,
        operation: @escaping @MainActor () async throws -> Void
    ) async throws {
        try await ProtectionLifecycleMutationFence.withOwnedMutation(
            lockFileURL: protectionLifecycleMutationLockURL(),
            validateOwnership: validateOwnership,
            operation: operation
        )
    }

    /// Serializes a delayed chained-establishment terminal against direct App Intent restart.
    /// The shared mutation fence is acquired before the strict generation comparison, matching
    /// restart's mutation-fence → lifecycle-state lock order. Same-process foreground contention
    /// is retried asynchronously; a stale identity, rotated/unreadable generation, or cancellation
    /// fails closed. The complete callback remains fenced across suspension.
    @MainActor
    static func withProtectionLifecycleDescendantMutation<T>(
        capturedGeneration: ProtectionExternalRestartGenerationSnapshot,
        validateLocalOwnership: @escaping @MainActor () -> Bool,
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        try await ProtectionLifecycleMutationFence.withDescendantMutation(
            lockFileURL: protectionLifecycleMutationLockURL(),
            validateLocalOwnership: validateLocalOwnership,
            validateExternalGeneration: {
                try withProtectionLifecycleTransaction(now: nil) { store, _ in
                    try store.matchesExternalRestartGeneration(capturedGeneration)
                }
            },
            operation: operation
        )
    }

    // commandID threads the caller's operation id into the pause store's
    // duplicate-command dedup, so a re-delivered command (stale intent retry,
    // double-dispatched action) cannot mint a second revision.
    static func perform(
        _ request: LavaLiveActivityActionRequest,
        now: Date = Date(),
        commandID: String? = nil
    ) async throws {
        log("perform-begin", details: ["request": request.rawValue])

        // Reconnect is not a pause-store command — it restarts the tunnel. Handle
        // it directly (the LiveActivityIntent runs in the app process, which holds
        // the NetworkExtension entitlement) and skip the pause/revision pipeline.
        if request == .reconnect {
            do {
                try await performReconnect()
                log("perform-finished", details: ["request": request.rawValue])
            } catch {
                log("perform-error", details: [
                    "request": request.rawValue,
                    "error": String(describing: error)
                ])
                throw error
            }
            return
        }

        do {
            let outcome = try await commandCoordinator.perform(request, now: now, commandID: commandID)
            await liveActivityUpdateCoordinator.schedule(outcome.activityUpdate)

            // Tell the RUNNING tunnel the shared pause state just changed so it re-reads the store
            // and (re)arms — or cancels — its `protectionPauseResumeTimer`. That timer is the ONLY
            // thing that fires `PacketTunnelProvider.postPauseEndedNotification()` on expiry, so a
            // pause STARTED from the Live Activity / Dynamic Island while the app is closed would
            // otherwise never surface the "Protection resumed" banner: this service writes the pause
            // to the App Group + ActivityKit but the tunnel only learns of it lazily on its next DNS
            // hot-path refresh, which does NOT arm the timer. AppViewModel already sends this same
            // message from the in-app pause path (notifyTunnelProtectionPauseUpdated); the intent
            // path went through this service instead and skipped it (Codex, #364 follow-up). Best-
            // effort and idempotent (the tunnel handler just refreshes pause state), so an unchanged/
            // duplicate command or a not-connected tunnel is a harmless no-op. Reconnect returned
            // earlier — it restarts the tunnel, which re-arms the timer via the startTunnel path.
            await notifyTunnelPauseStateChanged()

            log("perform-finished", details: [
                "request": request.rawValue,
                "revision": String(outcome.activityUpdate.revision)
            ])
        } catch {
            log("perform-error", details: [
                "request": request.rawValue,
                "error": String(describing: error)
            ])
            throw error
        }
    }

    private static func applyCommand(
        _ request: LavaLiveActivityActionRequest,
        now: Date,
        commandID: String?
    ) throws -> LavaProtectionCommandOutcome {
        try LavaProtectionCommandFileLock.withExclusiveLock {
            let defaults = LavaSecAppGroup.sharedDefaults
            // The cross-process file lock is already held, so the stores run with
            // a no-op critical section. The LavaSecKit stores are the single
            // owners of key layout, revisions, dedup, and session binding; this
            // service keeps the lock, auth denial, signaling, and Live Activity
            // outcomes.
            let storage = ProtectionUserDefaultsStorage(defaults: defaults)
            let sessionStore = ProtectionSessionStore(
                storage: storage,
                lock: ProtectionNoopCriticalSectionLock()
            )
            let pauseStore = ProtectionPauseStore(
                storage: storage,
                lock: ProtectionNoopCriticalSectionLock(),
                clock: LavaProtectionCommandClock(now: now)
            )

            switch request {
            case .pauseFiveMinutes, .pauseTenMinutes, .pauseFifteenMinutes, .pauseConfigured:
                guard let duration = resolvedPauseDuration(for: request, defaults: defaults) else {
                    log("perform-missing-duration", details: ["request": request.rawValue])
                    return try currentActivityOutcome(pauseStore: pauseStore, reason: "missing-duration")
                }

                return try pauseProtection(
                    for: duration,
                    defaults: defaults,
                    sessionStore: sessionStore,
                    pauseStore: pauseStore,
                    commandID: commandID
                )
            case .resume:
                return try resumeProtection(
                    sessionStore: sessionStore,
                    pauseStore: pauseStore,
                    commandID: commandID
                )
            case .reconnect:
                // Handled earlier in perform(); unreachable here. Return the
                // current state defensively rather than mutating pause state.
                return try currentActivityOutcome(pauseStore: pauseStore, reason: "reconnect-unexpected")
            }
        }
    }

    // Restart the tunnel for an explicit Dynamic Island "Restart" tap.
    //
    // The Restart control is always offered in the `.on` state, so the tunnel is
    // usually already connected — a bare `startVPNTunnel()` would be a no-op there
    // and never actually restart anything. So this performs a real stop → wait →
    // start, tearing the provider down and bringing it back (fresh resolvers,
    // cleared wedges). Connect-On-Demand is deliberately left untouched: disabling
    // it would risk leaving protection un-armed if this background-woken intent's
    // execution window expires before it could be re-enabled.
    //
    // loadAllFromPreferences is scoped to this app's NE configurations, so the
    // first manager is Lava's. The non-Sendable manager never crosses a
    // continuation boundary (Swift 6): each step runs a synchronous closure on a
    // freshly loaded manager and returns only Sendable values.
    enum RestartError: Error {
        /// The shared App Group marker location is unavailable, so an explicit restart must not
        /// stop the live tunnel without first advancing the terminal-failure retry boundary.
        case markerUnavailable
        /// The tunnel never confirmed a full stop within the wait window, so an
        /// explicit start could not be issued safely.
        case stopTimedOut
        /// This suspended owner expired and a newer lifecycle action took over.
        case lifecycleLeaseLost
    }

    private static func performReconnect() async throws {
        // App-hosted Live Activity intents can be suspended too. Obtain execution time before
        // claimRestartInFlight takes the raw fence; extension-hosted calls retain their host's
        // execution lifetime. Cleanup below still owns the fence through non-cancellable callbacks.
        // pinned: ProtectionLifecycleExecutionSourceTests.testDirectRestartAlsoObtainsExecutionTimeBeforeTakingItsRawFence
        try await ProtectionLifecycleExecution.run {
            try await performReconnectWithExecutionTime()
        }
    }

    // A connecting NE session has no connectedDate. Require a renewal from the
    // same blocked provider after observing startup, before claiming any mutation.
    private static func liveRestartGrant() async throws -> ProtectionStatusPublication? {
        guard let grant = LavaSecAppGroup.readProtectionStatusPublication(),
              grant.displaysReconnect(clock: ProtectionStatusPublicationClock.capture()) else { return nil }
        guard grant.status == .networkSetupBlocked else { return grant }
        let status = await currentTunnelStatus()
        guard status == .connecting || status == .reasserting else { return nil }
        let start = ProtectionStatusPublicationClock.capture()
        // One forced renewal plus timer leeway and time for the shared write.
        let polls = Int((ProtectionStatusPublication.heartbeatSeconds + 2) * 4)
        for _ in 0..<polls {
            try await Task.sleep(nanoseconds: 250_000_000)
            guard let current = LavaSecAppGroup.readProtectionStatusPublication(),
                  current.continuesReconnect(grant) else { return nil }
            let clock = ProtectionStatusPublicationClock.capture()
            if current.continuousNanoseconds >= start.continuousNanoseconds,
               current.pendingStartupStatus(clock: clock, notBefore: start.date) == .networkSetupBlocked {
                return current
            }
        }
        return nil
    }

    private static func performReconnectWithExecutionTime() async throws {
        // Claim the in-flight slot. This rejects a second concurrent / re-delivered
        // Restart, and (load-bearing) lets the app's status reconcile report
        // `.restarting` for the duration: the restart's own stop→start emits
        // NEVPNStatusDidChange, and without this the in-process reconcile would
        // recompute `.on`/end and clobber the transient. Stored as a deadline so a
        // killed background window auto-clears it.
        guard let grant = try await liveRestartGrant() else { return }
        guard let claimedRestart = try await claimRestartInFlight(window: Self.restartingStaleWindow, grant: grant) else {
            log("reconnect-already-in-flight")
            return
        }
        let leaseRenewal = startProtectionLifecycleLeaseRenewal(claimedRestart.lifecycleLease)

        // Show transient "Restarting…" feedback for the multi-second restart. Safe
        // to push (unlike ambient status) because the Restart tap woke this app
        // process. The deadline travels in `resumeDate`: the widget advances
        // `.restarting → .on` on its own 1s clock once it passes, so even if this
        // process is killed before the restore below runs, the Dynamic Island can't
        // get stranded on "Restarting…".
        await updateLiveActivities(
            protectionState: .restarting,
            resumeDate: claimedRestart.deadline
        )

        do {
            try Task.checkCancellation()
            try await runTunnelRestart(lifecycleLease: claimedRestart.lifecycleLease, grant: grant)
        } catch {
            leaseRenewal.cancel()
            let didOwnRestart = await finishRestartInFlight(claimedRestart)

            if case RestartError.lifecycleLeaseLost = error {
                // The successor owns all tunnel/status work now. The exact-token cleanup above
                // retried only a transient state-lock holder while our mutation fence remained held.
                claimedRestart.mutationFence.release()
                log("reconnect-lifecycle-lease-lost")
                return
            }

            // The durable claim is now settled, but this Restart still owns the kernel fence
            // through its final async status/UI tail. A foreground OFF or reconnect must not race
            // the status sample and publish from this stale terminal path.
            // Clear the transient before propagating so a failure never leaves the
            // Dynamic Island stuck on "Restarting…" — but only when we still owned the
            // exact deadline/token pair. A newer owner keeps its own UI state untouched.
            if didOwnRestart {
                await restoreLiveActivityAfterRestart()
            }
            claimedRestart.mutationFence.release()
            throw error
        }

        leaseRenewal.cancel()
        let didOwnRestart = await finishRestartInFlight(claimedRestart)
        // Keep the same complete-operation exclusion through the final async status/UI tail.
        if didOwnRestart {
            await restoreLiveActivityAfterRestart()
        }
        claimedRestart.mutationFence.release()
    }

    /// Re-derives the honest post-restart state rather than assuming `.on`:
    ///  - a pause that landed during the restart (rapid taps) is preserved, not
    ///    overwritten with On (which would hide Resume until a later reconcile);
    ///  - otherwise the state comes from the ACTUAL tunnel status, so a failed
    ///    restart (tunnel down) ends the activity instead of claiming protection is
    ///    On — the next reconcile recreates it with the true state.
    private static func restoreLiveActivityAfterRestart() async {
        let pauseStore = ProtectionPauseStore(
            storage: ProtectionUserDefaultsStorage(defaults: LavaSecAppGroup.sharedDefaults),
            lock: ProtectionNoopCriticalSectionLock()
        )
        if let pauseState = try? pauseStore.currentPauseState() {
            await updateLiveActivities(protectionState: .paused, resumeDate: pauseState.pausedUntil)
            return
        }

        switch await currentTunnelStatus() {
        case .connected:
            // Confirmed up — fail-closed, so a permanent On is honest.
            await updateLiveActivities(protectionState: .on, resumeDate: nil)
        default:
            // Not confirmed connected — still connecting/reasserting after the settle
            // wait, or down. Never assert a permanent On the suspended app might not
            // get to correct; end the activity and let the next reconcile recreate it
            // with the true state once the status settles.
            await endLiveActivities()
        }
    }

    private static func endLiveActivities() async {
        for activity in Activity<LavaActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// Atomically claims the restart-in-flight slot (App Group, file-locked). Returns
    /// the claimed deadline, or `nil` when a restart is already in flight (its
    /// deadline is still in the future), so the caller no-ops instead of running a
    /// second parallel restart. The returned deadline is the exact value stored, so
    /// the caller can clear the UI transient by compare-and-set. Its independent lifecycle lease is
    /// held until the entire reconnect operation, including the post-restart status tail, exits.
    private struct RestartInFlightClaim: Sendable {
        let deadline: Date
        let lifecycleLease: ProtectionLifecycleLease
        let mutationFence: ProtectionLifecycleMutationFenceHandle
    }

    private static func claimRestartInFlight(
        window: TimeInterval, grant: ProtectionStatusPublication,
        now: Date? = nil
    ) async throws -> RestartInFlightClaim? {
        guard let mutationFence = try acquireProtectionLifecycleMutationFence(wait: false) else {
            return nil
        }
        var transferredFence = false
        defer {
            if !transferredFence {
                mutationFence.release()
            }
        }

        // A direct Restart already owns the long kernel fence. A separate process may still be
        // completing its short state transaction, so retry only its typed nonblocking `.busy`
        // result with the finite, cancellation-aware budget. Other storage/lock failures remain
        // immediate errors; the defer releases this fence whenever no claim transfers it.
        let claim = try await ProtectionLifecycleStateTransaction.retryingBusy(
            maximumBusyAttempts: protectionLifecycleStateLockMaximumBusyAttempts,
            retryDelayNanoseconds: protectionLifecycleStateLockRetryDelayNanoseconds
        ) {
            try withProtectionLifecycleTransaction(now: now) { store, transactionNow -> RestartInFlightClaim? in
                let defaults = LavaSecAppGroup.sharedDefaults
                let existing = defaults.double(forKey: LavaSecAppGroup.protectionRestartInFlightUntilDefaultsKeyName)
                guard existing <= transactionNow.timeIntervalSinceReferenceDate else {
                    return nil
                }
                guard let containerURL = LavaSecAppGroup.containerURL else {
                    throw ProtectionLifecycleStateTransactionError.missingContainer
                }
                // Check the original direction before writing ON. A stale widget
                // action cannot supersede a newer OFF, even with an unexpired grant.
                let intent = ProtectionRestoreIntentStore.read(containerURL: containerURL)
                let legacyEnabled: Bool
                if intent == .absent, case let .loaded(configuration) = SharedStateFileReader.read(
                    AppConfiguration.self, from: containerURL.appendingPathComponent(LavaSecAppGroup.configurationFilename)) {
                    legacyEnabled = configuration.protectionEnabled
                } else { legacyEnabled = false }
                guard intent.resolvedIntent(fallingBackTo: legacyEnabled),
                      let current = LavaSecAppGroup.readProtectionStatusPublication(),
                      current.continuesReconnect(grant),
                      current.displaysReconnect(clock: ProtectionStatusPublicationClock.capture()) else { return nil }
                guard let lifecycleLease = try store.claimExplicitRestart(
                    leaseDuration: protectionLifecycleLeaseDuration
                ) else {
                    return nil
                }
                // Restart is an explicit user request to have protection on. Persist that direction
                // while this mutation fence and state transaction are still ours, before exposing a
                // deadline that another lifecycle action could observe. This sidecar intentionally
                // does not touch the Focus-owned configuration/library generation pair.
                try ProtectionRestoreIntentStore.persist(
                    isEnabled: true,
                    containerURL: containerURL
                )
                let deadline = transactionNow.addingTimeInterval(window)
                defaults.set(
                    deadline.timeIntervalSinceReferenceDate,
                    forKey: LavaSecAppGroup.protectionRestartInFlightUntilDefaultsKeyName
                )
                return RestartInFlightClaim(
                    deadline: deadline,
                    lifecycleLease: lifecycleLease,
                    mutationFence: mutationFence
                )
            }
        }
        transferredFence = claim != nil
        return claim
    }

    /// Clears this Restart's exact UI deadline and releases its exact lifecycle token in one
    /// state transaction. A cancelled App Intent still waits for a transient state-lock holder:
    /// the detached cleanup is deliberately not cancelled, while the outer owner keeps its kernel
    /// mutation fence until the deadline/token CAS is settled. Its state-lock retry has the same
    /// finite budget as renewal, so a suspended peer cannot strand that fence; exhaustion fails
    /// closed by withholding the status-tail restore and leaving the persisted deadline/lease to
    /// expire.
    /// - pinned: ProtectionLifecycleRestartSourceTests.testRestartCancellationCannotHotPollOrDispatchLateStartAndAlwaysUnwindsFence
    private static func finishRestartInFlight(_ claim: RestartInFlightClaim) async -> Bool {
        let deadline = claim.deadline
        let lifecycleLease = claim.lifecycleLease
        return await Task.detached(priority: .utility) { () -> Bool in
            (try? await ProtectionLifecycleStateTransaction.retryingBusy(
                maximumBusyAttempts: protectionLifecycleStateLockMaximumBusyAttempts,
                retryDelayNanoseconds: protectionLifecycleStateLockRetryDelayNanoseconds
            ) {
                try withProtectionLifecycleTransaction(now: nil) { store, _ -> Bool in
                    let defaults = LavaSecAppGroup.sharedDefaults
                    let stored = defaults.double(
                        forKey: LavaSecAppGroup.protectionRestartInFlightUntilDefaultsKeyName
                    )
                    let clearedDeadline: Bool
                    if stored == deadline.timeIntervalSinceReferenceDate {
                        defaults.removeObject(
                            forKey: LavaSecAppGroup.protectionRestartInFlightUntilDefaultsKeyName
                        )
                        clearedDeadline = true
                    } else {
                        clearedDeadline = false
                    }

                    let releasedLease = try store.release(lifecycleLease)
                    return clearedDeadline && releasedLease
                }
            }) ?? false
        }.value
    }

    private static func runTunnelRestart(
        lifecycleLease: ProtectionLifecycleLease, grant: ProtectionStatusPublication
    ) async throws {
        try Task.checkCancellation()
        try await renewProtectionLifecycleLeaseWithRetry(lifecycleLease)
        // A Live Activity Restart is an explicit user retry, just like the in-app Guard and
        // reconnect actions. Advance the marker revision before stopping the tunnel so a
        // surrendered provider's automatic-start gate cannot reject this restart. The marker
        // uses its own lock domain because a timed-out Keychain worker may still hold the
        // lifecycle-evidence lock while this background intent is trying to recover.
        let didStop = try await withTunnelConnection { connection in
            guard let current = LavaSecAppGroup.readProtectionStatusPublication(),
                  current.continuesReconnect(grant), let container = LavaSecAppGroup.containerURL,
                  ProtectionRestoreIntentStore.read(containerURL: container).resolvedIntent(fallingBackTo: false)
            else { throw CancellationError() }
            let clock = ProtectionStatusPublicationClock.capture()
            if connection.status == .connecting || connection.status == .reasserting {
                guard current.pendingStartupStatus(clock: clock, notBefore: grant.observedAt) == .networkSetupBlocked
                else { throw CancellationError() }
            } else {
                guard connection.status == .connected, !current.status.isPendingNetworkSetup,
                      current.permitsReconnect(clock: clock, providerLifecycleID: grant.providerLifecycleID,
                                               connectedAt: connection.connectedDate) else { throw CancellationError() }
            }
            guard let markerURL = LavaSecAppGroup.chainedStartupFailureMarkerURL else {
                throw RestartError.markerUnavailable
            }
            _ = try ChainedStartupFailureMarker.beginExplicitRetry(
                storageURL: markerURL,
                lockURL: LavaSecAppGroup.chainedStartupFailureMarkerLockURL)
            connection.stopVPNTunnel()
        }
        guard didStop else {
            // No configured manager — nothing to restart.
            log("reconnect-no-manager")
            return
        }

        // Start only once the provider has fully gone down — a start issued while
        // it is still `.disconnecting` is silently ignored, which would log a
        // phantom restart.
        if try await waitForTunnelToStop(timeout: Self.reconnectStopWaitTimeout) {
            try Task.checkCancellation()
            try await renewProtectionLifecycleLeaseWithRetry(lifecycleLease)
            try await withTunnelConnection { connection in
                try connection.startVPNTunnel()
            }
            // Wait (bounded) for the tunnel to actually come back before returning.
            // Right after a start iOS briefly still reports .disconnected/.connecting
            // (the documented start-grace beat); returning then would clear the
            // in-flight guard and let the restore/reconcile sample that pending status
            // and END the activity on a successful restart. Holding the guard until
            // it settles keeps the grace window masked as "restarting".
            try await waitForTunnelToReconnect(timeout: Self.reconnectStartWaitTimeout)
            log("reconnect-restarted")
            return
        }

        try await renewProtectionLifecycleLeaseWithRetry(lifecycleLease)
        try Task.checkCancellation()

        // The stop did not confirm in time. If Connect-On-Demand already brought
        // the tunnel back up while we waited, the provider was still torn down and
        // relaunched — a successful restart, no explicit start needed. Otherwise it
        // is a slow/wedged tear-down where a start would be ignored, so surface the
        // timeout instead of logging a restart that did not happen.
        switch await currentTunnelStatus() {
        case .connected:
            log("reconnect-restarted-by-ondemand")
        case .connecting, .reasserting:
            // On-demand has relaunched the provider but it is mid-handshake. Settle
            // to .connected the same way the explicit-start path does, so the
            // restore samples a connected status instead of ending the activity on
            // a successful restart.
            try await waitForTunnelToReconnect(timeout: Self.reconnectStartWaitTimeout)
            log("reconnect-restarted-by-ondemand")
        default:
            log("reconnect-stop-timeout")
            throw RestartError.stopTimedOut
        }
    }

    private static let reconnectStopWaitTimeout: TimeInterval = 8
    // Bounded wait for the tunnel to come back up after the start, covering the
    // post-start grace window so a successful restart reports a settled status.
    private static let reconnectStartWaitTimeout: TimeInterval = 4
    // The in-flight deadline / widget self-clear must cover the whole restart (stop
    // wait + start-settle wait) plus a small buffer, so the guard never drops
    // mid-restart and a killed window can't strand the transient much past it.
    // Derived so the pieces can't drift apart.
    private static let restartingStaleWindow: TimeInterval =
        reconnectStopWaitTimeout + reconnectStartWaitTimeout + 2

    /// Runs a synchronous op on Lava's tunnel connection. Returns `false` when no
    /// manager is configured so the caller can no-op. The non-Sendable manager
    /// never escapes the completion handler. Cancellation that races manager loading is latched
    /// explicitly, so the later callback cannot invoke `body` after the owning Restart unwinds.
    @discardableResult
    private static func withTunnelConnection(
        _ body: @escaping @Sendable (NEVPNConnection) throws -> Void
    ) async throws -> Bool {
        return try await ProtectionLifecycleCallbackCancellationGate.withCancellationHandler {
            cancellationGate in
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
                NETunnelProviderManager.loadAllFromPreferences { managers, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let manager = (managers ?? []).first else {
                        continuation.resume(returning: false)
                        return
                    }
                    do {
                        let didRunBody = try cancellationGate.executeUnlessCancelled {
                            try body(manager.connection)
                            return true
                        }
                        guard let didRunBody else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        continuation.resume(returning: didRunBody)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    /// Reads Lava's tunnel status without the non-Sendable manager crossing an
    /// `await` (`NEVPNStatus` is a plain enum). `nil` means no manager / load error.
    private static func currentTunnelStatus() async -> NEVPNStatus? {
        let status = try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NEVPNStatus?, Error>) in
            NETunnelProviderManager.loadAllFromPreferences { managers, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume(returning: (managers ?? []).first?.connection.status)
            }
        }
        return status ?? nil
    }

    /// Polls the tunnel status until it is fully down. Returns `true` on a
    /// confirmed stop (or no manager), `false` if the timeout elapsed while the
    /// tunnel was still tearing down or had come back up.
    private static func waitForTunnelToStop(timeout: TimeInterval) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            switch await currentTunnelStatus() {
            case .disconnected, .invalid, nil:
                return true
            default:
                try await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        return false
    }

    /// Polls the tunnel status until it has settled back to `.connected` after a
    /// start, or the timeout elapses. Lets the post-start grace window (where iOS
    /// still reports `.disconnected`/`.connecting`) pass while the in-flight guard
    /// still masks it as "restarting", so the restore samples a settled status.
    private static func waitForTunnelToReconnect(timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if await currentTunnelStatus() == .connected {
                return
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// Sends the `reloadProtectionPause` provider message to Lava's running tunnel so it re-reads the
    /// shared pause store and (re)arms/cancels its expiry timer — the source of the "Protection
    /// resumed" banner (`PacketTunnelProvider.postPauseEndedNotification`). Mirrors the app's
    /// `AppViewModel.notifyTunnelProtectionPauseUpdated`; the LiveActivityIntent runs in the app
    /// process (holds the NE entitlement, like `performReconnect`), so the message reaches the tunnel.
    /// Best-effort: no manager, a non-provider session, a not-`.connected` tunnel, or a send error all
    /// fall back to the tunnel's own next hot-path refresh — i.e. exactly the pre-fix behavior. The
    /// non-Sendable session never crosses the continuation boundary (Swift 6): only `Void` is returned.
    private static func notifyTunnelPauseStateChanged() async {
        #if targetEnvironment(simulator)
        // The whole notify is a no-op on the simulator (no real NE session); leave a breadcrumb in the
        // SAME ship-safe sink as the failure paths below, so an intent-path regression test (or a QA
        // build) can tell "skipped by env" apart from "ran but never reached the tunnel".
        LavaSecDeviceDebugLog.append(component: "live-activity-intent", event: "notify-pause-skip-simulator")
        return
        #else
        let messageData = LavaSecProviderMessageCodec.encode(
            kind: LavaSecAppGroup.reloadProtectionPauseMessage,
            operationID: nil
        )
        // Non-throwing continuation: every outcome is handled here (recorded, not propagated). The notify is
        // best-effort — the tunnel still converges via its own pause-state refresh and, on (re)connect,
        // startTunnel's scheduleProtectionPauseResumeIfNeeded arms the timer from the store. But the failure
        // paths are RECORDED (ship-safe LavaSecDeviceDebugLog, like the pause-written audit) rather than
        // swallowed silently: this fix exists to make the "Protection resumed" banner fire for closed-app
        // intent pauses, so a field report where it DIDN'T fire must be correlatable against whether the
        // notify actually reached the tunnel — the fix must never degrade back to the original bug invisibly
        // (Codex/OCR, #365 follow-up).
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            NETunnelProviderManager.loadAllFromPreferences { managers, error in
                if let error {
                    LavaSecDeviceDebugLog.append(component: "live-activity-intent", event: "notify-pause-load-error", details: [
                        "error": String(describing: error)
                    ])
                    continuation.resume()
                    return
                }
                // Pick the CONNECTED provider session, not just `.first`: loadAllFromPreferences returns
                // only this app's Lava configs, but a device with a stale/legacy Lava profile can list a
                // disconnected duplicate ahead of the active tunnel — `.first` would then read the dead one,
                // fail the connected check, and skip the notify, leaving the very bug this fix closes. Scan
                // for the live one instead (Codex, mirrors VPNLifecycleController's active-manager preference).
                // `sendProviderMessage` is valid only on a connected session; a paused tunnel is still
                // `.connected` (pause never tears the tunnel down), so a pause/resume tap reaches it.
                let session = (managers ?? [])
                    .compactMap { $0.connection as? NETunnelProviderSession }
                    .first { $0.status == .connected }
                guard let session else {
                    // A pause/resume was just written but no connected Lava tunnel is loaded right now
                    // (protection off, or the brief teardown window after a reconnect where
                    // loadAllFromPreferences can transiently return empty). Not silently lost: startTunnel's
                    // own arm covers a pause written across a (re)connect. Record the miss so it can be told
                    // apart from a delivered notify in a field report.
                    LavaSecDeviceDebugLog.append(component: "live-activity-intent", event: "notify-pause-no-connected-session")
                    continuation.resume()
                    return
                }
                do {
                    try session.sendProviderMessage(messageData) { _ in }
                } catch {
                    // Best-effort: the tunnel still converges on its next pause-state refresh. The tunnel's
                    // reply is always "ok" (no actionable payload), so only the throw is worth recording.
                    LavaSecDeviceDebugLog.append(component: "live-activity-intent", event: "notify-pause-send-error", details: [
                        "error": String(describing: error)
                    ])
                }
                continuation.resume()
            }
        }
        #endif
    }

    // Fixed pause cases carry their own duration; `.pauseConfigured` (the Live
    // Activity's single Pause button) resolves the user-chosen length from the
    // shared app-group defaults, clamped to the valid range by the policy.
    private static func resolvedPauseDuration(
        for request: LavaLiveActivityActionRequest,
        defaults: UserDefaults
    ) -> TimeInterval? {
        if let fixedDuration = request.pauseDuration {
            return fixedDuration
        }

        guard request == .pauseConfigured else {
            return nil
        }

        return LiveActivityPausePreference.duration(forMinutes: persistedPauseMinutes(defaults: defaults))
    }

    private static func persistedPauseMinutes(defaults: UserDefaults) -> Int {
        LiveActivityPausePreference.minutes(from: ProtectionUserDefaultsStorage(defaults: defaults))
    }

    private static func pauseProtection(
        for duration: TimeInterval,
        defaults: UserDefaults,
        sessionStore: ProtectionSessionStore,
        pauseStore: ProtectionPauseStore,
        commandID: String?
    ) throws -> LavaProtectionCommandOutcome {
        guard let sessionID = try sessionStore.activeSessionID() else {
            log("pause-denied-no-active-session")
            return try currentActivityOutcome(pauseStore: pauseStore, reason: "pause-denied-no-active-session")
        }

        guard !SecurityProtectedSurfaceStorage.isProtected(.protectionPause, defaults: defaults,
            projectionURL: LavaSecAppGroup.securityGateProjectionURL) else {
            log("pause-denied-auth-required")
            return try currentActivityOutcome(pauseStore: pauseStore, reason: "pause-denied-auth-required")
        }

        let result = try pauseStore.pause(for: duration, requestedSessionID: sessionID, commandID: commandID)
        guard case .changed(let changedState) = result.status, let state = changedState else {
            log("pause-unchanged", details: ["revision": String(result.revision)])
            return try currentActivityOutcome(pauseStore: pauseStore, reason: "pause-unchanged")
        }

        log("pause-defaults-updated", details: [
            "duration": String(Int(duration)),
            "revision": String(result.revision),
            "sessionID": state.sessionID,
            "until": ISO8601DateFormatter().string(from: state.pausedUntil)
        ])

        // Ship-safe audit of every pause write (unlike log(), which is DEBUG-only)
        // so a spontaneous-pause field report can be correlated against the read-
        // path sanity ceiling: the store clamps any pausedUntil more than the
        // longest selectable pause ahead of now back to protection-ON.
        LavaSecDeviceDebugLog.append(component: "live-activity-intent", event: "pause-written", details: [
            "duration": String(Int(duration)),
            "until": ISO8601DateFormatter().string(from: state.pausedUntil),
            "maxDurationSeconds": String(Int(LiveActivityPausePreference.duration(forMinutes: LiveActivityPausePreference.maximumMinutes)))
        ])

        return LavaProtectionCommandOutcome(
            activityUpdate: LavaProtectionLiveActivityUpdate(
                revision: result.revision,
                protectionState: .paused,
                resumeDate: state.pausedUntil,
                reason: "pause"
            )
        )
    }

    private static func resumeProtection(
        sessionStore: ProtectionSessionStore,
        pauseStore: ProtectionPauseStore,
        commandID: String?
    ) throws -> LavaProtectionCommandOutcome {
        let sessionID = try sessionStore.activeSessionID() ?? ""
        let result = try pauseStore.resume(requestedSessionID: sessionID, commandID: commandID)

        switch result.status {
        case .changed:
            log("resume-defaults-cleared", details: ["revision": String(result.revision)])
            return LavaProtectionCommandOutcome(
                activityUpdate: LavaProtectionLiveActivityUpdate(
                    revision: result.revision,
                    protectionState: .on,
                    resumeDate: nil,
                    reason: "resume"
                )
            )
        case .unchanged(.noActivePause):
            log("resume-noop-no-active-pause")
            return try currentActivityOutcome(pauseStore: pauseStore, reason: "resume-noop")
        case .unchanged(.duplicateCommand):
            log("resume-noop-duplicate-command")
            return try currentActivityOutcome(pauseStore: pauseStore, reason: "resume-noop")
        case .rejected(let rejection):
            log("resume-rejected", details: ["rejection": String(describing: rejection)])
            return try currentActivityOutcome(pauseStore: pauseStore, reason: "resume-rejected")
        }
    }

    private static func refreshLiveActivitiesFromSharedPauseState(defaults: UserDefaults) async {
        let pauseStore = ProtectionPauseStore(
            storage: ProtectionUserDefaultsStorage(defaults: defaults),
            lock: ProtectionNoopCriticalSectionLock()
        )
        if let pauseState = try? pauseStore.currentPauseState() {
            await updateLiveActivities(protectionState: .paused, resumeDate: pauseState.pausedUntil)
            return
        }

        await updateLiveActivities(protectionState: .on, resumeDate: nil)
    }

    private static func currentActivityOutcome(
        pauseStore: ProtectionPauseStore,
        reason: String
    ) throws -> LavaProtectionCommandOutcome {
        if let pauseState = try pauseStore.currentPauseState() {
            return LavaProtectionCommandOutcome(
                activityUpdate: LavaProtectionLiveActivityUpdate(
                    revision: pauseState.revision,
                    protectionState: .paused,
                    resumeDate: pauseState.pausedUntil,
                    reason: reason
                )
            )
        }

        return LavaProtectionCommandOutcome(
            activityUpdate: LavaProtectionLiveActivityUpdate(
                revision: try pauseStore.currentRevision(),
                protectionState: .on,
                resumeDate: nil,
                reason: reason
            )
        )
    }

    private static func updateLiveActivitiesIfCurrent(_ update: LavaProtectionLiveActivityUpdate) async {
        let defaults = LavaSecAppGroup.sharedDefaults
        let pauseStore = ProtectionPauseStore(
            storage: ProtectionUserDefaultsStorage(defaults: defaults),
            lock: ProtectionNoopCriticalSectionLock()
        )
        let currentRevision = (try? pauseStore.currentRevision()) ?? 0
        guard update.revision >= currentRevision else {
            log("activity-update-skipped-stale", details: [
                "revision": String(update.revision),
                "currentRevision": String(currentRevision),
                "reason": update.reason
            ])
            return
        }

        // A `.paused` update must not apply if the pause it announced is no longer in effect —
        // resumed, expired, or (UX-2, Codex #208) sanity-cap DISCARDED after a backward clock
        // step between when pause() scheduled this detached update and now. The discard mints no
        // revision (it is an observation), so a stale `.paused` still passes the revision guard
        // above; without this positive check it could apply AFTER the protection-ON reconcile and
        // strand the Dynamic Island paused while the store and filtering are already back on.
        // currentPauseState() re-reads the source of truth (session-bound, non-expired,
        // within-cap), so it is robust to ordering, not just to a stale revision.
        if update.protectionState == .paused, (try? pauseStore.currentPauseState()) == nil {
            log("activity-update-skipped-vanished-pause", details: [
                "revision": String(update.revision),
                "reason": update.reason
            ])
            return
        }

        await updateLiveActivities(protectionState: update.protectionState, resumeDate: update.resumeDate)
    }

    private static func updateLiveActivities(
        protectionState: LavaActivityAttributes.ProtectionState,
        resumeDate: Date?
    ) async {
        let defaults = LavaSecAppGroup.sharedDefaults
        let pauseRequiresAuthentication = SecurityProtectedSurfaceStorage.isProtected(
            .protectionPause,
            defaults: defaults, projectionURL: LavaSecAppGroup.securityGateProjectionURL
        )

        let state = LavaActivityAttributes.ContentState(
            protectionState: protectionState,
            resumeDate: resumeDate,
            pauseRequiresAuthentication: pauseRequiresAuthentication,
            shieldStyle: persistedShieldStyle(defaults: defaults),
            pauseMinutes: persistedPauseMinutes(defaults: defaults)
        )
        // The transient states (paused, restarting) carry their self-resolve deadline
        // in resumeDate, which doubles as the staleDate so the activity also goes
        // stale at that instant.
        let content = ActivityContent(state: state, staleDate: resumeDate)

        let activities = Activity<LavaActivityAttributes>.activities
        log("activity-update-begin", details: [
            "count": String(activities.count),
            "state": protectionState.rawValue,
            "auth": String(pauseRequiresAuthentication)
        ])

        for activity in activities {
            await activity.update(content)
        }

        log("activity-update-finished", details: [
            "count": String(activities.count),
            "state": protectionState.rawValue
        ])
    }

    private static func persistedShieldStyle(defaults: UserDefaults) -> GuardianShieldStyle {
        guard let rawValue = defaults.string(forKey: LavaSecAppGroup.customizationLavaGuardLookDefaultsKeyName),
              let shieldStyle = GuardianShieldStyle(rawValue: rawValue)
        else {
            return .original
        }

        return shieldStyle
    }

    // Anchors the pause store's clock to the command's own timestamp so
    // pause-until math matches the moment the command was issued.
    private struct LavaProtectionCommandClock: ProtectionClock {
        let now: Date
    }

    private struct LavaProtectionCommandOutcome: Sendable {
        let activityUpdate: LavaProtectionLiveActivityUpdate
    }

    private struct LavaProtectionLiveActivityUpdate: Sendable {
        let revision: Int
        let protectionState: LavaActivityAttributes.ProtectionState
        let resumeDate: Date?
        let reason: String
    }

    private actor LavaProtectionCommandCoordinator {
        func perform(
            _ request: LavaLiveActivityActionRequest,
            now: Date,
            commandID: String?
        ) throws -> LavaProtectionCommandOutcome {
            try LavaProtectionCommandService.applyCommand(request, now: now, commandID: commandID)
        }
    }

    private actor LavaProtectionLiveActivityUpdateCoordinator {
        private var latestRevision = 0

        func schedule(_ update: LavaProtectionLiveActivityUpdate) {
            latestRevision = max(latestRevision, update.revision)
            Task.detached(priority: .utility) {
                guard await self.isCurrent(update.revision) else {
                    return
                }

                await LavaProtectionCommandService.updateLiveActivitiesIfCurrent(update)
            }
        }

        private func isCurrent(_ revision: Int) -> Bool {
            revision >= latestRevision
        }
    }

    private enum LavaProtectionCommandFileLock {
        static func withExclusiveLock<T>(_ body: () throws -> T) throws -> T {
            guard let lockURL = LavaSecAppGroup.containerURL?.appendingPathComponent(
                LavaSecAppGroup.protectionCommandLockFilename
            ) else {
                return try body()
            }

            // Open with O_CREAT only — deliberately NOT FileManager.createFile, which
            // on Darwin replaces an existing file's inode (temp + rename). Because
            // flock locks are bound to the inode, a createFile here would orphan the
            // current holder's lock and let every acquirer lock a fresh inode, so two
            // processes (app, tunnel, widget) could "acquire" concurrently — no real
            // mutual exclusion. O_CREAT without O_TRUNC/O_EXCL opens the existing inode
            // (or creates one), so all processes share a single lock object.
            let lockFileDescriptor = open(lockURL.path, O_CREAT | O_RDWR, mode_t(S_IRUSR | S_IWUSR))
            guard lockFileDescriptor >= 0 else {
                return try body()
            }

            defer {
                close(lockFileDescriptor)
            }

            // New instances of the shared command inode must remain readable before first unlock.
            // This path is intentionally best-effort, so a protection-class failure retains its
            // existing fallback semantics; the safety-critical lifecycle path above fails closed.
            _ = SharedStateFileProtection.applyControlPlaneProtection(at: lockURL)

            guard flock(lockFileDescriptor, LOCK_EX) == 0 else {
                return try body()
            }

            defer {
                flock(lockFileDescriptor, LOCK_UN)
            }

            return try body()
        }
    }

    private static func log(_ event: String, details: [String: String] = [:]) {
        #if DEBUG || LAVA_QA_TOOLS
        LavaSecDeviceDebugLog.append(component: "live-activity-intent", event: event, details: details)
        #endif
    }
}
