import XCTest

/// The wall clock can step in either direction; the continuous clock cannot and runs through
/// sleep. Every place the provider compares `Date()` against a stored date is listed here with
/// why a step cannot hurt it, so a new one is a decision. This covers direct comparisons only:
/// a `now: Date()` handed to a LavaSecKit policy is that policy's own tests' subject.
final class WallClockExpirySourceTests: XCTestCase {
    private static let patterns = [
        ".timeIntervalSince(", "> Date()", ">= Date()", "< Date()", "<= Date()", "Date() >", "Date() <",
        "Date() ==", "Date() !=", "== Date()", "!= Date()", "Date().compare(", ".compare(Date())",
    ]
    private static let epochReads = ["Date().timeIntervalSince1970", "Date().timeIntervalSinceReferenceDate"]
    private static let orderings = [" > ", " < ", " >= ", " <= "]

    private static func comparesTheWallClock(_ line: String) -> Bool {
        patterns.contains(where: { line.contains($0) })
            || (epochReads.contains(where: { line.contains($0) }) && orderings.contains(where: { line.contains($0) }))
    }

    private static let pauseReason = """
        the pause deadline is a wall date the user set and it crosses restarts; a backward step is \
        bounded by ProtectionPauseStore.maxPauseDuration
        """

    /// Trimmed source line, how many times it occurs, and why a clock step is harmless there.
    private static let allowed: [String: (count: Int, reason: String)] = [
        "let pauseIsActive = pauseUntil.map { $0 > Date() } ?? false": (2, pauseReason),
        "let isPaused = pauseUntil.map { $0 > Date() } ?? false": (1, pauseReason),
        "guard Date() >= until else {": (1, pauseReason),
        "let evidenceAge = Date().timeIntervalSince(evidenceAt)":
            (1, "an age outside 0...interval in either direction probes normally"),
        "let sinceLastWireProbe = Date().timeIntervalSince(lastWireSmokeProbeAt)":
            (1, "a negative age probes normally; a forward step only probes sooner"),
        "let elapsedMs = firstDNSDecisionReferenceAt.map { Int((Date().timeIntervalSince($0) * 1_000).rounded()) }":
            (1, "logged duration"),
        "let duration = Date().timeIntervalSince(settingsStartedAt)": (1, "logged duration"),
        "\"sleptSeconds\": String(format: \"%.1f\", Date().timeIntervalSince(sleepBeganAt))": (1, "logged duration"),
        "let duration = Date().timeIntervalSince(startedAt)": (1, "logged duration"),
        "elapsedMilliseconds: Int(max(0, Date().timeIntervalSince(diagnosticStartedAt)) * 1_000),":
            (1, "logged duration"),
    ]

    func testEveryDirectWallClockComparisonInTheProviderIsListedWithItsReason() throws {
        var found: [String: Int] = [:]
        for line in try readPacketTunnelProviderSource().components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//"), trimmed.contains("Date()"),
                  Self.comparesTheWallClock(trimmed) else { continue }
            found[trimmed, default: 0] += 1
        }
        for (line, count) in found {
            XCTAssertEqual(Self.allowed[line]?.count, count, """
                the provider compares the wall clock here: `\(line)`. A wall-clock step can stretch or \
                cut a wait, and the wall clock is not what "elapsed" means across sleep. Use \
                MonotonicDeadline or the publication clock, or list the line with why a step is harmless.
                """)
        }
        for line in Self.allowed.keys {
            XCTAssertNotNil(found[line], "listed but no longer in the provider: `\(line)`")
        }
    }
}
