import Foundation

/// Network ownership of a usable Device DNS capture, independent of the captured resolver addresses.
/// Empty reads under Lava's installed DNS settings cannot make an old network's capture current.
public struct DeviceDNSCaptureProvenance: Equatable, Sendable {
    /// Path epoch that owned the most recent usable capture, or `nil` before any usable capture.
    public private(set) var captureEpoch: Int?
    /// Capture time retained for diagnostics; elapsed wall time does not establish network ownership.
    public private(set) var capturedAt: Date?
    /// Whether a pre-monitor startup capture is waiting for its one initial satisfied-path binding.
    public private(set) var awaitingInitialPath = false

    private var hasObservedPath = false

    /// Creates an owner with no captured addresses or observed path.
    public init() {}

    /// Records only usable address captures. A masked or empty read preserves the prior provenance.
    /// A fresh usable capture on an already observed path immediately belongs to that path epoch.
    public mutating func recordCapture(
        hasUsableAddresses: Bool, pathEpoch: Int, awaitingInitialPath: Bool, now: Date
    ) {
        guard hasUsableAddresses else { return }
        captureEpoch = pathEpoch
        capturedAt = now
        self.awaitingInitialPath = awaitingInitialPath && !hasObservedPath
    }

    /// Binds a cold capture once, only when the monitor's first observation is satisfied.
    /// Later handoffs, wake observations, and masked recaptures never rewrite its capture epoch.
    /// pinned: DeviceDNSCaptureProvenanceTests.testLaterPathChangesAndMaskedWakeReadsCannotRebindStartupCapture
    public mutating func observePath(epoch: Int, isInitialObservation: Bool, isSatisfied: Bool) {
        let isFirstObservation = !hasObservedPath
        hasObservedPath = true
        guard awaitingInitialPath else { return }
        awaitingInitialPath = false
        if isFirstObservation, isInitialObservation, isSatisfied, captureEpoch != nil {
            captureEpoch = epoch
        }
    }

    /// Whether a usable capture is owned by the supplied current network epoch.
    /// The caller separately checks live path satisfaction, address usability, routing, and tier permission.
    public func isCurrent(pathEpoch: Int) -> Bool {
        !awaitingInitialPath && capturedAt != nil && captureEpoch == pathEpoch
    }
}
