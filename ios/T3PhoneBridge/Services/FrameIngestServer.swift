import Foundation
import Network

/// Lightweight local HTTP/1.1 ingest on 127.0.0.1:18101 for ReplayKit Broadcast Upload Extension.
/// Zero App Groups required. Used only in stub mode when libt3bridge_core.a is not linked
/// (when linked, libt3bridge_core.a binds 127.0.0.1:18101 directly).
final class FrameIngestServer {
    struct FrameEvent {
        let data: Data
        let width: UInt32
        let height: UInt32
        let tsMs: UInt64
        let seq: UInt64
    }

    var onFrame: ((FrameEvent) -> Void)?
    var onBroadcastStopped: (() -> Void)?

    private let queue = DispatchQueue(label: "dev.t3bridge.frame-ingest", qos: .userInitiated)
    private var listener: NWListener?

    func start(port: UInt16 = BridgeDefaults.ingestPort) throws {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true

        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, accumulated: Data())
    }

    private func receiveHTTPRequest(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let chunk {
                buffer.append(chunk)
            }

            if let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buffer[..<headerRange.lowerBound]
                let headerText = String(decoding: headerData, as: UTF8.self)
                let lines = headerText.components(separatedBy: "\r\n")
                let requestLine = lines.first ?? ""
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[key] = value
                    }
                }
                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                let bodyStart = headerRange.upperBound
                let availableBody = buffer.count - bodyStart

                if availableBody >= contentLength || isComplete {
                    let bodyEnd = min(bodyStart + contentLength, buffer.count)
                    let body = buffer[bodyStart..<bodyEnd]
                    self.dispatch(requestLine: requestLine, headers: headers, body: Data(body))
                    let respText = [
                        "HTTP/1.1 204 No Content",
                        "Connection: close",
                        "Content-Length: 0",
                        "X-Bridge-Connected: 1",
                        "X-Bridge-Target-FPS: 15",
                        "X-Bridge-Max-Dim: 960",
                        "X-Bridge-Quality: 0.65",
                        "",
                        ""
                    ].joined(separator: "\r\n")
                    connection.send(content: Data(respText.utf8), completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                    return
                }
            }

            if isComplete || error != nil || buffer.count > 4 * 1024 * 1024 {
                connection.cancel()
                return
            }
            self.receiveHTTPRequest(on: connection, accumulated: buffer)
        }
    }

    private func dispatch(requestLine: String, headers: [String: String], body: Data) {
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = parts[0]
        let path = parts[1]

        if method == "POST" && path == "/broadcast/stopped" {
            onBroadcastStopped?()
            return
        }
        if method == "POST" && path == "/frame" && !body.isEmpty {
            let width = UInt32(headers["x-frame-width"] ?? "0") ?? 0
            let height = UInt32(headers["x-frame-height"] ?? "0") ?? 0
            let tsMs = UInt64(headers["x-frame-ts-ms"] ?? "0") ?? UInt64(Date().timeIntervalSince1970 * 1000)
            let seq = UInt64(headers["x-frame-seq"] ?? "0") ?? 0
            onFrame?(FrameEvent(data: body, width: width, height: height, tsMs: tsMs, seq: seq))
        }
    }
}
