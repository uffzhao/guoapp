//
//  CastSsdpResponder.swift
//  Runner
//
//  Loopback-only SSDP/HTTPU responder. Answers MediaRenderer M-SEARCH probes
//  with a unicast 200 OK advertising the HTTP description URL.
//
//  It binds explicitly to 127.0.0.1, so no datagram can arrive from the LAN
//  and no Multicast Networking entitlement is required.
//

import Foundation
import Network

public final class CastSsdpResponder {
    public enum Failure: Error { case bindFailed(String) }

    private let queue: DispatchQueue
    private let usn: () -> String
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    public var onReady: (() -> Void)?
    public var onStopped: (() -> Void)?
    public var onFailure: ((Error) -> Void)?

    public init(queue: DispatchQueue, usn: @escaping () -> String) {
        self.queue = queue
        self.usn = usn
    }

    /// Whether the UDP listener currently exists (must be read on `queue`).
    public var isBound: Bool { listener != nil }

    public func start() throws {
        guard listener == nil else { return }

        guard let loopback = IPv4Address("127.0.0.1") else {
            throw Failure.bindFailed("invalid loopback address")
        }
        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(
            host: .ipv4(loopback),
            port: NWEndpoint.Port(rawValue: CastURN.ssdpPort)!
        )
        parameters.allowLocalEndpointReuse = true

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw Failure.bindFailed("\(error)")
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onReady?()
            case .failed(let error):
                self.onFailure?(error)
                self.teardownListener()
            case .cancelled:
                self.teardownListener()
                self.onStopped?()
            default:
                break
            }
        }

        self.listener = listener
        listener.start(queue: queue)
    }

    public func stop() {
        listener?.cancel()
        connections.forEach { $0.cancel() }
        connections.removeAll()
    }

    private func teardownListener() {
        listener?.newConnectionHandler = nil
        listener = nil
    }

    private func accept(_ connection: NWConnection) {
        guard isLoopback(connection.endpoint) else {
            connection.cancel()
            return
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            if case .cancelled = state {
                if let index = self.connections.firstIndex(where: { $0 === connection }) {
                    self.connections.remove(at: index)
                }
            }
        }
        connection.start(queue: queue)
        connections.append(connection)
        readDatagram(connection)
    }

    private func readDatagram(_ connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection else { return }
            if let error = error {
                if case .posix(let code) = error, code == .ECANCELED { return }
                connection.cancel()
                return
            }
            guard let data = data,
                  let text = String(data: data, encoding: .utf8),
                  Self.isMSearch(text) else {
                connection.cancel()
                return
            }

            let headers = CastSsdp.headers(of: text)
            guard let st = headers["st"], CastSsdp.shouldRespond(searchTarget: st) else {
                connection.cancel()
                return
            }

            let reply = CastSsdp.reply(usn: self.usn(), date: self.dateFormatter.string(from: Date()))
            connection.send(content: Data(reply.utf8),
                            completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        if case .hostPort(let host, _) = endpoint {
            if case .ipv4(let address) = host {
                return address == IPv4Address("127.0.0.1")
            }
        }
        return false
    }

    private static func isMSearch(_ text: String) -> Bool {
        guard let firstLine = text.split(whereSeparator: { $0.isNewline }).first else {
            return false
        }
        return firstLine.uppercased().hasPrefix("M-SEARCH")
    }
}
