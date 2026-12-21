import XCTest

/// Pins the cross-process wiring of the SQLite Domain History depth store (`DNSEventLog`),
/// which the compiler can't see from the `LavaSecCore` test target: the tunnel is the
/// continuous writer (open + seed + append + prune) that feeds the Domain History list read
/// back by the app, which opens a read-only reader — plus a transient writer only on an
/// explicit user clear, to physically prune. The store's own behavior is covered by
/// `DNSEventLogTests`.
final class DNSEventLogWiringSourceTests: XCTestCase {
    func testAppGroupDeclaresTheDepthStoreFileAndClearFloor() throws {
        let source = try readSource(.appGroup)
        XCTAssertTrue(source.contains("static let dnsEventLogFilename = \"dns-events.sqlite\""))
        XCTAssertTrue(source.contains("static let dnsEventLogClearedAtKeyName = \"dnsEventLogClearedAtMs\""))
    }

    func testFinalChainedSamplePrecedesTeardownAndResolverCancellation() throws {
        let source = try readPacketTunnelProviderSource()
        let invalidate = try sourceBlock(in: source, startingAt: "private func invalidateTunnelLifecycle(",
                                         endingBefore: "private func currentTunnelLifecycleIsActive()")
        let boundary = try sourceBlock(in: invalidate, startingAt: "let invalidate = {",
                                       endingBefore: "self.tunnelLifecycleGeneration += 1")
        XCTAssertTrue(boundary.contains("self.emitChainedSessionLivenessIfChained()"))
    }

    func testTunnelIsTheSoleWriter() throws {
        let source = try readPacketTunnelProviderSource()

        // Owns a writer handle, opened + seeded from the JSON buffer on load.
        XCTAssertTrue(source.contains("var dnsEventLog: DNSEventLog?"))
        XCTAssertTrue(source.contains("dnsEventLog = try? DNSEventLog(url: dnsEventLogURL)"))
        XCTAssertTrue(source.contains("try? dnsEventLog?.seedIfEmpty(from: diagnostics.recentEvents)"))

        // Appends the same population as the events buffer: gated on keepDomainDiagnostics,
        // fail-closed blocks excluded.
        XCTAssertTrue(source.contains("if configuration.keepDomainDiagnostics, decision.reason != .protectionUnavailable {"))
        // Stamped at decision time (captured before the dnsStateQueue hop), not block-run time,
        // so a queued pre-clear event lands on the correct side of the clear floor (PR #327).
        XCTAssertTrue(source.contains("let decisionTime = Date()"))
        XCTAssertTrue(source.contains("self.dnsEventLog?.appendBestEffort(domain: domain, decision: decision, timestamp: decisionTime, reply: reply)"))

        // Prunes below BOTH the 7-day window AND the app's clear floor, so a user clear
        // physically deletes rows within a cadence instead of leaving them stored (PR #327).
        XCTAssertTrue(source.contains("let retentionCutoff = now.addingTimeInterval(-LocalLogRetention.fineGrainedWindow)"))
        XCTAssertTrue(source.contains("forKey: LavaSecAppGroup.dnsEventLogClearedAtKeyName"))
        XCTAssertTrue(source.contains("try dnsEventLog.prune(before: cutoff)"))

        // Stop cleanup drains queued fire-and-forget appends so a suspended NE process doesn't
        // drop the newest decisions from the SQLite-backed list (PR #327 review) — via the
        // drain-AND-prune primitive, so a successful terminal drain of a pre-clear batch
        // carries the prune with it (PR #351 round 4).
        XCTAssertTrue(source.contains("self.drainAndPruneDNSEventLog(discardOnFailure: true)"))
        // sleep() drains the buffered append batch too: with batched best-effort appends
        // (UR-53 follow-up) a jetsam while suspended would otherwise drop up to a flush
        // window of Domain History. Same coupled primitive, but RETAIN mode — sleep is a
        // suspension, not termination, so a contended batch must survive an ordinary
        // resume (lavasec-ios#54 sync review).
        XCTAssertTrue(source.contains("self?.drainAndPruneDNSEventLog(discardOnFailure: false)"))

        // QA energy coverage (UR-53 follow-up): the tunnel pulls the store's write-path
        // window into the energy counters on the EXISTING 60 s Focus tick — no new timer.
        XCTAssertTrue(source.contains("EnergyCounters.shared.recordSQLiteWindow(dnsEventLog.writeInstrumentationSnapshotAndReset())"))
    }

    /// The QA energy counters must carry the depth-store write-path and thermal/CPU coverage
    /// added by the UR-53 follow-up, and stay inside the DEBUG/LAVA_QA_TOOLS gate (energy doc
    /// Principle 1 — nothing ships in the App Store Release build).
    func testEnergyCountersCoverTheDepthStoreWritePathAndThermalCPU() throws {
        let source = try readSource(.appGroup)
        XCTAssertTrue(source.contains("case sqliteFlush"))
        XCTAssertTrue(source.contains("case sqliteFlushRetry"))
        XCTAssertTrue(source.contains("case sqlitePrunePass"))
        XCTAssertTrue(source.contains("case thermalTransition"))
        XCTAssertTrue(source.contains("func recordSQLiteWindow(_ snapshot: DNSEventLog.WriteInstrumentationSnapshot)"))
        XCTAssertTrue(source.contains("details[\"sqliteWalKB\"]"))
        XCTAssertTrue(source.contains("details[\"cpuMs\"]"))
        XCTAssertTrue(source.contains("details[\"thermalState\"]"))
        // The whole instrumentation block stays QA-gated.
        let gateIndex = try XCTUnwrap(source.range(of: "#if DEBUG || LAVA_QA_TOOLS\nenum EnergyCounter"))
        let flushIndex = try XCTUnwrap(source.range(of: "func recordSQLiteWindow"))
        XCTAssertLessThan(gateIndex.lowerBound, flushIndex.lowerBound)
    }

    func testAppReadsTheDepthStoreReadOnlyWithTheClearFloor() throws {
        let source = try readSource(.diagnosticsController)

        XCTAssertTrue(source.contains("func domainHistoryEvents(action: FilterAction?, searchText: String, limit: Int) -> [DNSQueryEvent]"))
        XCTAssertTrue(source.contains("try? DNSEventLog(url: dnsEventLogURL, readOnly: true)"))
        // Clear is a shared-defaults floor: written on clear, applied on read.
        XCTAssertTrue(source.contains("forKey: LavaSecAppGroup.dnsEventLogClearedAtKeyName"))
        // The read floors at BOTH the clear timestamp AND the 7-day retention cutoff, so a
        // tunnel stopped >7 days can't surface stale rows in Domain History (PR #327 review).
        XCTAssertTrue(source.contains("LocalLogRetention.fineGrainedWindow"))
        XCTAssertTrue(source.contains("max(clearFloorMs, retentionFloorMs)"))
        // Falls back to the JSON events buffer before the tunnel has seeded the DB, so an
        // upgraded install isn't blank until protection starts (PR #327 review).
        XCTAssertTrue(source.contains("return diagnostics.recentEvents(action: action, searchText: searchText, limit: limit)"))
    }

    func testEveryDomainHistoryClearPathErasesTheDepthStore() throws {
        // Both the domain-history-only clear and the "All" local-log clear must erase the SQLite
        // store, or cleared rows resurface from dns-events.sqlite on reload (PR #327 review).
        let source = try readSource(.diagnosticsController)
        // The clear helper both advances the floor AND physically prunes, so an offline clear
        // (tunnel stopped, its periodic prune never runs) still removes rows from disk.
        XCTAssertTrue(source.contains("private func clearDNSEventLogHistory(at clearedAt: Date)"))
        XCTAssertTrue(source.contains("forKey: LavaSecAppGroup.dnsEventLogClearedAtKeyName"))
        // The stored floor AND the prune must use the +1ms clear boundary so a decision recorded
        // in the clear's exact millisecond is both hidden and pruned (lavasec-ios#51 Codex review;
        // behaviour pinned by DNSEventLogTests.testClearFloorExcludesSameMillisecondEvents).
        XCTAssertTrue(source.contains("DNSEventLog.clearFloorMilliseconds(for: clearedAt)"))
        XCTAssertTrue(source.contains("try? writer.prune(before: Date(timeIntervalSince1970: Double(floorMs) / 1000))"))

        let clearDomainHistory = try sourceBlock(
            in: source,
            startingAt: "func clearDomainHistory(",
            endingBefore: "func clearLocalFilteringCounts("
        )
        XCTAssertTrue(clearDomainHistory.contains("clearDNSEventLogHistory(at: clearedAt)"))

        let clearAllLocalLogs = try sourceBlock(
            in: source,
            startingAt: "func clearAllLocalLogs(",
            endingBefore: "private func clearDNSEventLogHistory("
        )
        XCTAssertTrue(clearAllLocalLogs.contains("clearDNSEventLogHistory(at: clearedAt)"))
    }

    func testDomainHistoryListReadsTheDepthStore() throws {
        let source = try readSource(.reactNativeAppQueries)
        XCTAssertTrue(source.contains("domainHistory"))
    }

    func testLocalLogExportReadsTheDepthStore() throws {
        let controller = try readSource(.diagnosticsController)
        let depthExport = try sourceBlock(
            in: controller,
            startingAt: "func domainHistoryExportSource(at now: Date) -> DomainHistoryExportSource",
            endingBefore: "private func domainHistorySince(now: Date)"
        )
        // Export must read a DEDICATED connection so it can hold a consistent snapshot without
        // serializing the shared list reader (#340 follow-up).
        XCTAssertTrue(depthExport.contains("try? DNSEventLog(url: url, readOnly: true)"))
        XCTAssertTrue(depthExport.contains("return .events(diagnostics.recentEvents)"))
        XCTAssertTrue(depthExport.contains("let since = domainHistorySince(now: now)"))
        // Export must remain STREAMING: it hands back a page-at-a-time source, never a resident
        // array (#340 review — a full-history export must not spike foreground memory).
        XCTAssertTrue(depthExport.contains("DomainHistoryExportPager(log: snapshotLog, since: since)"))
        XCTAssertTrue(depthExport.contains("return DomainHistoryExportSource { pager.nextPage() }"))
        XCTAssertFalse(depthExport.contains("var events: [DNSQueryEvent] = []"))
        XCTAssertTrue(controller.contains("log.pageAllActions(before: cursor, since: since, limit: batchSize)"))
        // The snapshot must be pinned EAGERLY when the source is created (on the main actor,
        // before the caller yields to the detached drain), not lazily on the first page — else a
        // clear in that gap truncates the export. Immunity itself is proven by
        // DNSEventLogTests.testExportSnapshotIsImmuneToConcurrentPrune.
        XCTAssertTrue(depthExport.contains("snapshotLog.beginSnapshot()"))
        XCTAssertTrue(controller.contains("log.endSnapshot()"))

        let viewModel = try readAppViewModelSource()
        let export = try sourceBlock(
            in: viewModel,
            startingAt: "func makeLocalLogExportArchive(",
            endingBefore: "private func makeLocalLogExportMetadata("
        )
        XCTAssertTrue(export.contains("reports.domainHistoryExportSource(at: generatedAt)"))
        // Export must remain OFF the main actor: the CSV+ZIP encode is hopped to a detached task
        // so a large export cannot block the main thread (#340 review — watchdog/UI hang).
        XCTAssertTrue(export.contains("async throws -> LocalLogExportArchive"))
        XCTAssertTrue(export.contains("Task.detached(priority: .userInitiated)"))
        XCTAssertTrue(export.contains("domainHistory: domainHistory"))
        // Full logs: every retained debug generation, parsed off the main actor.
        XCTAssertTrue(export.contains("debugLogLimit: Int = .max"))
        let read = try XCTUnwrap(export.range(of: "reports.loadDeviceDebugLogGenerationsForExport()"))
        let detached = try XCTUnwrap(export.range(of: "Task.detached(priority: .userInitiated)"))
        let parse = try XCTUnwrap(export.range(of: "concatenating: deviceDebugLogGenerations, limit: debugLogLimit, reportWindow: false"))
        XCTAssertLessThan(read.lowerBound, detached.lowerBound)
        XCTAssertLessThan(detached.lowerBound, parse.lowerBound)
        let diagnostics = try readSource(.diagnosticsController)
        XCTAssertFalse(diagnostics.contains("limit: 5_000"))
        XCTAssertTrue(diagnostics.contains("func loadDeviceDebugLogGenerationsForExport() -> [Data]"))
        // The daily upload keeps full logs unless the capture exceeds the Worker budget.
        let daily = try sourceBlock(in: readSource(.reactNativeQADailyLogs), startingAt: "private func deliver(",
                                    endingBefore: "private struct UploadError")
        let full = try XCTUnwrap(daily.range(of: "makeLocalLogExportArchive(includeDomainHistory: true, generatedAt: capture)"))
        let narrowed = try XCTUnwrap(daily.range(of: "where archive.data.count > 4194304 && archive.deviceDebugLogEntryCount > debugLogLimit"))
        let budget = try XCTUnwrap(daily.range(of: "guard archive.data.count <= 4194304"))
        XCTAssertLessThan(full.lowerBound, narrowed.lowerBound)
        XCTAssertLessThan(narrowed.lowerBound, budget.lowerBound)
    }

    func testDomainHistoryExportRequiresExplicitSelectionAfterAuthorization() throws {
        let action = try sourceBlock(in: readSource(.reactNativeAppBridge), startingAt: "case \"logs.export\":", endingBefore: "case \"share.card\":")
        let auth = try XCTUnwrap(action.range(of: "try await authorize(.appSettings,"))
        let selection = try XCTUnwrap(action.range(of: "let includeDomainHistory = input[\"domains\"] as? Bool == true"))
        let build = try XCTUnwrap(action.range(of: "model.makeLocalLogExportArchive(includeDomainHistory: includeDomainHistory)"))
        XCTAssertLessThan(auth.lowerBound, selection.lowerBound)
        XCTAssertLessThan(selection.lowerBound, build.lowerBound)
        XCTAssertLessThan(auth.lowerBound, build.lowerBound)
    }

    /// Concurrent clears can no longer truncate the archive (the export reads a pinned snapshot),
    /// so the view guard's only remaining job is to stop a second overlapping export from racing
    /// the shared exporter state. The export button must mark the export in flight and disable
    /// itself until the archive bytes are built (#340 follow-up — Codex review of PR #341).
    func testLocalLogExportGuardsOverlappingExports() throws {
        let source = try readSource(.reactNativeAppBridge)
        XCTAssertTrue(source.contains("guard !buildingLogExport && !exporting"))
        XCTAssertTrue(source.contains("buildingLogExport = true"))
        XCTAssertTrue(source.contains("defer { buildingLogExport = false; publish() }"))
    }
}
