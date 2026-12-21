import SQLite3
import XCTest
@testable import LavaSecKit

final class DNSEventLogTests: XCTestCase {
    private func makeLog() throws -> DNSEventLog {
        try DNSEventLog(inMemory: true)
    }

    private func at(_ secondsSinceEpoch: Double) -> Date {
        Date(timeIntervalSince1970: secondsSinceEpoch)
    }

    private let block = FilterDecision(action: .block, reason: .blocklist)
    private let allow = FilterDecision.defaultAllow

    func testAllActionSearchFiltersBeforeTakingThePageLimit() throws {
        let log = try makeLog()
        try log.append(domain: "ads.example.com", decision: block, timestamp: at(100))
        try log.append(domain: "www.example.com", decision: allow, timestamp: at(101))
        try log.append(domain: "other.test", decision: allow, timestamp: at(102))
        let rows = log.pageAllActions(searchText: "example.com", limit: 2)
        XCTAssertEqual(rows.map(\.domain), ["www.example.com", "ads.example.com"])
        XCTAssertEqual(log.pageAllActions(searchText: "example.com", since: 101000, limit: 2).map(\.domain), ["www.example.com"])
    }

    func testReplyMigrationPreservesOldRowsAndCannotLeakBindingsIntoNextRow() throws {
        try withTemporaryDirectory(prefix: "dns-event-upgrade") { directory in
            let url = directory.appendingPathComponent("history.sqlite")
            var handle: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
            let old = try XCTUnwrap(handle)
            XCTAssertEqual(sqlite3_exec(old, """
                CREATE TABLE domain(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE);
                CREATE TABLE dns_event(ts INTEGER NOT NULL, domain_id INTEGER NOT NULL,
                    action INTEGER NOT NULL, reason TEXT NOT NULL);
                INSERT INTO domain VALUES(1, 'feed.example');
                INSERT INTO dns_event VALUES(1000, 1, 0, 'defaultAllow');
                """, nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_close(old), SQLITE_OK)
            let before = try DNSEventLog(url: url, readOnly: true)
            let legacy = try XCTUnwrap(before.pageAllActions(limit: 1).first)
            XCTAssertNil(legacy.reply)
            let writer = try DNSEventLog(url: url)
            let answer = DNSReplyEvidence(queryType: 1, source: .cache, rcode: 0, terminalAddresses: 1, write: .accepted)
            let failed = DNSReplyEvidence(queryType: 65, source: .localFailure, rcode: 2, terminalAddresses: nil, write: .refused)
            try writer.append([DNSQueryEvent(timestamp: at(2), domain: "feed.example", decision: allow, reply: answer)])
            writer.appendBestEffort(domain: "feed.example", decision: allow, timestamp: at(3), reply: failed)
            writer.appendBestEffort(domain: "feed.example", decision: block, timestamp: at(4))
            XCTAssertTrue(writer.flush())
            let after = try DNSEventLog(url: url, readOnly: true)
            let rows = after.pageAllActions(limit: 10)
            XCTAssertEqual(rows.map(\.reply), [nil, failed, answer, nil])
            XCTAssertEqual(rows.last, legacy)
            XCTAssertEqual(before.pageAllActions(limit: 10), rows)
            try writer.prune(before: at(5))
            XCTAssertEqual(after.pageAllActions(limit: 10), [])
        }
    }

    func testAppendAndCount() throws {
        let log = try makeLog()
        try log.append(domain: "ads.example.com", decision: block, timestamp: at(100))
        try log.append(domain: "ads.example.com", decision: block, timestamp: at(101))
        XCTAssertEqual(log.count(), 2)
    }

    func testPageReturnsNewestFirst() throws {
        let log = try makeLog()
        try log.append(domain: "old.example.com", decision: block, timestamp: at(100))
        try log.append(domain: "mid.example.com", decision: block, timestamp: at(200))
        try log.append(domain: "new.example.com", decision: block, timestamp: at(300))

        let page = log.page(action: .block, limit: 10)
        XCTAssertEqual(page.map(\.domain), ["new.example.com", "mid.example.com", "old.example.com"])
    }

    func testPageIsolatesAction() throws {
        let log = try makeLog()
        try log.append(domain: "ads.example.com", decision: block, timestamp: at(100))
        try log.append(domain: "apple.com", decision: allow, timestamp: at(101))

        XCTAssertEqual(log.page(action: .block, limit: 10).map(\.domain), ["ads.example.com"])
        XCTAssertEqual(log.page(action: .allow, limit: 10).map(\.domain), ["apple.com"])
    }

    func testAllActionPagesReturnBothActionsNewestFirstAndHonorTheRetentionFloor() throws {
        let log = try makeLog()
        try log.append(domain: "expired.example.com", decision: block, timestamp: at(100))
        try log.append(domain: "blocked.example.com", decision: block, timestamp: at(300))
        try log.append(domain: "allowed.example.com", decision: allow, timestamp: at(300))

        let firstPage = log.pageAllActions(since: 150_000, limit: 1)
        let secondPage = log.pageAllActions(before: firstPage.last?.cursor, since: 150_000, limit: 1)
        let entries = firstPage + secondPage

        XCTAssertEqual(entries.map(\.domain), ["allowed.example.com", "blocked.example.com"])
        XCTAssertEqual(entries.map(\.decision.action), [.allow, .block])
    }

    /// Drains the all-action export exactly as `DomainHistoryExportPager.nextPage()` does in
    /// production: page `before:` the running cursor, advance the shared cursor to the oldest
    /// emitted row while a full page keeps coming back, and stop on the first short page. Returns
    /// every entry the drain yields, in emission order.
    private func drainAllActions(
        _ log: DNSEventLog,
        since: Int64? = nil,
        limit: Int
    ) -> [DNSEventLog.Entry] {
        var drained: [DNSEventLog.Entry] = []
        var cursor: DNSEventLog.Cursor?
        while true {
            let page = log.pageAllActions(before: cursor, since: since, limit: limit)
            drained.append(contentsOf: page)
            guard page.count == limit, let next = page.last?.cursor else { break }
            cursor = next
        }
        return drained
    }

    /// The universe of row ids in the store, read per-action with a plain keyset page so the oracle
    /// never routes through the `mergeNewest`/shared-cursor path under test.
    private func allRowIDs(_ log: DNSEventLog) -> Set<Int64> {
        Set(
            log.page(action: .allow, limit: 1_000_000).map(\.id)
                + log.page(action: .block, limit: 1_000_000).map(\.id)
        )
    }

    /// Asserts the drained page stream is globally newest-first (`ts DESC, rowid DESC`) — this is
    /// the ordering the completeness argument relies on (every not-emitted row is strictly older
    /// than the shared cursor), so a merge that recovered all rows but jumbled their order would
    /// still be a defect for the ordered export.
    private func assertStrictlyNewestFirst(
        _ entries: [DNSEventLog.Entry],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for (newer, older) in zip(entries, entries.dropFirst()) {
            let ordered = newer.timestampMs > older.timestampMs
                || (newer.timestampMs == older.timestampMs && newer.id > older.id)
            XCTAssertTrue(ordered, "pages must stay globally newest-first across the merge", file: file, line: line)
        }
    }

    /// Completeness pin for the all-action export pager under an allow-heavy skew. The newest 1,200
    /// rows are all `.allow`, so while the drain works through them every export page's bounded
    /// `.block` fetch returns only tail rows strictly older than that page and is fully truncated by
    /// `mergeNewest`. Those truncated block rows are re-fetched on later pages solely because the
    /// SHARED `(ts, rowid)` cursor advances only to the oldest EMITTED row — the exact property
    /// Codex flagged as "advances the cursor past unfetched rows" on lavasec-ios#51
    /// (DNSEventLog.swift's `mergeNewest` call). That flag is a false positive; this pins the
    /// no-dropped-rows property so it can't regress.
    func testAllActionExportRecoversEveryRowUnderAnAllowHeavySkew() throws {
        let log = try makeLog()
        // Mixed allow/block tail at the OLDEST timestamps...
        for index in 0..<300 {
            let decision = index.isMultiple(of: 2) ? allow : block
            try log.append(domain: "tail-\(index).example", decision: decision, timestamp: at(Double(1_000 + index)))
        }
        // ...then 1,200 contiguous NEWEST rows, all allow — far past the 250-row JSON ring cap.
        for index in 0..<1_200 {
            try log.append(domain: "allow-\(index).example", decision: allow, timestamp: at(Double(2_000 + index)))
        }
        XCTAssertEqual(log.count(), 1_500)

        let drained = drainAllActions(log, limit: 137)

        XCTAssertEqual(Set(drained.map(\.id)), allRowIDs(log), "the drain must recover every stored row id")
        XCTAssertEqual(drained.count, 1_500, "no row is dropped and none is emitted twice")
        assertStrictlyNewestFirst(drained)
    }

    /// Completeness pin under a maximal tied-timestamp interleave — the worst case for the
    /// two-stream merge. 3,000 rows share one identical millisecond, alternating allow/block, so at
    /// a small page limit every page's `.allow` and `.block` fetches are each truncated hard by
    /// `mergeNewest` (only the rowid tiebreaker orders them). A 500-row block tail sits strictly
    /// older. If the shared cursor ever advanced past a fetched-but-truncated row of either stream,
    /// rows at the tied millisecond would vanish; draining at limit 50 (60x below the tied block)
    /// must still recover all 3,500.
    func testAllActionExportRecoversEveryRowUnderMaximalTiedTimestampInterleave() throws {
        let log = try makeLog()
        // 500-row block tail at the OLDEST timestamps.
        for index in 0..<500 {
            try log.append(domain: "tail-\(index).example", decision: block, timestamp: at(Double(1_000 + index)))
        }
        // 3,000 rows sharing ONE identical timestamp, alternating allow/block — the newest region.
        let tiedMoment = at(10_000)
        for index in 0..<3_000 {
            let decision = index.isMultiple(of: 2) ? allow : block
            try log.append(domain: "tied-\(index).example", decision: decision, timestamp: tiedMoment)
        }
        XCTAssertEqual(log.count(), 3_500)

        let drained = drainAllActions(log, limit: 50)

        XCTAssertEqual(Set(drained.map(\.id)), allRowIDs(log), "every tied-millisecond row must survive the drain")
        XCTAssertEqual(drained.count, 3_500, "no row is dropped and none is emitted twice")
        assertStrictlyNewestFirst(drained)
    }

    func testAllActionPaginationCoversEveryRowPastTheJSONRingCap() throws {
        let log = try makeLog()
        for index in 0..<600 {
            let decision = index.isMultiple(of: 2) ? block : allow
            try log.append(
                domain: "d\(index).example.com",
                decision: decision,
                timestamp: at(Double(1_000 + index))
            )
        }

        var entries: [DNSEventLog.Entry] = []
        var cursor: DNSEventLog.Cursor?
        while true {
            let page = log.pageAllActions(before: cursor, limit: 73)
            entries.append(contentsOf: page)
            guard page.count == 73, let nextCursor = page.last?.cursor else { break }
            cursor = nextCursor
        }

        XCTAssertEqual(entries.count, 600)
        XCTAssertEqual(Set(entries.map(\.id)).count, 600)
        XCTAssertEqual(entries.first?.domain, "d599.example.com")
        XCTAssertEqual(entries.last?.domain, "d0.example.com")
        XCTAssertEqual(Set(entries.map(\.decision.action)), Set([FilterAction.allow, .block]))
    }

    func testAllActionPagingUsesTheExistingActionTimestampIndexWithoutATemporarySort() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-query-plan") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            let log = try DNSEventLog(url: url)
            try log.append(domain: "allowed.example.com", decision: allow, timestamp: at(200))
            try log.append(domain: "blocked.example.com", decision: block, timestamp: at(300))
            let reader = try DNSEventLog(url: url, readOnly: true)
            XCTAssertEqual(
                reader.pageAllActions(since: 0, limit: 10).map(\.domain),
                ["blocked.example.com", "allowed.example.com"]
            )

            var databasePointer: OpaquePointer?
            XCTAssertEqual(
                sqlite3_open_v2(url.path, &databasePointer, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil),
                SQLITE_OK
            )
            let database = try XCTUnwrap(databasePointer)
            defer { sqlite3_close_v2(database) }

            let sql = "EXPLAIN QUERY PLAN " + DNSEventLog.pageSQL(
                includesSearch: false,
                includesSince: true,
                includesCursor: true
            )
            var statementPointer: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(database, sql, -1, &statementPointer, nil), SQLITE_OK)
            let statement = try XCTUnwrap(statementPointer)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int(statement, 1, 0) // Stable on-disk encoding for `.allow`.
            sqlite3_bind_int64(statement, 2, 0)
            sqlite3_bind_int64(statement, 3, 300_000)
            sqlite3_bind_int64(statement, 4, Int64.max)
            sqlite3_bind_int(statement, 5, 1_000)

            var plan: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                if let detail = sqlite3_column_text(statement, 3) {
                    plan.append(String(cString: detail))
                }
            }

            XCTAssertTrue(plan.contains { $0.contains("idx_event_action_ts") }, plan.joined(separator: "\n"))
            XCTAssertFalse(plan.contains { $0.contains("USE TEMP B-TREE") }, plan.joined(separator: "\n"))
        }
    }

    func testDepthExceedsTheOldEventsBufferCap() throws {
        let log = try makeLog()
        // 600 blocked rows — well past the 250-entry JSON buffer cap. The log holds them all.
        for index in 0..<600 {
            try log.append(domain: "d\(index).example.com", decision: block, timestamp: at(Double(1000 + index)))
        }
        XCTAssertEqual(log.count(), 600)
        XCTAssertEqual(log.page(action: .block, limit: 1000).count, 600)
    }

    func testSearchFiltersByDomainCaseInsensitively() throws {
        let log = try makeLog()
        try log.append(domain: "ads.example.com", decision: block, timestamp: at(100))
        try log.append(domain: "tracker.example.net", decision: block, timestamp: at(101))
        try log.append(domain: "cdn.other.org", decision: block, timestamp: at(102))

        let matches = log.page(action: .block, searchText: "  EXAMPLE  ", limit: 10).map(\.domain)
        XCTAssertEqual(matches, ["tracker.example.net", "ads.example.com"])
    }

    func testKeysetPaginationCoversEveryRowWithoutOverlapEvenWithTiedTimestamps() throws {
        let log = try makeLog()
        // All five share one millisecond, so the rowid tiebreaker is what keeps pages disjoint.
        for index in 0..<5 {
            try log.append(domain: "d\(index).example.com", decision: block, timestamp: at(500))
        }

        var collected: [DNSEventLog.Entry] = []
        var cursor: DNSEventLog.Cursor?
        while true {
            let page = log.page(action: .block, before: cursor, limit: 2)
            if page.isEmpty { break }
            collected.append(contentsOf: page)
            cursor = page.last?.cursor
        }

        XCTAssertEqual(collected.count, 5)
        XCTAssertEqual(Set(collected.map(\.id)).count, 5, "no row is returned twice across pages")
    }

    func testSinceFloorHidesRowsBelowAClear() throws {
        let log = try makeLog()
        try log.append(domain: "before.example.com", decision: block, timestamp: at(100))
        try log.append(domain: "after.example.com", decision: block, timestamp: at(300))

        // Clear recorded at t=200s → only rows at/after 200_000 ms are shown.
        let floorMs: Int64 = 200_000
        XCTAssertEqual(log.page(action: .block, since: floorMs, limit: 10).map(\.domain), ["after.example.com"])
    }

    func testPruneRemovesExpiredRowsAndOrphanDomains() throws {
        let log = try makeLog()
        try log.append(domain: "old.example.com", decision: block, timestamp: at(100))
        // An expired allow row too: the aging DELETE runs once per action (to walk the
        // action/timestamp index), so the pass must age out BOTH actions, not just .block.
        try log.append(domain: "old-allowed.example.com", decision: allow, timestamp: at(100))
        try log.append(domain: "fresh.example.com", decision: block, timestamp: at(1_000))

        XCTAssertEqual(try log.prune(before: at(500)), 2)

        XCTAssertEqual(log.page(action: .block, limit: 10).map(\.domain), ["fresh.example.com"])
        XCTAssertEqual(log.page(action: .allow, limit: 10), [])
        XCTAssertEqual(log.count(), 1)
        // The pruned domain is re-internable with a fresh id — proving the orphan was cleaned.
        try log.append(domain: "old.example.com", decision: block, timestamp: at(1_100))
        XCTAssertEqual(log.count(), 2)
    }

    /// The aging DELETE must walk `idx_event_action_ts` (the store's only index): a bare
    /// `ts < ?` predicate cannot use the composite index, silently turning the tunnel's ~30 s
    /// prune pass into a full `dns_event` scan that grows with the retained log (UR-53
    /// follow-up, 2026-07-12). Mirrors the `pageSQL` query-plan pin.
    func testPruneAgingDeleteWalksTheActionTimestampIndex() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-prune-plan") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            let log = try DNSEventLog(url: url)
            try log.append(domain: "seed.example.com", decision: block, timestamp: at(100))

            var databasePointer: OpaquePointer?
            XCTAssertEqual(
                sqlite3_open_v2(url.path, &databasePointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil),
                SQLITE_OK
            )
            let database = try XCTUnwrap(databasePointer)
            defer { sqlite3_close_v2(database) }

            let sql = "EXPLAIN QUERY PLAN " + DNSEventLog.pruneEventsSQL
            var statementPointer: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(database, sql, -1, &statementPointer, nil), SQLITE_OK)
            let statement = try XCTUnwrap(statementPointer)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int(statement, 1, 1) // Stable on-disk encoding for `.block`.
            sqlite3_bind_int64(statement, 2, 500_000)

            var plan: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                if let detail = sqlite3_column_text(statement, 3) {
                    plan.append(String(cString: detail))
                }
            }

            XCTAssertTrue(plan.contains { $0.contains("idx_event_action_ts") }, plan.joined(separator: "\n"))
            XCTAssertFalse(plan.contains { $0.contains("SCAN dns_event") }, plan.joined(separator: "\n"))
        }
    }

    func testPruneReportsDeletedCountAndZeroOnNoOpPasses() throws {
        let log = try makeLog()
        try log.append(domain: "old.example.com", decision: block, timestamp: at(100))
        try log.append(domain: "fresh.example.com", decision: block, timestamp: at(1_000))

        XCTAssertEqual(try log.prune(before: at(500)), 1)
        // Same cutoff again: nothing left to age out — the pass reports zero deletions
        // (the branch that also skips the orphan sweep's full-table scan).
        XCTAssertEqual(try log.prune(before: at(500)), 0)
        XCTAssertEqual(log.page(action: .block, limit: 10).map(\.domain), ["fresh.example.com"])
    }

    /// A buffered best-effort append isn't in the SQLite table yet, so a prune that runs
    /// before the buffer is drained can't catch it — flushing first makes the SAME prune
    /// pass complete against everything true as of now, so a clear followed immediately by
    /// a prune can't leave a pre-clear domain physically resident (P1, lavasec-ios#54
    /// promotion review). See the inverse below for what happens without the flush.
    func testFlushingBeforePruneRemovesABufferedPreClearEvent() throws {
        let log = try DNSEventLog(inMemory: true, bestEffortFlushInterval: 3_600, bestEffortFlushRowCap: 1_000)
        log.appendBestEffort(domain: "cleared.example.com", decision: block, timestamp: at(100))

        XCTAssertTrue(log.flush())
        XCTAssertEqual(try log.prune(before: at(500)), 1)
        XCTAssertEqual(log.count(), 0)
    }

    /// The ordering hazard the fix above closes: pruning BEFORE flushing finds nothing to
    /// delete (the event is still buffered, not yet a row), but the buffered event still
    /// commits on the next flush and reappears in the store with its original pre-clear
    /// timestamp — physically resident until whatever LATER prune pass catches it (worst
    /// case: never, if the process exits before one runs).
    func testPruningBeforeFlushLeavesABufferedPreClearEventToBeResurrectedLater() throws {
        let log = try DNSEventLog(inMemory: true, bestEffortFlushInterval: 3_600, bestEffortFlushRowCap: 1_000)
        log.appendBestEffort(domain: "cleared.example.com", decision: block, timestamp: at(100))

        XCTAssertEqual(try log.prune(before: at(500)), 0)
        XCTAssertEqual(log.count(), 0)

        log.flush()
        XCTAssertEqual(log.count(), 1)
        XCTAssertEqual(try log.prune(before: at(500)), 1)
    }

    /// If the buffered batch's own commit fails (e.g. a concurrent cross-process writer holds
    /// the file past the busy timeout), `flush()` must report that the buffer did NOT drain —
    /// a caller that guards a prune on the return value can then skip that pass instead of
    /// pruning against a stale picture (Codex catch, PR #351 review).
    func testFlushReportsFailureWhenTheBatchCommitCannotAcquireTheWriteLock() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-flush-contention") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            let log = try DNSEventLog(url: url, bestEffortFlushInterval: 3_600, bestEffortFlushRowCap: 1_000)
            log.appendBestEffort(domain: "cleared.example.com", decision: block, timestamp: at(100))

            // A second connection to the SAME file holds the write lock across flush()'s own
            // BEGIN IMMEDIATE, so its commit can't acquire it before the busy timeout expires.
            var blockerHandle: OpaquePointer?
            XCTAssertEqual(
                sqlite3_open_v2(url.path, &blockerHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil),
                SQLITE_OK
            )
            let blocker = try XCTUnwrap(blockerHandle)
            defer { sqlite3_close_v2(blocker) }
            XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)

            XCTAssertFalse(log.flush(), "the commit could not acquire the write lock, so the buffer must not report drained")
            XCTAssertEqual(log.count(), 0, "the batch stays buffered for its own retry, not silently dropped")

            XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil), SQLITE_OK)
            XCTAssertTrue(log.flush(), "once the contending writer releases the lock, the retained batch commits")
            XCTAssertEqual(log.count(), 1)
        }
    }

    /// The resurrection vector the terminal drop exists to close, demonstrated with the
    /// RETAIN-and-retry `flush()`: a failed drain retains its batch and arms an async retry
    /// on the log's own queue, and once the contending writer releases the lock that retry
    /// commits the batch — AFTER a terminal caller has already returned, with no coupled
    /// prune ever running (Codex P2, PR #351 round 7). Fine mid-session (the dirty-retained
    /// debounced pass prunes within a cadence); fatal on stop/sleep.
    func testRetainedBatchArmedRetryCommitsOnceTheLockReleases() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-retry-resurrect") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            let log = try DNSEventLog(url: url, bestEffortFlushInterval: 0.05, bestEffortFlushRowCap: 1_000)

            // ORDER IS LOAD-BEARING: the contending writer takes the lock BEFORE the append.
            // The 50 ms interval is required by the retry half below, so the append also arms
            // a 50 ms tick — appending first leaves a window in which that tick drains the
            // buffer against a still-UNCONTENDED store, and `flush()` then reports `true` for
            // an empty buffer instead of the contended failure under test. That window exceeds
            // 50 ms whenever the runner is loaded (spurious CI failure on PR #653). Taking the
            // lock first makes every commit attempt in the window — the tick's and `flush()`'s
            // own — fail and re-retain the batch, so the assertion below is deterministic.
            var blockerHandle: OpaquePointer?
            XCTAssertEqual(
                sqlite3_open_v2(url.path, &blockerHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil),
                SQLITE_OK
            )
            let blocker = try XCTUnwrap(blockerHandle)
            defer { sqlite3_close_v2(blocker) }
            XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)

            log.appendBestEffort(domain: "cleared.example.com", decision: block, timestamp: at(100))

            XCTAssertFalse(log.flush(), "contended drain retains the batch and arms the retry")
            // Pins that the drain committed NOTHING, so the row counted after the rollback can
            // only have come from the armed retry — without this the closing assertion would
            // still pass if `flush()` had somehow committed the batch itself.
            XCTAssertEqual(log.count(), 0, "the contended drain must not have committed the batch")
            XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil), SQLITE_OK)

            let deadline = Date().addingTimeInterval(5)
            while log.count() == 0, Date() < deadline {
                usleep(20_000)
            }
            XCTAssertEqual(log.count(), 1, "the armed retry commits the retained batch once the lock releases")
        }
    }

    /// `flushOrDiscard()` is the terminal-drain shape: a contended commit DROPS the batch
    /// instead of retaining it, so the retry the failure armed finds an empty buffer and
    /// commits nothing — cleared rows cannot be resurrected after a stop/sleep caller has
    /// returned. Waits past several retry intervals to prove the drop, not just observe
    /// the retry hasn't fired yet.
    func testFlushOrDiscardDropsTheBatchSoTheArmedRetryCannotResurrectIt() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-terminal-drop") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            let log = try DNSEventLog(url: url, bestEffortFlushInterval: 0.05, bestEffortFlushRowCap: 1_000)

            // Lock before append, for the reason spelled out in
            // testRetainedBatchArmedRetryCommitsOnceTheLockReleases: appending first lets the
            // 50 ms tick drain the buffer uncontended, and `flushOrDiscard()` then reports
            // `true` for an empty buffer instead of the drop under test.
            var blockerHandle: OpaquePointer?
            XCTAssertEqual(
                sqlite3_open_v2(url.path, &blockerHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil),
                SQLITE_OK
            )
            let blocker = try XCTUnwrap(blockerHandle)
            defer { sqlite3_close_v2(blocker) }
            XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)

            log.appendBestEffort(domain: "cleared.example.com", decision: block, timestamp: at(100))

            XCTAssertFalse(log.flushOrDiscard(), "contended terminal drain reports the drop")
            XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil), SQLITE_OK)

            Thread.sleep(forTimeInterval: 0.3)
            XCTAssertEqual(log.count(), 0, "the dropped batch must not be resurrected by the armed retry")
            XCTAssertTrue(log.flush(), "the buffer is genuinely empty, not retained")
            XCTAssertEqual(log.count(), 0)
        }
    }

    /// A discarded failure must also CLEAR the retry backoff — the buffer is empty, so there
    /// is nothing left to back off for, and a stranded flag would push every later
    /// cap-reaching append onto the scheduled-interval path (the armed retry no-ops on the
    /// empty buffer without clearing it), weakening the row-cap durability bound for the
    /// rest of a reused instance's session (Codex P3, PR #354 round 3). The far interval
    /// means only the restored cap-triggered immediate flush can commit the reuse rows.
    func testDiscardedFailureDoesNotStrandTheBackoff() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-discard-unstrand") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            let log = try DNSEventLog(url: url, bestEffortFlushInterval: 3_600, bestEffortFlushRowCap: 2)

            var blockerHandle: OpaquePointer?
            XCTAssertEqual(
                sqlite3_open_v2(url.path, &blockerHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil),
                SQLITE_OK
            )
            let blocker = try XCTUnwrap(blockerHandle)
            defer { sqlite3_close_v2(blocker) }
            XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)

            // Cap-hit attempt fails and arms the backoff (count() is the queue barrier),
            // then the terminal drain fails too and DISCARDS — which must clear the flag.
            log.appendBestEffort(domain: "seed-a.example.com", decision: block, timestamp: at(100))
            log.appendBestEffort(domain: "seed-b.example.com", decision: block, timestamp: at(101))
            XCTAssertEqual(log.count(), 0)
            XCTAssertFalse(log.flushOrDiscard())

            XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil), SQLITE_OK)
            log.appendBestEffort(domain: "reuse-a.example.com", decision: block, timestamp: at(200))
            log.appendBestEffort(domain: "reuse-b.example.com", decision: block, timestamp: at(201))
            XCTAssertEqual(log.count(), 2, "a discarded failure must not strand the backoff on an empty buffer")
        }
    }

    /// After a failed batch commit, further appends past the row cap must only BUFFER until
    /// the armed retry (or an explicit drain) succeeds — without the backoff, every event
    /// arriving over a still-held lock starts a fresh transaction attempt that rides the full
    /// 2s busy timeout, backing up the log queue one stall per event and making stop/sleep
    /// drains wait behind the pile (Codex P2, lavasec-ios#54 sync review). Observable via
    /// qaFlushRetries: exactly ONE failed attempt despite cap-exceeding appends afterwards.
    #if DEBUG || LAVA_QA_TOOLS
    func testFailedFlushBacksOffCapTriggeredRetriesUntilAnAttemptSucceeds() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-flush-backoff") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            let log = try DNSEventLog(url: url, bestEffortFlushInterval: 3_600, bestEffortFlushRowCap: 2)
            _ = log.writeInstrumentationSnapshotAndReset()

            var blockerHandle: OpaquePointer?
            XCTAssertEqual(
                sqlite3_open_v2(url.path, &blockerHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil),
                SQLITE_OK
            )
            let blocker = try XCTUnwrap(blockerHandle)
            defer { sqlite3_close_v2(blocker) }
            XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)

            // Hitting the cap triggers the one immediate attempt, which fails (2s busy) and
            // arms the backoff.
            log.appendBestEffort(domain: "a.example.com", decision: block, timestamp: at(100))
            log.appendBestEffort(domain: "b.example.com", decision: block, timestamp: at(101))
            // These exceed the cap while the lock is still held: with backoff they must only
            // buffer — no fresh transaction attempts.
            log.appendBestEffort(domain: "c.example.com", decision: block, timestamp: at(102))
            log.appendBestEffort(domain: "d.example.com", decision: block, timestamp: at(103))

            let window = log.writeInstrumentationSnapshotAndReset()
            XCTAssertEqual(window.flushRetries, 1, "exactly one failed attempt — cap-triggered retries must back off while the failure persists")
            XCTAssertEqual(window.flushes, 0)

            XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil), SQLITE_OK)
            // An explicit drain bypasses the backoff, succeeds, and clears it.
            XCTAssertTrue(log.flush())
            XCTAssertEqual(log.count(), 4)
            // Backoff cleared: the cap forces an immediate commit again (interval is 3600,
            // so only a cap-triggered flush can have committed these).
            log.appendBestEffort(domain: "e.example.com", decision: block, timestamp: at(104))
            log.appendBestEffort(domain: "f.example.com", decision: block, timestamp: at(105))
            XCTAssertEqual(log.count(), 6)
        }
    }
    /// A tick that expired DURING a failed attempt's 2s busy wait sits queued right behind
    /// the failure — without supersession it fires immediately and rides a SECOND
    /// back-to-back busy timeout, violating the one-attempt-per-interval bound (Codex P3,
    /// PR #354 round 4). The 1s interval puts the tick's expiry inside the 2s busy window;
    /// the snapshot barrier lands right after the (instant, superseded) stale tick, a full
    /// second before the re-armed fresh tick could fire.
    func testStaleTickQueuedBehindAFailedFlushDoesNotStartASecondBusyAttempt() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-stale-tick") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            let log = try DNSEventLog(url: url, bestEffortFlushInterval: 1.0, bestEffortFlushRowCap: 2)
            _ = log.writeInstrumentationSnapshotAndReset()

            var blockerHandle: OpaquePointer?
            XCTAssertEqual(
                sqlite3_open_v2(url.path, &blockerHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil),
                SQLITE_OK
            )
            let blocker = try XCTUnwrap(blockerHandle)
            defer { sqlite3_close_v2(blocker) }
            XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)

            // Append 1 arms the 1s tick; append 2 hits the cap and starts the attempt that
            // busy-waits ~2s — the tick expires mid-wait (t≈1s) and queues right behind it.
            log.appendBestEffort(domain: "seed-a.example.com", decision: block, timestamp: at(100))
            log.appendBestEffort(domain: "seed-b.example.com", decision: block, timestamp: at(101))

            // Sleep past the failure (t≈2s) so the snapshot barrier below is enqueued AFTER
            // the stale tick's queued closure — enqueueing it earlier would put it ahead of
            // the stale tick in queue order and it could never observe the second attempt
            // (this test's own first draft made exactly that mistake and its RED never
            // fired). With supersession the stale tick no-ops instantly and the snapshot
            // runs at t≈2.5 with one recorded failure; without it, the stale tick rides a
            // second 2s busy wait and the snapshot reports two.
            Thread.sleep(forTimeInterval: 2.5)
            let window = log.writeInstrumentationSnapshotAndReset()
            XCTAssertEqual(window.flushRetries, 1, "the stale tick queued behind the failure must not ride a second back-to-back busy timeout")

            XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil), SQLITE_OK)
            XCTAssertTrue(log.flush())
            XCTAssertEqual(log.count(), 2)
        }
    }
    #endif

    /// While the backoff suppresses cap-triggered attempts, the buffer must stay bounded at
    /// APPEND time — the flush path's 8x-cap trim never runs during backoff, so a DNS burst
    /// within the flush interval would otherwise grow resident state past the advertised
    /// bound (INV-MEM-1; Codex P2, PR #354 review). Oldest dropped first, same as the
    /// failure-path trim.
    func testBackoffBufferStaysBoundedAtAppendTime() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-backoff-bound") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            // Row cap 2 -> retained cap 16.
            let log = try DNSEventLog(url: url, bestEffortFlushInterval: 3_600, bestEffortFlushRowCap: 2)

            var blockerHandle: OpaquePointer?
            XCTAssertEqual(
                sqlite3_open_v2(url.path, &blockerHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil),
                SQLITE_OK
            )
            let blocker = try XCTUnwrap(blockerHandle)
            defer { sqlite3_close_v2(blocker) }
            XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)

            // Two appends hit the cap; the one attempt fails, arming the backoff. The
            // count() call is a queue.sync barrier: it does not return until the seed
            // attempt has actually FAILED (releasing the blocker before then would let the
            // in-flight attempt's busy retry succeed and never arm the backoff — a race
            // this test caught in its own first draft). Zero rows: the failed txn rolled
            // back.
            log.appendBestEffort(domain: "seed-a.example.com", decision: block, timestamp: at(100))
            log.appendBestEffort(domain: "seed-b.example.com", decision: block, timestamp: at(101))
            XCTAssertEqual(log.count(), 0)

            // A burst of 20 more arrives while the lock is still held and the backoff is
            // armed: each must only buffer, trimmed to the 8x cap as it lands.
            for index in 0..<20 {
                log.appendBestEffort(domain: "burst-\(index).example.com", decision: block, timestamp: at(Double(102 + index)))
            }

            XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil), SQLITE_OK)
            XCTAssertTrue(log.flush())
            XCTAssertEqual(log.count(), 16, "22 buffered events must have been trimmed to the 8x retained cap, oldest first")
        }
    }

    /// `prune` THROWS (rather than silently no-oping) when a contending writer holds the lock
    /// past the busy timeout — the error the tunnel's drain-and-prune helper must surface in
    /// its return value: the clear writer can grab the lock BETWEEN a successful drain and
    /// the coupled prune, and a swallowed failure there reports a pass complete with
    /// pre-clear rows freshly committed and unpruned (PR #351 round 5).
    func testPruneThrowsWhenAContendingWriterHoldsTheLock() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-prune-contention") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            let log = try DNSEventLog(url: url)
            try log.append(domain: "old.example.com", decision: block, timestamp: at(100))

            var blockerHandle: OpaquePointer?
            XCTAssertEqual(
                sqlite3_open_v2(url.path, &blockerHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil),
                SQLITE_OK
            )
            let blocker = try XCTUnwrap(blockerHandle)
            defer { sqlite3_close_v2(blocker) }
            XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)

            XCTAssertThrowsError(try log.prune(before: at(500)))

            XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(try log.prune(before: at(500)), 1, "the same prune succeeds once the lock is released")
        }
    }

    /// Best-effort appends must BUFFER on the log's queue and commit together on `flush()` —
    /// one transaction per flush window, not one per event. The per-event transaction shape
    /// re-appended the same hot B-tree pages to the WAL on every commit: ~175x flash write
    /// amplification measured on a real 3.4-day device stream (UR-53 follow-up, 2026-07-12).
    func testBestEffortAppendsBufferUntilFlushAndCommitTogether() throws {
        // Interval far past the test's lifetime and a cap it can't hit: only flush() commits.
        let log = try DNSEventLog(inMemory: true, bestEffortFlushInterval: 3_600, bestEffortFlushRowCap: 1_000)
        log.appendBestEffort(domain: "a.example.com", decision: block, timestamp: at(100))
        log.appendBestEffort(domain: "b.example.com", decision: allow, timestamp: at(101))
        log.appendBestEffort(domain: "c.example.com", decision: block, timestamp: at(102))

        // count() serializes behind the appends on the log's queue, so 0 here proves the
        // events are buffered, not committed per event.
        XCTAssertEqual(log.count(), 0)

        log.flush()
        XCTAssertEqual(log.count(), 3)
        XCTAssertEqual(log.page(action: .block, limit: 10).map(\.domain), ["c.example.com", "a.example.com"])
        XCTAssertEqual(log.page(action: .allow, limit: 10).map(\.domain), ["b.example.com"])
    }

    /// Reaching the row cap must commit immediately (bounding both memory and what a jetsam
    /// could drop) without waiting for the interval tick or an explicit flush().
    func testBestEffortRowCapForcesImmediateCommit() throws {
        let log = try DNSEventLog(inMemory: true, bestEffortFlushInterval: 3_600, bestEffortFlushRowCap: 2)
        log.appendBestEffort(domain: "a.example.com", decision: block, timestamp: at(100))
        log.appendBestEffort(domain: "b.example.com", decision: block, timestamp: at(101))

        XCTAssertEqual(log.count(), 2)
    }

    /// The interval tick must commit a below-cap buffer on its own — no explicit flush(), no
    /// further appends — or sparse traffic would sit unpersisted until the next lifecycle drain.
    func testBestEffortIntervalTickCommitsWithoutExplicitFlush() throws {
        let log = try DNSEventLog(inMemory: true, bestEffortFlushInterval: 0.05, bestEffortFlushRowCap: 1_000)
        log.appendBestEffort(domain: "a.example.com", decision: block, timestamp: at(100))

        let deadline = Date().addingTimeInterval(5)
        while log.count() == 0, Date() < deadline {
            usleep(20_000)
        }
        XCTAssertEqual(log.count(), 1)
    }

    #if DEBUG || LAVA_QA_TOOLS
    /// The QA write-path instrumentation must count committed flushes, their rows, and the
    /// WAL frames they append (frames × 4 KB ≈ the store's flash-write volume — the metric
    /// behind the UR-53 follow-up's write-amplification finding), and must reset on pull.
    /// File-backed on purpose: an in-memory database has no WAL, so the frame hook only
    /// fires against a real file.
    func testWriteInstrumentationCountsFlushesRowsAndWALFrames() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-instrumentation") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            let log = try DNSEventLog(url: url, bestEffortFlushInterval: 3_600, bestEffortFlushRowCap: 1_000)
            // Drop the schema-creation commits so the window under test is only the flush.
            _ = log.writeInstrumentationSnapshotAndReset()

            log.appendBestEffort(domain: "a.example.com", decision: block, timestamp: at(100))
            log.appendBestEffort(domain: "b.example.com", decision: allow, timestamp: at(101))
            log.appendBestEffort(domain: "c.example.com", decision: block, timestamp: at(102))
            log.flush()

            let window = log.writeInstrumentationSnapshotAndReset()
            XCTAssertEqual(window.flushes, 1, "one batch commit, not one per event")
            XCTAssertEqual(window.flushedRows, 3)
            XCTAssertEqual(window.flushRetries, 0)
            XCTAssertGreaterThan(window.walFramesWritten, 0)

            let drained = log.writeInstrumentationSnapshotAndReset()
            XCTAssertEqual(drained.flushes, 0)
            XCTAssertEqual(drained.flushedRows, 0)
            XCTAssertEqual(drained.walFramesWritten, 0)
        }
    }

    func testQAWALInstrumentationPreservesAutomaticCheckpointing() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-auto-checkpoint") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            let log = try DNSEventLog(url: url)
            for index in 0..<1_000 {
                try log.append(domain: "site-\(index).example", decision: block, timestamp: at(Double(index)))
            }
            let frames = log.writeInstrumentationSnapshotAndReset().walFramesWritten
            XCTAssertGreaterThan(frames, 2_000, "The workload must cross the default checkpoint threshold more than once")
            let wal = URL(fileURLWithPath: url.path + "-wal")
            let bytes = try wal.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            XCTAssertLessThan(bytes, 5_000_000, "Counting must retain default WAL reuse, rather than accumulating every commit")
            XCTAssertEqual(log.count(), 1_000)
        }
    }

    /// A WAL checkpoint (autocheckpoint's default ~1000-page trigger, or an explicit
    /// `wal_checkpoint`) resets the frame count SQLite reports via `sqlite3_wal_hook` on the
    /// NEXT commit — the common case this metric must treat as a new baseline, not the 32-bit
    /// wraparound an earlier version of the hook mistook every drop for, which added ~2.1B
    /// bogus frames per ordinary checkpoint (Codex catch, PR #351 review).
    func testWALFrameCounterTreatsACheckpointResetAsANewBaselineNotAWraparound() throws {
        try withTemporaryDirectory(prefix: "dns-event-log-wal-reset") { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")
            let log = try DNSEventLog(url: url, bestEffortFlushInterval: 3_600, bestEffortFlushRowCap: 1_000)
            try log.append(domain: "before-checkpoint.example.com", decision: block, timestamp: at(100))
            _ = log.writeInstrumentationSnapshotAndReset()

            // A second connection to the SAME file forces a checkpoint, resetting the WAL frame
            // count SQLite will report on the log's next commit.
            var checkpointConnection: OpaquePointer?
            XCTAssertEqual(
                sqlite3_open_v2(url.path, &checkpointConnection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil),
                SQLITE_OK
            )
            let connection = try XCTUnwrap(checkpointConnection)
            defer { sqlite3_close_v2(connection) }
            XCTAssertEqual(sqlite3_exec(connection, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil), SQLITE_OK)

            try log.append(domain: "after-checkpoint.example.com", decision: block, timestamp: at(200))
            let window = log.writeInstrumentationSnapshotAndReset()
            // A handful of frames for one small commit — not the ~2.1B a wraparound
            // misinterpretation of the reset would add.
            XCTAssertGreaterThan(window.walFramesWritten, 0)
            XCTAssertLessThan(window.walFramesWritten, 1_000)
        }
    }

    /// Prune passes, aged-out rows, and (post-#339 gated) orphan sweeps are counted per
    /// window; a no-op pass counts as a pass with zero rows and no sweep.
    func testWriteInstrumentationCountsPrunePassesAndSweeps() throws {
        let log = try makeLog()
        try log.append(domain: "old.example.com", decision: block, timestamp: at(100))
        try log.append(domain: "old-allowed.example.com", decision: allow, timestamp: at(100))
        try log.append(domain: "fresh.example.com", decision: block, timestamp: at(1_000))
        _ = log.writeInstrumentationSnapshotAndReset()

        XCTAssertEqual(try log.prune(before: at(500)), 2)
        let deleting = log.writeInstrumentationSnapshotAndReset()
        XCTAssertEqual(deleting.prunePasses, 1)
        XCTAssertEqual(deleting.prunedRows, 2)
        XCTAssertEqual(deleting.orphanSweeps, 1)

        XCTAssertEqual(try log.prune(before: at(500)), 0)
        let noOp = log.writeInstrumentationSnapshotAndReset()
        XCTAssertEqual(noOp.prunePasses, 1)
        XCTAssertEqual(noOp.prunedRows, 0)
        XCTAssertEqual(noOp.orphanSweeps, 0, "a pass that deleted nothing must not sweep")
    }
    #endif

    func testSeedIfEmptyOnlyPopulatesAnEmptyLog() throws {
        let log = try makeLog()
        let seedEvents = [
            DNSQueryEvent(timestamp: at(100), domain: "ads.example.com", decision: block),
            DNSQueryEvent(timestamp: at(101), domain: "apple.com", decision: allow)
        ]
        try log.seedIfEmpty(from: seedEvents)
        XCTAssertEqual(log.count(), 2)

        // A second seed is a no-op — the log is no longer empty.
        try log.seedIfEmpty(from: seedEvents)
        XCTAssertEqual(log.count(), 2)
    }

    func testEntryDecisionRoundTripsActionAndReason() throws {
        let log = try makeLog()
        let threat = FilterDecision(action: .block, reason: .threatGuardrail)
        try log.append(domain: "malware.example.com", decision: threat, timestamp: at(100))

        let entry = try XCTUnwrap(log.page(action: .block, limit: 10).first)
        XCTAssertEqual(entry.decision.action, .block)
        XCTAssertEqual(entry.decision.reason, .threatGuardrail)
        XCTAssertEqual(entry.domain, "malware.example.com")
    }

    /// A decision recorded in the exact millisecond a user clears Domain History must not survive
    /// the clear: `clearFloorMilliseconds` sits one ms past the clear moment so the row is both
    /// hidden by the read floor (ts >= floor) and removed by the prune (ts < floor). Storing the
    /// raw (truncated) clear millisecond previously left such same-ms rows visible AND unpruned
    /// (lavasec-ios#51 Codex review).
    func testClearFloorExcludesSameMillisecondEvents() throws {
        let log = try DNSEventLog(inMemory: true)
        // Fractional milliseconds so the test also exercises the rounding, not just whole ms.
        let clearMoment = Date(timeIntervalSince1970: 1_000.4005)
        try log.append(domain: "same-ms.example", decision: block, timestamp: clearMoment)
        try log.append(domain: "post.example", decision: block, timestamp: clearMoment.addingTimeInterval(0.002))

        let floorMs = DNSEventLog.clearFloorMilliseconds(for: clearMoment)
        // Read floor (ts >= floor) hides the same-ms pre-clear row, keeps the later one.
        XCTAssertEqual(
            log.pageAllActions(before: nil, since: floorMs, limit: 10).map(\.domain),
            ["post.example"]
        )
        // Prune to the same boundary (ts < floor) physically removes the same-ms row.
        _ = try log.prune(before: Date(timeIntervalSince1970: Double(floorMs) / 1000))
        XCTAssertEqual(
            log.pageAllActions(before: nil, since: nil, limit: 10).map(\.domain),
            ["post.example"]
        )
    }

    /// The async local-log export drains this store off the main actor (#340 follow-up), so a
    /// "clear logs" action from any screen could prune it mid-drain. A dedicated reader that pins
    /// a `beginSnapshot()` read transaction must keep seeing every row it started with even when
    /// another connection deletes them all, so the saved archive can't be truncated by a
    /// concurrent clear. Requires a file-backed WAL database (two connections over one file).
    func testExportSnapshotIsImmuneToConcurrentPrune() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("dns-events.sqlite")

            // Writer seeds 200 events across both actions.
            let writer = try DNSEventLog(url: url, readOnly: false)
            for index in 0..<200 {
                try writer.append(
                    domain: "row-\(index).example",
                    decision: index.isMultiple(of: 2) ? allow : block,
                    timestamp: at(1_000_000 + Double(index))
                )
            }

            // Dedicated export reader pins a snapshot. Crucially the prune below happens BEFORE
            // the reader's first page, so this also proves beginSnapshot() pins immediately (a
            // deferred BEGIN would only pin at the first read, after the prune).
            let reader = try DNSEventLog(url: url, readOnly: true)
            reader.beginSnapshot()

            // A concurrent clear physically prunes EVERY row via the writer before the first read.
            let deleted = try writer.prune(before: at(2_000_000))
            XCTAssertEqual(deleted, 200)

            // The snapshot reader must still stream all 200 rows — immune to the prune.
            var collected: [DNSEventLog.Entry] = []
            var cursor: DNSEventLog.Cursor?
            while true {
                let page = reader.pageAllActions(before: cursor, since: nil, limit: 50)
                if page.isEmpty { break }
                collected.append(contentsOf: page)
                guard page.count == 50, let next = page.last?.cursor else { break }
                cursor = next
            }
            reader.endSnapshot()

            XCTAssertEqual(collected.count, 200, "export snapshot dropped rows to a concurrent prune")
            XCTAssertEqual(Set(collected.map(\.domain)).count, 200)

            // After the snapshot ends, a fresh read reflects the prune (no stale snapshot leak).
            XCTAssertTrue(reader.pageAllActions(before: nil, since: nil, limit: 50).isEmpty)
        }
    }
}
