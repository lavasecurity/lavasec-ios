import Foundation
import Network
import Security

/// One bounded, cancellable sample; scheduling and recovery belong to the provider.
/// TLS-authenticated public responses avoid treating local DNS or a portal response
/// as internet proof; either endpoint can establish evidence if the other is blocked. No redirects, cookies, identifiers, body download or cellular fallback.
/// All mutable state is confined to queue; cancellation is also enqueued there.
public final class InternetPathProbe: @unchecked Sendable {
    private let queue = DispatchQueue(label: "LavaSec.internet-path-probe", qos: .utility)
    private var connections: [NWConnection] = []
    private var completion: (@Sendable (Bool, NWPath?) -> Void)?
    private var deadline: DispatchWorkItem?

    /// Starts two HTTPS HEAD requests on exactly the selected physical interface.
    public convenience init(interface: NWInterface, completion: @escaping @Sendable (Bool) -> Void) {
        self.init(interface: interface, pathCompletion: { verified, _ in completion(verified) })
    }

    /// Supplies the winning connection's path for diagnostics only after validating its response.
    public init(interface: NWInterface, pathCompletion: @escaping @Sendable (Bool, NWPath?) -> Void) {
        queue.async { [self] in
            self.completion = pathCompletion
            let deadline = DispatchWorkItem { [weak self] in self?.finish(false) }
            self.deadline = deadline
            queue.asyncAfter(deadline: .now() + 6, execute: deadline)
            for host in ["example.com", "cloudflare.com"] {
                let tls = NWProtocolTLS.Options()
                sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
                sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
                let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
                parameters.requiredInterface = interface
                let connection = NWConnection(host: NWEndpoint.Host(host), port: 443, using: parameters)
                connections.append(connection)
                connection.stateUpdateHandler = { [weak self, weak connection] state in
                    guard let self, let connection, self.completion != nil else { return }
                    switch state {
                    case .ready:
                        // Disable the ready handler before send, so each endpoint contributes once.
                        connection.stateUpdateHandler = nil
                        let request = Data("HEAD / HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n\r\n".utf8)
                        connection.send(content: request, completion: .contentProcessed { [weak self, weak connection] error in
                            guard let self, let connection else { return }
                            if error != nil { self.finishEndpoint(connection, verified: false) }
                            else { self.receiveHeader(connection, prefix: Data()) }
                        })
                    case .failed, .cancelled: self.finishEndpoint(connection, verified: false)
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        }
    }

    /// Cancels this sample and completes it once as unverified.
    public func cancel() { queue.async { [self] in finish(false) } }

    private func receiveHeader(_ connection: NWConnection, prefix: Data) {
        guard completion != nil else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096 - prefix.count) { [weak self] data, _, ended, error in
            guard let self, completion != nil else { return }
            var header = prefix
            if let data { header.append(data) }
            if header.range(of: Data("\r\n\r\n".utf8)) != nil {
                finishEndpoint(connection, verified: Self.acceptsResponseHeader(header))
            } else if error != nil || ended || header.count >= 4096 {
                finishEndpoint(connection, verified: false)
            } else {
                receiveHeader(connection, prefix: header)
            }
        }
    }

    /// Only a complete HTTP response header delivered over validated TLS qualifies.
    static func acceptsResponseHeader(_ data: Data) -> Bool {
        guard data.count <= 4096, let text = String(data: data, encoding: .utf8),
              text.contains("\r\n\r\n"), let line = text.components(separatedBy: "\r\n").first else { return false }
        let fields = line.split(separator: " ")
        guard fields.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(fields[0]),
              fields[1].count == 3, let status = Int(fields[1]) else { return false }
        return (200..<400).contains(status)
    }

    private func finishEndpoint(_ connection: NWConnection, verified: Bool) {
        guard completion != nil, let index = connections.firstIndex(where: { $0 === connection }) else { return }
        connections.remove(at: index)
        connection.stateUpdateHandler = nil
        let path = verified ? connection.currentPath : nil
        connection.cancel()
        if verified { finish(true, path: path) }
        else if connections.isEmpty { finish(false) }
    }

    private func finish(_ verified: Bool, path: NWPath? = nil) {
        guard let completion else { return }
        self.completion = nil
        deadline?.cancel()
        deadline = nil
        for connection in connections {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        connections.removeAll()
        completion(verified, path)
    }
}
