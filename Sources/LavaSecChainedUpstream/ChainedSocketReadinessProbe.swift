import Foundation
import LavaSecKit
import Network

/// Asks whether the chain's own socket can come up on the current interface, before a
/// surrender recovery replaces a working DNS-only tunnel with a chained start.
///
/// A verified HTTPS check shows the physical path carries TCP. It does not show that a UDP
/// socket bound to that interface and aimed at the chain's endpoint can become ready. In the
/// 2026-12-19 field export every such channel sat in `waiting:posix-50` for 61 minutes while
/// all 172 HTTPS checks verified, and five recoveries restarted into it, each holding the
/// full-tunnel routes for 36 seconds before surrendering again (lavasec-infra
/// plans/2026-12-18-ios-connectivity-recovery-tree-hardening-plan.md, defect 11).
///
/// The probe opens that socket with `ChainedUpstreamChannelParameters`, the parameters the
/// chain itself uses, waits for `ready`, and closes it. It sends no datagram, so the peer sees
/// nothing and a ready socket says nothing about the peer.
public enum ChainedSocketReadinessProbe {
    /// What one probe found.
    public enum Outcome: Equatable, Sendable {
        /// The bound socket reached `ready`.
        case ready
        /// The socket was opened and did not reach `ready` inside the bound.
        case notReady(lastState: String)
        /// No socket was opened, so there is no evidence either way.
        case notProbed(reason: String)

        /// Only a socket that was opened and stayed unready declines a recovery. A probe that
        /// could not run leaves the decision where it was before the probe existed.
        /// pinned: ChainedSocketReadinessProbeTests.testOnlyAnOpenedUnreadySocketDeclinesRecovery
        public var permitsRecovery: Bool {
            if case .notReady = self { return false }
            return true
        }
    }

    /// How long the socket is given. A healthy interface readies a UDP socket in milliseconds.
    public static let boundSeconds: TimeInterval = 3

    /// The address the chain's first socket connects to: the entry hop's when there is one,
    /// as `ChainedUpstreamSessionFactory.makeChannel` chooses it.
    /// pinned: ChainedSocketReadinessProbeTests.testTheProbedEndpointIsTheEntryHopWhenThereIsOne
    public static func transportEndpoint(for configuration: ChainedUpstreamConfiguration) -> ChainedEndpointAddress? {
        let first = configuration.precedingHops.first ?? configuration
        return ChainedEndpointAddress(literal: first.endpointHost, port: first.endpointPort)
    }

    /// Opens the socket and BLOCKS the caller until it is ready, fails, or `bound` passes.
    ///
    /// Call it only from a queue that may wait: the surrender-recovery task already runs its
    /// Keychain read on a global queue for the same reason (INV-QUEUE-1).
    /// pinned: ChainedSocketReadinessProbeTests.testAnUnbindableInterfaceIsNotProbedRatherThanDeclined
    public static func run(
        endpoint: ChainedEndpointAddress, binding: ChainedBindableInterface,
        liveInterfaces: [NWInterface], bound: TimeInterval = boundSeconds
    ) -> Outcome {
        guard let parameters = ChainedUpstreamChannelParameters.make(for: binding, among: liveInterfaces),
              let port = NWEndpoint.Port(rawValue: endpoint.port)
        else { return .notProbed(reason: "unbindable-interface") }
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.literal), port: port, using: parameters)
        let observation = Observation()
        let settled = DispatchSemaphore(value: 0)
        connection.stateUpdateHandler = { state in
            if observation.note(state) { settled.signal() }
        }
        connection.start(queue: DispatchQueue(label: "LavaSec.chained-socket-readiness-probe", qos: .utility))
        _ = settled.wait(timeout: .now() + bound)
        let outcome = observation.close()
        connection.cancel()
        return outcome
    }

    /// The last state seen, frozen at `close` so the probe's own cancel cannot overwrite it.
    private final class Observation: @unchecked Sendable {
        private let lock = NSLock()
        private var lastState = "setup"
        private var isReady = false
        private var isClosed = false

        /// Records a state. Returns true once, when the socket is ready or has failed.
        func note(_ state: NWConnection.State) -> Bool {
            lock.withLock { () -> Bool in
                guard !isClosed, !isReady else { return false }
                lastState = ChainedUpstreamChannel.describe(state)
                switch state {
                case .ready:
                    isReady = true
                    return true
                case .failed:
                    isClosed = true
                    return true
                default:
                    return false
                }
            }
        }

        func close() -> Outcome {
            lock.withLock { () -> Outcome in
                isClosed = true
                return isReady ? .ready : .notReady(lastState: lastState)
            }
        }
    }
}
