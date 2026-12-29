import Foundation
import Network
import UIKit

struct InProcessWDAError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Clean-room protocol backing the in-process WDA HTTP/1.1 server on 127.0.0.1:8100.
protocol InProcessAutomationDriverProtocol: AnyObject {
    var isReady: Bool { get }
    var isSessionInvalidated: Bool { get }
    var isAuthorized: Bool { get }
    var hasProbedAuthorization: Bool { get }
    var lastAuthError: String { get }
    var lastAuthErrorDomain: String { get }
    var lastAuthErrorCode: Int { get }
    var automationModeEnabled: Bool? { get }
    var automationModeRequiresAuth: Bool? { get }
    var currentPID: Int { get }
    var lastStatusDetail: String { get }
    var sessionUUID: String { get }
    func ensureSession() async throws
    func authorizeAutomationMode(timeout: TimeInterval) async throws -> String
    func verifyAuthorization() async throws -> String
    func windowSizePoints() -> (width: Double, height: Double)
    func screenshotBase64PNG() async throws -> String
    func tap(x: Double, y: Double, duration: Double) async throws
    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double) async throws
    func performW3CActions(_ actions: [[String: Any]]) async throws
    func pressButton(name: String) async throws
    func typeText(_ text: String, frequency: Int) async throws
    func launchApp(bundleID: String) async throws
    func activateApp(bundleID: String) async throws
    func pageSourceXML() async throws -> String
}

extension InProcessAutomationDriverProtocol {
    func authorizeAutomationMode() async throws -> String {
        try await authorizeAutomationMode(timeout: T3InProcessAutomationDriver.interactiveAuthTimeout)
    }
}

private actor InProcessHealCoordinator {
    private var inFlight: Task<(Int, [String: Any]), Never>?

    func run(_ operation: @escaping () async -> (Int, [String: Any])) async -> (Int, [String: Any]) {
        if let existing = inFlight {
            return await existing.value
        }
        let task = Task {
            await operation()
        }
        inFlight = task
        let result = await task.value
        inFlight = nil
        return result
    }
}

/// Lightweight HTTP/1.1 WDA-compatible server listening strictly on 127.0.0.1:8100.
/// `libt3bridge_core.a` attaches via L0 (`existing_wda`) with 0 ms latency and proxies
/// gateway HTTP requests straight to this server — zero Clash Mi, zero VPN, zero separate WDA app!
final class InProcessWDAServer {
    private let port: UInt16
    private let driver: InProcessAutomationDriverProtocol
    private let queue = DispatchQueue(label: "dev.t3bridge.inprocess-wda", qos: .userInitiated)
    private var listener: NWListener?
    private var activeSessionID = "t3-inproc-1"
    private let sessionLock = NSLock()
    private let healCoordinator = InProcessHealCoordinator()
    var onPrepareHeal: (@Sendable () async -> Void)?
    var onHealComplete: (@Sendable (Bool, String?) async -> Void)?

    init(port: UInt16 = BridgeDefaults.wdaPort, driver: InProcessAutomationDriverProtocol) {
        self.port = port
        self.driver = driver
    }

    var isListening: Bool {
        listener != nil
    }

    func start() throws {
        guard listener == nil else { return }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 10
        tcpOptions.keepaliveInterval = 5
        tcpOptions.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw InProcessWDAError(message: "Invalid port \(port)")
        }
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: nwPort)

        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.listener?.cancel()
                self?.listener = nil
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func currentSessionID() -> String {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return activeSessionID
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        readRequest(connection: connection, buffer: Data())
    }

    private func readRequest(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var next = buffer
            if let chunk { next.append(chunk) }

            if let headerRange = next.range(of: Data("\r\n\r\n".utf8)) {
                let headerText = String(decoding: next[..<headerRange.lowerBound], as: UTF8.self)
                let lines = headerText.components(separatedBy: "\r\n")
                let requestLine = lines.first ?? ""
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let idx = line.firstIndex(of: ":") {
                        let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }
                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                let bodyStart = headerRange.upperBound
                if next.count - bodyStart >= contentLength || isComplete {
                    let bodyEnd = min(bodyStart + contentLength, next.count)
                    let body = Data(next[bodyStart..<bodyEnd])
                    let remainder = bodyEnd < next.count ? Data(next[bodyEnd...]) : Data()
                    let parts = requestLine.split(separator: " ")
                    let method = parts.count > 0 ? String(parts[0]).uppercased() : "GET"
                    let rawTarget = parts.count > 1 ? String(parts[1]) : "/"
                    let targetComps = rawTarget.split(separator: "?", maxSplits: 1)
                    let path = targetComps.first.map(String.init) ?? rawTarget
                    let query = targetComps.count > 1 ? String(targetComps[1]) : ""
                    let connHeader = headers["connection"]?.lowercased() ?? ""
                    let keepAlive = !isComplete && connHeader.contains("keep-alive")

                    Task {
                        let (statusCode, jsonObject) = await self.route(method: method, path: path, query: query, body: body)
                        self.sendJSON(
                            connection: connection,
                            status: statusCode,
                            object: jsonObject,
                            keepAlive: keepAlive,
                            nextBuffer: remainder
                        )
                    }
                    return
                }
            }

            if isComplete || error != nil || next.count > 4 * 1024 * 1024 {
                connection.cancel()
                return
            }
            self.readRequest(connection: connection, buffer: next)
        }
    }

    private func sendJSON(
        connection: NWConnection,
        status: Int,
        object: [String: Any],
        keepAlive: Bool,
        nextBuffer: Data
    ) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 503: reason = "Service Unavailable"
        default: reason = "Internal Server Error"
        }
        let header = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(data.count)",
            "Connection: \(keepAlive ? "keep-alive" : "close")",
            "",
            ""
        ].joined(separator: "\r\n")
        var payload = Data(header.utf8)
        payload.append(data)
        connection.send(content: payload, completion: .contentProcessed { [weak self] sendError in
            if keepAlive && sendError == nil, let self {
                self.readRequest(connection: connection, buffer: nextBuffer)
            } else {
                connection.cancel()
            }
        })
    }

    private func ok(_ value: Any, sessionId: String? = nil) -> (Int, [String: Any]) {
        var obj: [String: Any] = ["value": value]
        if let sessionId {
            obj["sessionId"] = sessionId
        }
        return (200, obj)
    }

    private func fail(_ status: Int, error: String, message: String) -> (Int, [String: Any]) {
        return (status, [
            "sessionId": currentSessionID(),
            "value": [
                "error": error,
                "message": message
            ]
        ])
    }

    private func decodeJSON(_ data: Data) -> [String: Any] {
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private func isInteractiveQuery(_ query: String) -> Bool {
        guard !query.isEmpty else { return false }
        for item in query.split(separator: "&") {
            let kv = item.split(separator: "=", maxSplits: 1)
            if kv.count == 2 && kv[0].lowercased() == "interactive" {
                let v = kv[1].lowercased()
                if v == "1" || v == "true" || v == "yes" {
                    return true
                }
            }
        }
        return false
    }

    private func diagnosticFields() -> [String: Any] {
        var fields: [String: Any] = [
            "authError": driver.lastAuthError,
            "lastAuthError": driver.lastAuthError,
            "sessionInvalidated": driver.isSessionInvalidated,
            "pid": driver.currentPID,
            "sessionUUID": driver.sessionUUID,
            "detail": driver.lastStatusDetail
        ]
        if !driver.lastAuthErrorDomain.isEmpty {
            fields["lastAuthErrorDomain"] = driver.lastAuthErrorDomain
            fields["lastAuthErrorCode"] = driver.lastAuthErrorCode
        }
        if let enabled = driver.automationModeEnabled {
            fields["automationModeEnabled"] = enabled
        }
        if let reqAuth = driver.automationModeRequiresAuth {
            fields["automationModeRequiresAuth"] = reqAuth
        }
        return fields
    }

    private func route(method: String, path: String, query: String, body: Data) async -> (Int, [String: Any]) {
        // Strip optional /session/<id> prefix so both bare and session-scoped WDA routes work cleanly.
        let normalizedPath: String
        if path.hasPrefix("/session/") {
            let comps = path.split(separator: "/", omittingEmptySubsequences: true)
            if comps.count == 2 && method == "DELETE" {
                return ok(NSNull(), sessionId: currentSessionID())
            }
            if comps.count > 2 {
                normalizedPath = "/" + comps.dropFirst(2).joined(separator: "/")
            } else {
                normalizedPath = "/"
            }
        } else {
            normalizedPath = path
        }

        let sid = currentSessionID()
        let json = decodeJSON(body)

        do {
            switch (method, normalizedPath) {
            case ("GET", "/status"):
                let size = driver.windowSizePoints()
                let authorized = driver.isAuthorized
                let ready = driver.isReady && authorized
                let stateStr = ready ? "success" : (driver.isReady ? "unauthorized" : "not_ready")
                var statusPayload = diagnosticFields()
                statusPayload["ready"] = ready
                statusPayload["inProcess"] = true
                statusPayload["driverReady"] = driver.isReady
                statusPayload["authorized"] = authorized
                statusPayload["authProbed"] = driver.hasProbedAuthorization
                statusPayload["state"] = stateStr
                statusPayload["os"] = [
                    "name": "iOS",
                    "version": UIDevice.current.systemVersion
                ]
                statusPayload["device"] = UIDevice.current.model
                statusPayload["windowSize"] = ["width": size.width, "height": size.height]
                return ok(statusPayload, sessionId: sid)

            case ("POST", "/session"):
                try await driver.ensureSession()
                if !driver.hasProbedAuthorization || !driver.isAuthorized {
                    _ = try? await driver.verifyAuthorization()
                }
                let newID = "t3-\(Int(Date().timeIntervalSince1970))"
                sessionLock.lock()
                activeSessionID = newID
                sessionLock.unlock()
                return ok([
                    "sessionId": newID,
                    "capabilities": [
                        "platformName": "iOS",
                        "device": UIDevice.current.model,
                        "inProcess": true,
                        "authorized": driver.isAuthorized,
                        "authError": driver.lastAuthError,
                        "pid": driver.currentPID
                    ]
                ], sessionId: newID)

            case ("GET", "/window/size"):
                let size = driver.windowSizePoints()
                return ok(["width": size.width, "height": size.height], sessionId: sid)

            case ("GET", "/screenshot"):
                try await driver.ensureSession()
                let b64 = try await driver.screenshotBase64PNG()
                return ok(b64, sessionId: sid)

            case ("GET", "/source"):
                try await driver.ensureSession()
                let xml = try await driver.pageSourceXML()
                return ok(xml, sessionId: sid)

            case ("POST", "/actions"):
                try await driver.ensureSession()
                guard let actions = json["actions"] as? [[String: Any]] else {
                    return fail(400, error: "invalid argument", message: "Missing actions array")
                }
                try await driver.performW3CActions(actions)
                return ok(NSNull(), sessionId: sid)

            case ("POST", "/wda/tap/0"), ("POST", "/wda/tap"):
                try await driver.ensureSession()
                let x = (json["x"] as? NSNumber)?.doubleValue ?? 0
                let y = (json["y"] as? NSNumber)?.doubleValue ?? 0
                let dur = (json["duration"] as? NSNumber)?.doubleValue ?? 0.05
                try await driver.tap(x: x, y: y, duration: dur)
                return ok(NSNull(), sessionId: sid)

            case ("POST", "/wda/dragfromtoforduration"):
                try await driver.ensureSession()
                let fx = (json["fromX"] as? NSNumber)?.doubleValue ?? 0
                let fy = (json["fromY"] as? NSNumber)?.doubleValue ?? 0
                let tx = (json["toX"] as? NSNumber)?.doubleValue ?? 0
                let ty = (json["toY"] as? NSNumber)?.doubleValue ?? 0
                let dur = (json["duration"] as? NSNumber)?.doubleValue ?? 0.35
                try await driver.swipe(fromX: fx, fromY: fy, toX: tx, toY: ty, duration: dur)
                return ok(NSNull(), sessionId: sid)

            case ("POST", "/wda/homescreen"):
                try await driver.ensureSession()
                try await driver.pressButton(name: "home")
                return ok(NSNull(), sessionId: sid)

            case ("POST", "/wda/pressButton"):
                try await driver.ensureSession()
                let name = (json["name"] as? String) ?? "home"
                try await driver.pressButton(name: name)
                return ok(NSNull(), sessionId: sid)

            case ("POST", "/wda/keys"):
                try await driver.ensureSession()
                let text: String
                if let valueArray = json["value"] as? [String] {
                    text = valueArray.joined()
                } else if let str = json["value"] as? String {
                    text = str
                } else if let str = json["text"] as? String {
                    text = str
                } else {
                    return fail(400, error: "invalid argument", message: "Missing value/text")
                }
                let freq = (json["frequency"] as? NSNumber)?.intValue ?? 60
                try await driver.typeText(text, frequency: freq)
                return ok(NSNull(), sessionId: sid)

            case ("POST", "/wda/apps/launch"):
                try await driver.ensureSession()
                guard let bundleID = json["bundleId"] as? String, !bundleID.isEmpty else {
                    return fail(400, error: "invalid argument", message: "Missing bundleId")
                }
                try await driver.launchApp(bundleID: bundleID)
                return ok(NSNull(), sessionId: sid)

            case ("POST", "/wda/apps/activate"):
                try await driver.ensureSession()
                guard let bundleID = json["bundleId"] as? String, !bundleID.isEmpty else {
                    return fail(400, error: "invalid argument", message: "Missing bundleId")
                }
                try await driver.activateApp(bundleID: bundleID)
                return ok(NSNull(), sessionId: sid)

            case ("POST", "/wda/authorize"):
                try await driver.ensureSession()
                let result = try await driver.authorizeAutomationMode(timeout: T3InProcessAutomationDriver.interactiveAuthTimeout)
                var payload = diagnosticFields()
                payload["result"] = result
                payload["authorized"] = driver.isAuthorized
                return ok(payload, sessionId: sid)

            case ("POST", "/wda/heal"):
                let interactive = isInteractiveQuery(query)
                let authTimeout: TimeInterval = interactive ? T3InProcessAutomationDriver.interactiveAuthTimeout : 12.0
                return await healCoordinator.run { [weak self] in
                    guard let self else {
                        return (503, [
                            "healed": false,
                            "authorized": false,
                            "error": "WDA server deallocated"
                        ])
                    }
                    await self.onPrepareHeal?()

                    var healResult = self.driver.lastStatusDetail
                    var caughtError: Error?
                    do {
                        try await self.driver.ensureSession()
                        healResult = try await self.driver.authorizeAutomationMode(timeout: authTimeout)
                    } catch {
                        caughtError = error
                    }

                    let authorized = caughtError == nil && self.driver.isAuthorized
                    if authorized {
                        await self.onHealComplete?(true, nil)
                        var payload = self.diagnosticFields()
                        payload["healed"] = true
                        payload["authorized"] = true
                        payload["interactive"] = interactive
                        payload["result"] = healResult
                        var topLevel: [String: Any] = [
                            "sessionId": sid,
                            "healed": true,
                            "authorized": true,
                            "lastAuthError": self.driver.lastAuthError,
                            "value": payload
                        ]
                        if let enabled = self.driver.automationModeEnabled {
                            topLevel["automationModeEnabled"] = enabled
                        }
                        if let reqAuth = self.driver.automationModeRequiresAuth {
                            topLevel["automationModeRequiresAuth"] = reqAuth
                        }
                        return (200, topLevel)
                    }

                    let errMsg: String
                    if let nsErr = caughtError as NSError? {
                        errMsg = "\(nsErr.domain)(\(nsErr.code)): \(nsErr.localizedDescription)"
                    } else if !self.driver.lastAuthError.isEmpty {
                        errMsg = self.driver.lastAuthError
                    } else {
                        errMsg = "Automation authorization verification failed"
                    }

                    await self.onHealComplete?(false, errMsg)

                    var payload = self.diagnosticFields()
                    payload["healed"] = false
                    payload["authorized"] = false
                    payload["interactive"] = interactive
                    payload["error"] = errMsg
                    payload["result"] = healResult
                    if payload["authError"] as? String == "" {
                        payload["authError"] = errMsg
                    }
                    if payload["lastAuthError"] as? String == "" {
                        payload["lastAuthError"] = errMsg
                    }
                    if let nsErr = caughtError as NSError? {
                        payload["errorDomain"] = nsErr.domain
                        payload["errorCode"] = nsErr.code
                    }
                    var topLevel: [String: Any] = [
                        "sessionId": sid,
                        "healed": false,
                        "authorized": false,
                        "error": errMsg,
                        "lastAuthError": payload["lastAuthError"] as? String ?? errMsg,
                        "value": payload
                    ]
                    if let enabled = self.driver.automationModeEnabled {
                        topLevel["automationModeEnabled"] = enabled
                    }
                    if let reqAuth = self.driver.automationModeRequiresAuth {
                        topLevel["automationModeRequiresAuth"] = reqAuth
                    }
                    return (503, topLevel)
                }

            case ("GET", "/wda/locked"):
                return ok(false, sessionId: sid)

            default:
                return fail(404, error: "unknown command", message: "\(method) \(path)")
            }
        } catch {
            let nsErr = error as NSError
            if nsErr.domain == "XCTDaemonErrorDomain" && nsErr.code == 41 {
                return (403, [
                    "sessionId": currentSessionID(),
                    "value": [
                        "error": "unauthorized",
                        "domain": nsErr.domain,
                        "code": nsErr.code,
                        "message": nsErr.localizedDescription
                    ]
                ])
            }
            return fail(500, error: "unknown error", message: error.localizedDescription)
        }
    }
}
