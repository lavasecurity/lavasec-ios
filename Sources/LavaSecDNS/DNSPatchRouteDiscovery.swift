import Foundation
@preconcurrency import Network
import LavaSecKit

/// Observes the effective address of the patch's IPv4 server on Wi-Fi and cellular.
/// No DNS question, website request or UDP payload is sent. An unsent UDP connection
/// asks Network.framework to evaluate the physical path, including NAT64 synthesis.
/// Whether iOS exposes every translated endpoint here remains a physical-device gate.
public final class DNSPatchRouteDiscovery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.lavasecurity.dns-patch-discovery")
    private let contract: DNSPatchContract
    private let update: @Sendable ([String]) -> Void
    private let initialCompletion: @Sendable (DNSPatchInitialDiscoveryPolicy.Completion) -> Void
    // All mutable state is queue-confined; cancel fences callbacks before clearing it.
    private var stopped = false
    private var monitors: [NWPathMonitor] = []
    private var connections: [Int: NWConnection] = [:]
    // Only one cellular evaluation can own a native candidate or a late translation watch.
    private var nativeCandidate: NWConnection?
    private var watchingTranslation = false
    private var waitRevision: UInt64 = 0
    private var observations: [Int: String] = [:]
    private var initialPolicy = DNSPatchInitialDiscoveryPolicy()
    private var pathGate = DNSPatchPathObservationGate<NWPath>()
    private let diagnostic: @Sendable ([String: String]) -> Void
    private let cellularTimeout: (@Sendable (NWInterface, NWPath?) -> Void)?
    private var initialSettled = false
    // Interfaces settled while their network was down. Their unsent connection stays as the
    // observer, so the endpoint is delivered when the interface comes up.
    private var deferredObservers: Set<Int> = []
    private var stages = ["awaiting-path", "awaiting-path"]

    /// Starts bounded path evaluation for the two physical transports used by Assist.
    public init(contract: DNSPatchContract,
        cellularTimeout: (@Sendable (NWInterface, NWPath?) -> Void)? = nil,
        diagnostic: @escaping @Sendable ([String: String]) -> Void = { _ in },
        initialCompletion: @escaping @Sendable (DNSPatchInitialDiscoveryPolicy.Completion) -> Void,
        update: @escaping @Sendable ([String]) -> Void) {
        self.cellularTimeout = cellularTimeout
        self.diagnostic = diagnostic
        self.contract = contract
        self.initialCompletion = initialCompletion
        self.update = update
        queue.async { [self] in start() }
    }

    /// Quiesces monitors and pending evaluations; late callbacks cannot publish new routes.
    public func cancel() {
        queue.async { [self] in
            let action = initialPolicy.cancel()
            stopMonitoring()
            publishInitialAction(action)
        }
    }

    private func start() {
        guard !stopped else { return }
        // One overall bound covers BOTH a silent first monitor and a pending
        // connection. Expiry is failure, never approval of an unknown NAT64 route. The one
        // exception is an interface the system reports as down beside an admitted one: it
        // carries no packets, so no route of its own is in use (the policy decides).
        // pinned: DNSPatchRouteDiscoverySourceTests.testInitialDiscoveryHasOneDeadlineAndPublishesEndpointsBeforeSettlement
        queue.asyncAfter(deadline: .now() + DNSPatchInitialDiscoveryPolicy.timeoutSeconds) { [weak self] in
            guard let self, !self.stopped else { return }
            // Read the live connection state, as the cellular QA comparison does. A label
            // recorded earlier can describe a wait the connection has already left.
            let down = self.connections.filter { Self.isNetworkDown($0.value.state) }.map { $0.key }
            let action = self.initialPolicy.deadlineDidExpire(
                networkDown: Set(down.compactMap(DNSPatchInitialDiscoveryPolicy.Interface.init(rawValue:))))
            // pinned: DNSPatchRouteDiscoverySourceTests.testADeferredInterfaceKeepsItsObserverUntilItsPathChanges
            if action == .complete(.succeeded) { self.deferredObservers = Set(down) }
            self.publishInitialAction(action)
        }
        for (key, type) in [NWInterface.InterfaceType.wifi, .cellular].enumerated() {
            let monitor = NWPathMonitor(requiredInterfaceType: type)
            monitor.pathUpdateHandler = { [weak self] path in
                self?.evaluate(path, key: key, type: type)
            }
            monitors.append(monitor)
            monitor.start(queue: queue)
        }
    }

    private func evaluate(_ path: NWPath, key: Int, type: NWInterface.InterfaceType) {
        guard !stopped else { return }
        guard let initialInterface = DNSPatchInitialDiscoveryPolicy.Interface(rawValue: key),
              pathGate.observe(path, on: initialInterface) else { return }
        // Repeated equivalent callbacks must not tear down the endpoint before it can settle.
        connections.removeValue(forKey: key)?.cancel()
        deferredObservers.remove(key)
        if type == .cellular { retireNativeCandidate() }
        noteStage(path.status == .satisfied ? "evaluating-endpoint" : "inactive", key: key)
        let initialAction = initialPolicy.pathObserved(initialInterface, isSatisfied: path.status == .satisfied)
        publishInitialAction(initialAction)
        let initialToken: UInt64?
        if case .evaluate(let token) = initialAction { initialToken = token } else { initialToken = nil }
        // Retain the last exact server route during a handoff; it claims no broad prefix.
        guard path.status == .satisfied else { return }
        guard let interface = path.availableInterfaces.first(where: { $0.type == type }),
              let literal = contract.serverAddresses.first(where: { IPv4Address($0) != nil }) else {
            if let initialToken {
                publishInitialAction(initialPolicy.evaluationCompleted(
                    initialInterface, token: initialToken, endpointIsAdmitted: false))
            }
            return
        }
        let parameters = NWParameters.udp
        parameters.requiredInterface = interface
        let connection = NWConnection(host: NWEndpoint.Host(literal), port: contract.serverURL == nil ? 853 : 443, using: parameters)
        connections[key] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, !self.stopped, self.connections[key] === connection else { return }
            if type == .cellular {
                self.waitRevision += 1
                if !self.watchingTranslation { self.retireNativeCandidate() }
            }
            switch state {
            case .ready:
                self.deferredObservers.remove(key)
                if type == .cellular { self.retireNativeCandidate() }
                self.noteStage("ready", key: key)
                var endpointIsAdmitted = false
                if let path = connection.currentPath, path.usesInterfaceType(type),
                   case .hostPort(let host, _) = path.remoteEndpoint {
                    let address: String?
                    switch host {
                    case .ipv4(let value): address = value.debugDescription
                    case .ipv6(let value): address = value.debugDescription
                    default: address = nil
                    }
                    if let address, self.contract.admitsObservedEndpoint(address) {
                        self.observations[key] = address
                        self.update(self.observations.keys.sorted().compactMap { self.observations[$0] })
                        endpointIsAdmitted = true
                    }
                }
                self.connections.removeValue(forKey: key)?.cancel()
                // FIFO callback delivery publishes the admitted destination BEFORE the
                // independent settlement signal, including unchanged/empty observations.
                // pinned: DNSPatchRouteDiscoverySourceTests.testInitialDiscoveryHasOneDeadlineAndPublishesEndpointsBeforeSettlement
                if let initialToken {
                    self.publishInitialAction(self.initialPolicy.evaluationCompleted(
                        initialInterface, token: initialToken, endpointIsAdmitted: endpointIsAdmitted))
                }
            case .waiting(let error):
                let code: String
                switch error {
                case .posix(let value): code = "posix-\(value.rawValue)"
                case .dns(let value): code = "dns-\(value)"
                case .tls(let value): code = "tls-\(value)"
                default: code = "other-network-error"
                }
                self.noteStage("waiting-\(code)", key: key)
                if type == .cellular, error == .posix(.ENETDOWN), !self.watchingTranslation {
                    self.evaluateNativeCellularRoute(connection, interface: interface, token: initialToken)
                }
            case .failed, .cancelled:
                self.deferredObservers.remove(key)
                if type == .cellular { self.retireNativeCandidate() }
                self.noteStage("failed", key: key)
                self.connections.removeValue(forKey: key)?.cancel()
                if let initialToken {
                    self.publishInitialAction(self.initialPolicy.evaluationCompleted(
                        initialInterface, token: initialToken, endpointIsAdmitted: false))
                }
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
            guard let self, let connection, self.connections[key] === connection else { return }
            // A deferred interface has no other observer, and an equivalent monitor callback
            // will not start another. Keep it through recovery until it reports an endpoint,
            // fails, or its path is replaced, whatever state it is in at this timeout.
            if self.deferredObservers.contains(key) { return }
            if type == .cellular {
                guard !self.watchingTranslation else { return }
                self.retireNativeCandidate()
            }
            self.connections.removeValue(forKey: key)?.cancel()
            if let initialToken {
                self.publishInitialAction(self.initialPolicy.evaluationCompleted(
                    initialInterface, token: initialToken, endpointIsAdmitted: false))
            }
        }
    }

    private func retireNativeCandidate() {
        nativeCandidate?.cancel()
        nativeCandidate = nil
        watchingTranslation = false
    }

    // A brief ENETDOWN can be normal while NAT64 is synthesized. Only a continuous
    // wait on the original socket may start the additional, payload-free evaluation.
    // pinned: DNSPatchRouteDiscoverySourceTests.testNativeCellularRecoveryRequiresLiveNetworkDownAndExactProfileIPv6
    private func evaluateNativeCellularRoute(_ original: NWConnection, interface: NWInterface, token: UInt64?) {
        let key = DNSPatchInitialDiscoveryPolicy.Interface.cellular.rawValue
        let revision = waitRevision
        queue.asyncAfter(deadline: .now() + 1) { [weak self, weak original] in
            guard let self, !self.stopped, let original, self.connections[key] === original,
                  self.waitRevision == revision, original.state == .waiting(.posix(.ENETDOWN)),
                  Self.isNativeOnly(self.monitors[key].currentPath, on: interface),
                  let literal = self.contract.serverAddresses.first(where: { IPv6Address($0) != nil }) else { return }
            let parameters = NWParameters.udp
            parameters.requiredInterface = interface
            let candidate = NWConnection(host: NWEndpoint.Host(literal),
                                         port: self.contract.serverURL == nil ? 853 : 443, using: parameters)
            self.nativeCandidate = candidate
            candidate.stateUpdateHandler = { [weak self, weak original, weak candidate] state in
                guard let self, !self.stopped, let original, let candidate,
                      self.connections[key] === original, self.nativeCandidate === candidate,
                      self.waitRevision == revision else { return }
                switch state {
                case .failed, .cancelled:
                    self.retireNativeCandidate()
                    return
                case .ready: break
                default: return
                }
                guard candidate.state == .ready, let path = candidate.currentPath,
                      case .hostPort(.ipv6(let host), _) = path.remoteEndpoint,
                      Self.admitsNativeRoute(contract: self.contract, address: host.debugDescription,
                          original: original.state, hasIPv4: original.currentPath?.supportsIPv4 == true,
                          monitorIsNativeOnly: Self.isNativeOnly(self.monitors[key].currentPath, on: interface),
                          candidateIsNativeOnly: Self.isNativeOnly(path, on: interface)) else {
                    self.retireNativeCandidate()
                    return
                }
                self.retireNativeCandidate()
                // Keep the original observer until translation, failure or path replacement.
                // A late NAT64 address still flows through the normal capture/install drain.
                self.watchingTranslation = true
                self.noteStage("native-ipv6-ready", key: key)
                self.observations[key] = literal
                self.update(self.observations.keys.sorted().compactMap { self.observations[$0] })
                if let token {
                    self.publishInitialAction(self.initialPolicy.evaluationCompleted(
                        .cellular, token: token, endpointIsAdmitted: true))
                }
            }
            candidate.start(queue: self.queue)
        }
    }

    private static func isNativeOnly(_ path: NWPath, on interface: NWInterface) -> Bool {
        interface.type == .cellular && path.status == .satisfied && path.usesInterfaceType(.cellular)
            && path.availableInterfaces.contains(interface) && path.supportsIPv6 && !path.supportsIPv4
    }

    static func admitsNativeRoute(contract: DNSPatchContract, address: String, original: NWConnection.State,
                                  hasIPv4: Bool, monitorIsNativeOnly: Bool, candidateIsNativeOnly: Bool) -> Bool {
        original == .waiting(.posix(.ENETDOWN)) && !hasIPv4 && monitorIsNativeOnly && candidateIsNativeOnly
            && IPv6Address(address) != nil && contract.serverAddresses.contains {
                ResolverAddressIdentity.denotesSameAddress($0, address)
            }
    }

    // A connection can advance to preparing without emitting a new stage label.
    // Check its live state before treating a last-recorded wait as persistent.
    static func isCellularTimeout(_ result: DNSPatchInitialDiscoveryPolicy.Completion,
                                  state: NWConnection.State?) -> Bool {
        result == .failed(.timedOut) && state == .waiting(.posix(.ENETDOWN))
    }

    /// The system's own report that an interface has no network, the only wait that may be deferred.
    static func isNetworkDown(_ state: NWConnection.State) -> Bool {
        state == .waiting(.posix(.ENETDOWN))
    }

    private func publishInitialAction(_ action: DNSPatchInitialDiscoveryPolicy.Action) {
        guard case .complete(let completion) = action else { return }
        if !initialSettled {
            let succeeded = deferredObservers.isEmpty ? "succeeded" : "succeeded-network-down"
            diagnostic(["wifiStage": stages[0], "cellularStage": stages[1], "phase": "settled",
                "reason": { if case .failed(let failure) = completion { return failure.rawValue }; return succeeded }()])
        }
        // Snapshot only the still-owned connection at the deadline. Transient waiting
        // during successful NAT64 synthesis must not trigger the QA comparison.
        let cellular = DNSPatchInitialDiscoveryPolicy.Interface.cellular.rawValue
        // A deferred settlement is not sampled: the comparison needs cellular to be the
        // internet check's interface, and a deferral only happens beside an admitted Wi-Fi.
        if let cellularTimeout, let connection = connections[cellular],
           Self.isCellularTimeout(completion, state: connection.state),
           let interface = connection.parameters.requiredInterface {
            cellularTimeout(interface, connection.currentPath)
        }
        initialSettled = true
        if case .failed = completion { stopMonitoring() }
        initialCompletion(completion)
    }

    private func noteStage(_ stage: String, key: Int) {
        guard !initialSettled, stages[key] != stage else { return }
        stages[key] = stage
        diagnostic(["wifiStage": stages[0], "cellularStage": stages[1], "phase": "evaluating"])
    }

    private func stopMonitoring() {
        stopped = true
        monitors.forEach { $0.cancel() }
        monitors.removeAll()
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        retireNativeCandidate()
        observations.removeAll()
        deferredObservers.removeAll()
    }
}
