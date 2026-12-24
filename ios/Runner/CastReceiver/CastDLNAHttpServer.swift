//
//  CastDLNAHttpServer.swift
//  Runner
//
//  Minimal loopback HTTP/1.1 server for the virtual TV: serves the device
//  descriptor / SCPD documents and receives AVTransport + RenderingControl
//  SOAP control calls. Implemented on Network.framework with no third-party
//  dependency. Binding to 127.0.0.1 keeps every request on-device.
//

import Foundation
import Network

public struct CastHTTPRequest {
    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data

    public func header(_ name: String) -> String? {
        let target = name.lowercased()
        for (key, value) in headers where key.lowercased() == target { return value }
        return nil
    }
}

public struct CastHTTPResponse {
    public let status: Int
    public let reason: String
    public let contentType: String
    public let body: Data

    public init(status: Int = 200,
                reason: String = "OK",
                contentType: String = "text/xml; charset=utf-8",
                body: Data = Data()) {
        self.status = status
        self.reason = reason
        self.contentType = contentType
        self.body = body
    }

    public static func xml(_ text: String, status: Int = 200, reason: String = "OK") -> CastHTTPResponse {
        CastHTTPResponse(status: status, reason: reason,
                         contentType: "text/xml; charset=utf-8",
                         body: Data(text.utf8))
    }
}

public final class CastDLNAHttpServer {
    public enum Failure: Error { case bindFailed(String) }

    public typealias Handler = (CastHTTPRequest) -> CastHTTPResponse

    private let queue: DispatchQueue
    private let handler: Handler
    private var listener: NWListener?
    private var clients: Set<HTTPClient> = []

    public var onReady: (() -> Void)?
    public var onStopped: (() -> Void)?
    public var onFailure: ((Error) -> Void)?

    public init(queue: DispatchQueue, handler: @escaping Handler) {
        self.queue = queue
        self.handler = handler
    }

    /// Whether the TCP listener currently exists (must be read on `queue`).
    public var isBound: Bool { listener != nil }

    public func start() throws {
        guard listener == nil else { return }

        guard let loopback = IPv4Address("127.0.0.1") else {
            throw Failure.bindFailed("invalid loopback address")
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(
            host: .ipv4(loopback),
            port: NWEndpoint.Port(rawValue: CastURN.httpPort)!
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
        clients.forEach { $0.cancel() }
        clients.removeAll()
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
        let client = HTTPClient(connection: connection, queue: queue, handler: handler)
        client.onFinish = { [weak self, weak client] in
            guard let self, let client else { return }
            self.clients.remove(client)
        }
        clients.insert(client)
        client.start()
    }

    private func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        if case .hostPort(let host, _) = endpoint {
            if case .ipv4(let address) = host {
                return address == IPv4Address("127.0.0.1")
            }
        }
        return false
    }
}

private final class HTTPClient: Hashable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let handler: CastDLNAHttpServer.Handler
    private var buffer = Data()
    private var finished = false

    var onFinish: (() -> Void)?

    private static let maxHeaderBytes = 64 * 1024
    private static let maxBodyBytes = 16 * 1024 * 1024

    init(connection: NWConnection,
         queue: DispatchQueue,
         handler: @escaping CastDLNAHttpServer.Handler) {
        self.connection = connection
        self.queue = queue
        self.handler = handler
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { self?.finish() }
        }
        connection.start(queue: queue)
        read()
    }

    func cancel() {
        connection.cancel()
    }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data = data, !data.isEmpty { self.buffer.append(data) }

            if let request = self.parseBufferedRequest() {
                self.respondAndClose(request)
                return
            }
            if let error = error {
                if case .posix(let code) = error, code == .ECANCELED { return }
                self.finish()
                return
            }
            if isComplete {
                self.finish()
                return
            }
            if self.buffer.range(of: Data("\r\n\r\n".utf8)) == nil,
               self.buffer.count > Self.maxHeaderBytes {
                self.respondAndClose(nil, status: 431, reason: "Request Header Fields Too Large")
                return
            }
            if self.buffer.count > Self.maxBodyBytes {
                self.respondAndClose(nil, status: 413, reason: "Payload Too Large")
                return
            }
            self.read()
        }
    }

    /// Returns a parsed request only when both headers and the full body are present.
    private func parseBufferedRequest() -> CastHTTPRequest? {
        guard let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > Self.maxHeaderBytes { return nil }
            return nil
        }
        let headerData = buffer.subdata(in: 0..<headerRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        var lines = headerText.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard requestLine.count >= 2 else { return nil }
        let method = requestLine[0]
        let target = requestLine[1]
        let path = target.split(separator: "?", maxSplits: 1).map(String.init).first ?? target

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        let bodyStart = headerRange.upperBound
        let rawBody = buffer.subdata(in: bodyStart..<buffer.count)

        // HTTP/1.1 allows either `Content-Length` or `Transfer-Encoding: chunked`.
        // dart:io sends SOAP bodies chunked when the caller leaves contentLength
        // unset, so both framings must be understood.
        let transferEncoding = headers.first { $0.key.lowercased() == "transfer-encoding" }?
            .value.lowercased() ?? ""
        if transferEncoding.contains("chunked") {
            guard let decoded = HTTPClient.dechunk(rawBody) else { return nil }
            return CastHTTPRequest(method: method, path: path, headers: headers, body: decoded)
        }

        let contentLength = headers.first { $0.key.lowercased() == "content-length" }
            .flatMap { Int($0.value.trimmingCharacters(in: .whitespaces)) } ?? 0
        guard rawBody.count >= contentLength else { return nil }

        return CastHTTPRequest(method: method, path: path, headers: headers,
                               body: Data(rawBody.prefix(contentLength)))
    }

    /// Decodes an HTTP/1.1 chunked request body. Returns nil while the framing
    /// is incomplete (caller keeps reading) or if a chunk line is malformed.
    /// Chunk extensions (`;name=value`) and trailing headers are tolerated.
    static func dechunk(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        var output = Data()
        var cursor = 0
        let count = bytes.count

        while true {
            guard let lineEnd = findCRLF(bytes, from: cursor) else { return nil }
            guard let size = chunkSize(bytes[cursor..<lineEnd]) else { return nil }
            let chunkStart = lineEnd + 2

            if size == 0 {
                // Last chunk: optional trailers followed by a blank line.
                guard findCRLF(bytes, from: chunkStart) != nil else { return nil }
                return output
            }

            guard chunkStart + size + 2 <= count else { return nil }
            guard bytes[chunkStart + size] == 0x0d, bytes[chunkStart + size + 1] == 0x0a else {
                return nil
            }
            output.append(contentsOf: bytes[chunkStart..<(chunkStart + size)])
            cursor = chunkStart + size + 2
        }
    }

    private static func findCRLF(_ bytes: [UInt8], from start: Int) -> Int? {
        var index = max(0, start)
        while index + 1 < bytes.count {
            if bytes[index] == 0x0d && bytes[index + 1] == 0x0a { return index }
            index += 1
        }
        return nil
    }

    private static func chunkSize(_ line: ArraySlice<UInt8>) -> Int? {
        var end = line.endIndex
        if let semicolon = line.firstIndex(of: 0x3b) { end = semicolon }
        let text = String(decoding: line[line.startIndex..<end], as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        return Int(text, radix: 16)
    }

    private func respondAndClose(_ request: CastHTTPRequest?, status: Int? = nil, reason: String? = nil) {
        let response: CastHTTPResponse
        if let request {
            response = handler(request)
        } else {
            response = CastHTTPResponse(status: status ?? 400,
                                        reason: reason ?? "Bad Request",
                                        contentType: "text/plain; charset=utf-8",
                                        body: Data("bad request".utf8))
        }
        let serialized = Self.serialize(response)
        connection.send(content: serialized, completion: .contentProcessed { [weak self] _ in
            self?.finish()
        })
    }

    private static func serialize(_ response: CastHTTPResponse) -> Data {
        var head = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
        head += "Content-Type: \(response.contentType)\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Connection: close\r\n"
        head += "SERVER: duanju/1.0 UPnP/1.1 VirtualTV/1.0\r\n"
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(response.body)
        return data
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        connection.cancel()
        let callback = onFinish
        onFinish = nil
        callback?()
    }

    static func == (lhs: HTTPClient, rhs: HTTPClient) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}
