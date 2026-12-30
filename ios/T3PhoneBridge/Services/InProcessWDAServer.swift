import Foundation
import Network
import UIKit
import notify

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
    func screenshotJPEG(maxDim: Int, quality: Double) async throws -> Data
    func tap(x: Double, y: Double, duration: Double, waitForIdle: Bool) async throws
    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double) async throws
    func performW3CActions(_ actions: [[String: Any]], waitForIdle: Bool) async throws
    func pressButton(name: String) async throws
    func typeText(_ text: String, frequency: Int) async throws
    func launchApp(bundleID: String) async throws
    func activateApp(bundleID: String) async throws
    func openURL(_ urlString: String, bundleID: String?) async throws
    func getClipboard() async throws -> String
    func setClipboard(_ text: String) async throws
    func pageSourceXML(maxDepth: Int, timeout: TimeInterval) async throws -> String
    func elementsJSON(maxDepth: Int, maxChildren: Int, maxNodes: Int, timeout: TimeInterval) async throws -> [String: Any]
}

extension InProcessAutomationDriverProtocol {
    func authorizeAutomationMode() async throws -> String {
        try await authorizeAutomationMode(timeout: T3InProcessAutomationDriver.interactiveAuthTimeout)
    }

    func pageSourceXML() async throws -> String {
        try await pageSourceXML(maxDepth: 12, timeout: 3.0)
    }

    func tap(x: Double, y: Double, duration: Double) async throws {
        try await tap(x: x, y: y, duration: duration, waitForIdle: false)
    }

    func performW3CActions(_ actions: [[String: Any]]) async throws {
        try await performW3CActions(actions, waitForIdle: false)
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

enum WDAActivity {
    /// The core's own periodic `/status` check.
    case heartbeat
    case requestBegan
    case requestFinished
}

private enum WDAResponse {
    case json(Int, [String: Any])
    case binary(Int, String, Data)
}

/// `observe` in `/wda/batch`: {"mode":..., "maxDim":..., "quality":...} or just the mode.
private struct BatchObserve {
    var mode = "none"
    var wantsJPEG = false
    var wantsElements = false
    var fallbackJPEGIfEmpty = false
    var maxDim = 480
    var quality = 0.55

    var wantsScreen: Bool { wantsJPEG || wantsElements }

    init(_ raw: Any?) {
        let options = raw as? [String: Any]
        mode = ((options?["mode"] as? String) ?? (raw as? String) ?? "none").lowercased()
        switch mode {
        case "auto", "both":
            wantsJPEG = true
            wantsElements = true
        case "vision", "jpeg", "jpg":
            wantsJPEG = true
            wantsElements = false
        case "elements":
            wantsElements = true
            wantsJPEG = false
            fallbackJPEGIfEmpty = true
        default:
            wantsJPEG = false
            wantsElements = false
        }
        if let value = (options?["maxDim"] as? NSNumber)?.intValue { maxDim = value }
        if let value = ((options?["quality"] as? NSNumber) ?? (options?["q"] as? NSNumber))?.doubleValue { quality = value }
    }
}

private struct CachedElementRef {
    let ref: String
    let label: String
    let x: Double
    let y: Double
}

/// Zero-private-framework real-time lock-state detector backed by SpringBoard's Darwin notification
/// (`com.apple.springboard.lockstate`). Returns `true` immediately on side-button/auto-lock even
/// during iOS's passcode grace period or on passcode-less devices where `isProtectedDataAvailable`
/// may remain `true`.
private enum DarwinLockStateDetector {
    private static let notificationName = "com.apple.springboard.lockstate"
    private static let lock = NSLock()
    private static var token: Int32 = -1 // NOTIFY_TOKEN_INVALID
    private static var registered = false

    /// Returns `true` when locked, `false` when unlocked, or `nil` if Darwin notify is unavailable.
    static func isLocked() -> Bool? {
        lock.lock()
        defer { lock.unlock() }

        if !registered || token == -1 {
            var newToken: Int32 = -1
            let status = notify_register_check(notificationName, &newToken)
            guard status == NOTIFY_STATUS_OK, newToken != -1 else {
                return nil
            }
            token = newToken
            registered = true
        }

        var state: UInt64 = 0
        var status = notify_get_state(token, &state)
        if status != NOTIFY_STATUS_OK {
            notify_cancel(token)
            token = -1
            registered = false
            var retryToken: Int32 = -1
            guard notify_register_check(notificationName, &retryToken) == NOTIFY_STATUS_OK, retryToken != -1 else {
                return nil
            }
            token = retryToken
            registered = true
            state = 0
            status = notify_get_state(token, &state)
            guard status == NOTIFY_STATUS_OK else {
                return nil
            }
        }
        return state != 0
    }
}

/// Lightweight HTTP/1.1 WDA-compatible server listening strictly on 127.0.0.1:8100.
/// `libt3bridge_core.a` attaches via L0 (`existing_wda`) with 0 ms latency and proxies
/// gateway HTTP requests straight to this server — zero Clash Mi, zero VPN, zero separate WDA app!
final class InProcessWDAServer {
    private let port: UInt16
    private let driver: InProcessAutomationDriverProtocol
    private let gate: AgentGate
    private let queue = DispatchQueue(label: "dev.t3bridge.inprocess-wda", qos: .userInteractive)
    private var listener: NWListener?
    /// Touched only on `queue`. Cancelling a listener leaves its accepted connections open.
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var activeSessionID = "t3-inproc-1"
    private let sessionLock = NSLock()
    private let elementsLock = NSLock()
    private var cachedRefMap: [String: CachedElementRef] = [:]
    private var cachedElementsList: [CachedElementRef] = []
    private let healCoordinator = InProcessHealCoordinator()
    var onPrepareHeal: (@Sendable () async -> Void)?
    var onHealComplete: (@Sendable (Bool, String?) async -> Void)?
    var onGetStealth: (@Sendable () async -> Bool)?
    var onSetStealth: (@Sendable (Bool) async -> Bool)?
    /// Provides passively cached device and cruise-control telemetry without blocking on main.
    var telemetryProvider: (@Sendable () -> [String: Any])?
    /// Called on arbitrary threads for every request, which is how the app learns that something
    /// happened without polling: the core checks `/status` every few seconds, and every agent action
    /// arrives here right after the gateway announced it.
    var onActivity: (@Sendable (WDAActivity) -> Void)?

    init(port: UInt16 = BridgeDefaults.wdaPort, driver: InProcessAutomationDriverProtocol, gate: AgentGate) {
        self.port = port
        self.driver = driver
        self.gate = gate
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
        // Off means off: a kept-alive connection must not reach the phone after the session.
        queue.async { [self] in
            connections.values.forEach { $0.cancel() }
            connections = [:]
        }
    }

    private func currentSessionID() -> String {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return activeSessionID
    }

    private func handleConnection(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed: self?.connections[id] = nil
            default: break
            }
        }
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
                let contentLength = max(0, Int(headers["content-length"] ?? "0") ?? 0)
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
                    let isHTTP10 = parts.count > 2 && parts[2].uppercased().hasPrefix("HTTP/1.0")
                    // HTTP/1.1 defaults to keep-alive unless "close" is explicitly requested.
                    let keepAlive = !isComplete && (isHTTP10 ? connHeader.contains("keep-alive") : !connHeader.contains("close"))

                    Task {
                        let isHeartbeat = method == "GET" && path == "/status"
                        if !isHeartbeat { self.onActivity?(.requestBegan) }
                        let response = await self.route(method: method, path: path, query: query, body: body)
                        self.onActivity?(isHeartbeat ? .heartbeat : .requestFinished)
                        self.sendResponse(
                            connection: connection,
                            response: response,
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

    private func sendResponse(
        connection: NWConnection,
        response: WDAResponse,
        keepAlive: Bool,
        nextBuffer: Data
    ) {
        let status: Int
        let contentType: String
        let data: Data
        switch response {
        case .json(let code, let object):
            status = code
            contentType = "application/json; charset=utf-8"
            data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        case .binary(let code, let mime, let bytes):
            status = code
            contentType = mime
            data = bytes
        }

        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 423: reason = "Locked"
        case 503: reason = "Service Unavailable"
        default: reason = "Internal Server Error"
        }
        let header = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: \(contentType)",
            "Content-Length: \(data.count)",
            "Connection: \(keepAlive ? "keep-alive" : "close")",
            "",
            ""
        ].joined(separator: "\r\n")
        var payload = Data(capacity: header.utf8.count + data.count)
        payload.append(contentsOf: header.utf8)
        payload.append(data)
        connection.send(content: payload, completion: .contentProcessed { [weak self] sendError in
            if keepAlive && sendError == nil, let self {
                self.readRequest(connection: connection, buffer: nextBuffer)
            } else {
                connection.cancel()
            }
        })
    }

    private func ok(_ value: Any, sessionId: String? = nil) -> WDAResponse {
        var obj: [String: Any] = ["value": value]
        if let sessionId {
            obj["sessionId"] = sessionId
        }
        return .json(200, obj)
    }

    private func fail(_ status: Int, error: String, message: String) -> WDAResponse {
        return .json(status, [
            "sessionId": currentSessionID(),
            "value": [
                "error": error,
                "message": message
            ]
        ])
    }

    private func held(_ hold: AgentHold) -> WDAResponse {
        .json(423, ["error": hold.code, "message": hold.message])
    }

    private static let observingPaths: Set<String> = ["/screenshot", "/screenshot.jpg", "/elements", "/source", "/observe", "/wda/pasteboard", "/wda/screen/stealth"]

    /// Requests that move something on screen or reveal what is on it. `/wda/batch` and
    /// `/wda/screen` decide for themselves.
    private static func needsControl(method: String, path: String) -> Bool {
        if method == "GET" { return observingPaths.contains(path) }
        guard method == "POST" else { return false }
        return path == "/actions"
            || ["/wda/tap", "/wda/drag", "/wda/keys", "/wda/homescreen", "/wda/pressButton", "/wda/apps/", "/wda/url", "/wda/scroll_to", "/wda/pasteboard", "/wda/screen/stealth"]
                .contains(where: path.hasPrefix)
    }

    private static let passiveBatchOps: Set<String> = ["wait", "wait_settled"]

    private static func batchOp(_ step: [String: Any]) -> String {
        ((step["op"] as? String) ?? (step["action"] as? String) ?? (step["type"] as? String) ?? "").lowercased()
    }

    private static func intOption(_ raw: Any?) -> Int? {
        guard let num = raw as? NSNumber,
              CFGetTypeID(num) != CFBooleanGetTypeID() else {
            return nil
        }
        return num.intValue
    }

    private static func boolOption(_ raw: Any?) -> Bool? {
        if let value = raw as? Bool {
            return value
        }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue
            }
            return num.intValue != 0
        }
        if let str = raw as? String {
            switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes": return true
            case "0", "false", "no": return false
            default: return nil
            }
        }
        return nil
    }

    private func decodeJSON(_ data: Data) -> [String: Any] {
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private func parseQuery(_ query: String) -> [String: String] {
        guard !query.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for item in query.split(separator: "&") {
            let kv = item.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                let k = String(kv[0]).lowercased()
                let v = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                out[k] = v
            } else if kv.count == 1 {
                out[String(kv[0]).lowercased()] = "1"
            }
        }
        return out
    }

    private func isTruthy(_ value: String?) -> Bool {
        guard let v = value?.lowercased() else { return false }
        return v == "1" || v == "true" || v == "yes"
    }

    private func updateElementCache(from payload: [String: Any]) {
        guard let rawElements = payload["elements"] as? [[String: Any]] else { return }
        var map: [String: CachedElementRef] = [:]
        var list: [CachedElementRef] = []
        list.reserveCapacity(rawElements.count)
        for item in rawElements {
            guard let ref = item["r"] as? String,
                  let center = item["c"] as? [NSNumber],
                  center.count >= 2 else {
                continue
            }
            let label = (item["l"] as? String) ?? ""
            let entry = CachedElementRef(
                ref: ref,
                label: label,
                x: center[0].doubleValue,
                y: center[1].doubleValue
            )
            map[ref] = entry
            list.append(entry)
        }
        elementsLock.lock()
        cachedRefMap = map
        cachedElementsList = list
        elementsLock.unlock()
    }

    private func lookupRef(_ ref: String) -> CachedElementRef? {
        elementsLock.lock()
        defer { elementsLock.unlock() }
        return cachedRefMap[ref]
    }

    private func lookupLabel(_ needle: String) -> CachedElementRef? {
        let lower = needle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        elementsLock.lock()
        let snapshot = cachedElementsList
        elementsLock.unlock()

        // Prefer exact case-insensitive match, then substring match.
        if let exact = snapshot.first(where: { $0.label.lowercased() == lower }) {
            return exact
        }
        return snapshot.first(where: { $0.label.lowercased().contains(lower) })
    }

    /// Settings nests its rows about 18 levels deep, and Calculator's keypad has over 50 siblings. Lower limits
    /// returned a screen with rows silently missing.
    private static let elementMaxDepth = 20
    private static let elementMaxChildren = 128

    private func fetchAndCacheElements(
        maxDepth: Int = elementMaxDepth,
        maxChildren: Int = elementMaxChildren,
        maxNodes: Int = 120,
        timeout: TimeInterval = 1.5,
        allowOCRFallback: Bool = true
    ) async throws -> [String: Any] {
        var payload = try await driver.elementsJSON(
            maxDepth: maxDepth,
            maxChildren: maxChildren,
            maxNodes: maxNodes,
            timeout: timeout
        )
        let axElems = (payload["elements"] as? [[String: Any]]) ?? []
        let axTimedOut = (payload["timedOut"] as? Bool) ?? false
        if !axElems.isEmpty {
            if !axTimedOut {
                updateElementCache(from: payload)
            }
            return payload
        }

        // When AX returns empty (e.g., AX server unavailable, WebKit/Safari, or canvas app),
        // fall back to on-device Vision OCR so compact refs, tap_label, and scroll_to stay usable.
        if allowOCRFallback && gate.snapshot.hold == nil {
            do {
                let ocrJPEG = try await driver.screenshotJPEG(maxDim: 960, quality: 0.65)
                try gate.check()
                let size = driver.windowSizePoints()
                let ocrElems = try await VisionOCRTree.buildElements(
                    from: ocrJPEG,
                    screenPoints: CGSize(width: size.width, height: size.height),
                    maxItems: maxNodes
                )
                try gate.check()
                if !ocrElems.isEmpty {
                    payload["elements"] = ocrElems
                    payload["source"] = "ocr"
                    if axTimedOut {
                        payload["axTimedOut"] = true
                    }
                    payload["timedOut"] = false
                    updateElementCache(from: payload)
                    return payload
                }
            } catch let hold as AgentHold {
                throw hold
            } catch {
                // Keep original AX payload/diagnostics if OCR capture or recognition fails.
            }
        }

        if !axTimedOut {
            updateElementCache(from: payload)
        }
        return payload
    }

    private func resolveCoordinates(
        step: [String: Any],
        op: String
    ) async throws -> (x: Double, y: Double, matchedRef: String?, matchedLabel: String?) {
        let refCandidate = (step["ref"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (step["r"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let ref = refCandidate {
            if let hit = lookupRef(ref) {
                return (hit.x, hit.y, hit.ref, hit.label)
            }
            do {
                _ = try await fetchAndCacheElements()
            } catch let hold as AgentHold {
                throw hold
            } catch {}
            try gate.check()
            if let hit = lookupRef(ref) {
                return (hit.x, hit.y, hit.ref, hit.label)
            }
            throw InProcessWDAError(message: "\(op): ref '\(ref)' not found")
        }
        let labelCandidate = (step["label"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (step["l"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let label = labelCandidate {
            if let hit = lookupLabel(label) {
                return (hit.x, hit.y, hit.ref, hit.label)
            }
            do {
                _ = try await fetchAndCacheElements()
            } catch let hold as AgentHold {
                throw hold
            } catch {}
            try gate.check()
            if let hit = lookupLabel(label) {
                return (hit.x, hit.y, hit.ref, hit.label)
            }
            throw InProcessWDAError(message: "\(op): label '\(label)' not found")
        }
        if let x = (step["x"] as? NSNumber)?.doubleValue,
           let y = (step["y"] as? NSNumber)?.doubleValue {
            return (x, y, nil, nil)
        }
        throw InProcessWDAError(message: "\(op): missing x/y, ref, or label")
    }

    private func scrollToLabel(
        label: String,
        direction: String,
        maxSwipes: Int,
        tap: Bool,
        settleMs: Int
    ) async throws -> [String: Any] {
        let clampedMaxSwipes = max(1, min(maxSwipes, 20))
        let clampedSettle = max(50, min(settleMs, 1500))
        let dir = direction.lowercased()

        let height = driver.windowSizePoints().height
        var unreadableScreens = 0
        var previousY: Double?
        for attempt in 0...clampedMaxSwipes {
            try gate.check()
            let payload = try await fetchAndCacheElements()
            try gate.check()
            let readable = (payload["timedOut"] as? Bool) != true
            unreadableScreens = readable ? 0 : unreadableScreens + 1
            // Swiping on without being able to read the list would report "not found" for a row we never looked for.
            if unreadableScreens >= 2 {
                throw InProcessWDAError(
                    message: "scroll_to: screen elements are not readable, stopped after \(attempt) swipes"
                )
            }
            let match = readable ? lookupLabel(label) : nil
            // A row peeking in at the bottom edge may sit under a tab bar or the home indicator. Scroll it clear
            // first, unless the list has already stopped moving.
            let stoppedMoving = match != nil && match?.y == previousY
            previousY = match?.y
            if var hit = match, hit.y < height * 0.9 || (stoppedMoving && hit.y < height) {
                if tap, attempt > 0 {
                    // iOS spends a touch on a gliding list on stopping it, so let it rest and read the row again.
                    await waitSettled(minMs: 0, maxMs: 1500)
                    try gate.check()
                    let settled = try await fetchAndCacheElements()
                    if (settled["timedOut"] as? Bool) != true, let moved = lookupLabel(label) { hit = moved }
                }
                if tap {
                    try await driver.tap(x: hit.x, y: hit.y, duration: 0.02, waitForIdle: false)
                }
                return [
                    "found": true,
                    "swipes": attempt,
                    "ref": hit.ref,
                    "label": hit.label,
                    "c": [Int(hit.x.rounded()), Int(hit.y.rounded())],
                    "tapped": tap
                ]
            }
            if attempt == clampedMaxSwipes { break }
            let size = driver.windowSizePoints()
            let w = size.width
            let h = size.height
            let fx: Double
            let fy: Double
            let tx: Double
            let ty: Double
            switch dir {
            case "up":
                fx = 0.5 * w; fy = 0.28 * h; tx = 0.5 * w; ty = 0.72 * h
            case "right":
                fx = 0.80 * w; fy = 0.5 * h; tx = 0.20 * w; ty = 0.5 * h
            case "left":
                fx = 0.20 * w; fy = 0.5 * h; tx = 0.80 * w; ty = 0.5 * h
            default:
                fx = 0.5 * w; fy = 0.72 * h; tx = 0.5 * w; ty = 0.28 * h
            }
            try await driver.swipe(fromX: fx, fromY: fy, toX: tx, toY: ty, duration: 0.22)
            try? await Task.sleep(nanoseconds: UInt64(clampedSettle) * 1_000_000)
            try gate.check()
        }
        return ["found": false, "swipes": clampedMaxSwipes, "tapped": false]
    }

    private func waitSettled(minMs: Int, maxMs: Int) async {
        let clampedMin = max(0, min(minMs, 3000))
        let clampedMax = max(clampedMin, min(maxMs, 5000))
        let start = CFAbsoluteTimeGetCurrent()
        if clampedMin > 0 {
            try? await Task.sleep(nanoseconds: UInt64(clampedMin) * 1_000_000)
        }
        var prevSample: Data?
        while Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0) < clampedMax {
            if gate.snapshot.hold != nil { break }
            guard let sample = try? await driver.screenshotJPEG(maxDim: 120, quality: 0.30) else {
                break
            }
            if gate.snapshot.hold != nil { break }
            if let prev = prevSample {
                if Self.framesRoughlyEqual(prev, sample) {
                    return
                }
            }
            prevSample = sample
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            let remainMs = clampedMax - elapsedMs
            if remainMs <= 0 { break }
            try? await Task.sleep(nanoseconds: UInt64(min(100, remainMs)) * 1_000_000)
        }
    }

    static func framesRoughlyEqual(_ a: Data, _ b: Data) -> Bool {
        if a == b { return true }
        let maxLen = max(a.count, b.count)
        guard maxLen > 0 else { return true }
        let lenDiff = Double(abs(a.count - b.count)) / Double(maxLen)
        if lenDiff > 0.015 { return false }
        // Sample 64 evenly spaced bytes across the payload body.
        let minLen = min(a.count, b.count)
        guard minLen > 64 else { return a == b }
        var diffs = 0
        let stride = max(1, (minLen - 32) / 64)
        var i = 32
        var checks = 0
        while i < minLen && checks < 64 {
            if a[i] != b[i] { diffs += 1 }
            i += stride
            checks += 1
        }
        return diffs <= 2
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

    private func route(method: String, path: String, query: String, body: Data) async -> WDAResponse {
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
        let qParams = parseQuery(query)

        // Answer before any driver work. The driver checks again around each event and capture.
        if Self.needsControl(method: method, path: normalizedPath), let hold = gate.snapshot.hold {
            return held(hold)
        }

        do {
            switch (method, normalizedPath) {
            case ("GET", "/status"):
                let size = driver.windowSizePoints()
                let authorized = driver.isAuthorized
                let ready = driver.isReady && authorized
                let gateState = gate.snapshot
                let springboardLocked = DarwinLockStateDetector.isLocked()
                let effectiveLocked = gateState.isLocked || (springboardLocked == true)
                let holdState = effectiveLocked ? "locked" : gateState.hold?.state
                // `ready` keeps describing the driver, so a pause never looks like something to heal.
                let stateStr = holdState
                    ?? (ready ? "success" : (driver.isReady ? "unauthorized" : "not_ready"))
                var statusPayload = diagnosticFields()
                if let telemetry = telemetryProvider?() {
                    for (key, value) in telemetry {
                        statusPayload[key] = value
                    }
                }
                statusPayload["ready"] = ready
                statusPayload["inProcess"] = true
                statusPayload["driverReady"] = driver.isReady
                statusPayload["authorized"] = authorized
                statusPayload["authProbed"] = driver.hasProbedAuthorization
                statusPayload["state"] = stateStr
                statusPayload["paused"] = gateState.isPaused
                statusPayload["locked"] = effectiveLocked
                if let springboardLocked {
                    statusPayload["springboardLocked"] = springboardLocked
                }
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

            case ("GET", "/screenshot.jpg"):
                try await driver.ensureSession()
                let maxDim = Int(qParams["maxdim"] ?? "") ?? 480
                let quality = Double(qParams["q"] ?? qParams["quality"] ?? "") ?? 0.55
                let jpegData = try await driver.screenshotJPEG(maxDim: maxDim, quality: quality)
                return .binary(200, "image/jpeg", jpegData)

            case ("GET", "/screenshot"):
                try await driver.ensureSession()
                let fmt = (qParams["format"] ?? "png").lowercased()
                if fmt == "jpeg" || fmt == "jpg" {
                    let maxDim = Int(qParams["maxdim"] ?? "") ?? 480
                    let quality = Double(qParams["q"] ?? qParams["quality"] ?? "") ?? 0.55
                    let jpegData = try await driver.screenshotJPEG(maxDim: maxDim, quality: quality)
                    return ok(jpegData.base64EncodedString(), sessionId: sid)
                }
                let b64 = try await driver.screenshotBase64PNG()
                return ok(b64, sessionId: sid)

            case ("GET", "/observe"):
                let obsStart = CFAbsoluteTimeGetCurrent()
                try await driver.ensureSession()
                let mode = (qParams["mode"] ?? "both").lowercased()
                let wantsJPEG: Bool
                let wantsElements: Bool
                let fallbackJPEGIfEmpty: Bool
                switch mode {
                case "vision", "jpeg", "jpg":
                    wantsJPEG = true
                    wantsElements = false
                    fallbackJPEGIfEmpty = false
                case "elements":
                    wantsJPEG = false
                    wantsElements = true
                    fallbackJPEGIfEmpty = true
                case "auto", "both":
                    wantsJPEG = true
                    wantsElements = true
                    fallbackJPEGIfEmpty = false
                default:
                    wantsJPEG = true
                    wantsElements = true
                    fallbackJPEGIfEmpty = false
                }
                let maxDim = Int(qParams["maxdim"] ?? "") ?? 480
                let quality = Double(qParams["q"] ?? qParams["quality"] ?? "") ?? 0.55
                let maxDepth = Int(qParams["maxdepth"] ?? "") ?? Self.elementMaxDepth
                let maxChildren = Int(qParams["maxchildren"] ?? "") ?? Self.elementMaxChildren
                let maxNodes = Int(qParams["maxnodes"] ?? "") ?? 120
                let timeout = Double(qParams["timeout"] ?? "") ?? 1.5

                var elements: [[String: Any]] = []
                var timedOut = false
                var elemSource: String?
                var axError: String?
                var stalledAt: String?
                var jpegData: Data?

                do {
                    if wantsJPEG && wantsElements {
                        async let elemTask = fetchAndCacheElements(
                            maxDepth: maxDepth,
                            maxChildren: maxChildren,
                            maxNodes: maxNodes,
                            timeout: timeout
                        )
                        async let jpegTask = driver.screenshotJPEG(maxDim: maxDim, quality: quality)
                        let elemPayload = try await elemTask
                        jpegData = try await jpegTask
                        elements = (elemPayload["elements"] as? [[String: Any]]) ?? []
                        timedOut = (elemPayload["timedOut"] as? Bool) ?? false
                        elemSource = elemPayload["source"] as? String
                        axError = elemPayload["axError"] as? String
                        stalledAt = elemPayload["stalledAt"] as? String
                    } else if wantsJPEG {
                        jpegData = try await driver.screenshotJPEG(maxDim: maxDim, quality: quality)
                    } else if wantsElements {
                        let elemPayload = try await fetchAndCacheElements(
                            maxDepth: maxDepth,
                            maxChildren: maxChildren,
                            maxNodes: maxNodes,
                            timeout: timeout
                        )
                        elements = (elemPayload["elements"] as? [[String: Any]]) ?? []
                        timedOut = (elemPayload["timedOut"] as? Bool) ?? false
                        elemSource = elemPayload["source"] as? String
                        axError = elemPayload["axError"] as? String
                        stalledAt = elemPayload["stalledAt"] as? String
                        if fallbackJPEGIfEmpty && (elements.isEmpty || elemSource == "ocr") && gate.snapshot.hold == nil {
                            jpegData = try await driver.screenshotJPEG(maxDim: maxDim, quality: quality)
                        }
                    }
                } catch {
                    if let hold = (error as? AgentHold) ?? gate.snapshot.hold {
                        return held(hold)
                    }
                    throw error
                }

                if let hold = gate.snapshot.hold {
                    return held(hold)
                }

                let size = driver.windowSizePoints()
                var payload: [String: Any] = [
                    "pts": [Int(size.width.rounded()), Int(size.height.rounded())],
                    "elements": elements,
                    "timedOut": timedOut,
                    "elapsedMs": Int(((CFAbsoluteTimeGetCurrent() - obsStart) * 1000.0).rounded())
                ]
                if let elemSource {
                    payload["source"] = elemSource
                }
                if let axError {
                    payload["axError"] = axError
                }
                if let stalledAt {
                    payload["stalledAt"] = stalledAt
                }
                if let jpegData {
                    payload["jpeg_b64"] = jpegData.base64EncodedString()
                }
                return .json(200, payload)

            case ("GET", "/elements"), ("GET", "/wda/screen"):
                let gateState = gate.snapshot
                if let hold = gateState.hold {
                    // Only `/wda/screen` gets here while held: its size stays readable, its content does not.
                    let size = driver.windowSizePoints()
                    return .json(200, [
                        "pts": [Int(size.width.rounded()), Int(size.height.rounded())],
                        "elements": [],
                        "timedOut": false,
                        "paused": gateState.isPaused,
                        "locked": gateState.isLocked,
                        "state": hold.state
                    ])
                }
                try await driver.ensureSession()
                let maxDepth = Int(qParams["maxdepth"] ?? "") ?? Self.elementMaxDepth
                let maxChildren = Int(qParams["maxchildren"] ?? "") ?? Self.elementMaxChildren
                let maxNodes = Int(qParams["maxnodes"] ?? "") ?? 120
                let timeout = Double(qParams["timeout"] ?? "") ?? 1.5
                let payload = try await fetchAndCacheElements(
                    maxDepth: maxDepth,
                    maxChildren: maxChildren,
                    maxNodes: maxNodes,
                    timeout: timeout
                )
                return .json(200, payload)

            case ("GET", "/source"):
                try await driver.ensureSession()
                let maxDepth = max(1, min(Int(qParams["maxdepth"] ?? "") ?? 12, 24))
                let timeoutSec: TimeInterval
                if let timeoutMs = Double(qParams["timeoutms"] ?? "") {
                    timeoutSec = max(0.25, min(timeoutMs / 1000.0, 10.0))
                } else if let legacyTimeout = Double(qParams["timeout"] ?? "") {
                    timeoutSec = max(0.25, min(legacyTimeout, 10.0))
                } else {
                    timeoutSec = 3.0
                }
                if (qParams["format"] ?? "").lowercased() == "json" {
                    let maxChildren = Int(qParams["maxchildren"] ?? "") ?? Self.elementMaxChildren
                    let maxNodes = Int(qParams["maxnodes"] ?? "") ?? 120
                    let jsonTimeout = (qParams["timeoutms"] != nil || qParams["timeout"] != nil) ? timeoutSec : 1.5
                    let payload = try await fetchAndCacheElements(
                        maxDepth: maxDepth,
                        maxChildren: maxChildren,
                        maxNodes: maxNodes,
                        timeout: jsonTimeout
                    )
                    return .json(200, payload)
                }
                let mode = (qParams["mode"] ?? "auto").lowercased()
                let buildOCRXML: () async throws -> String = {
                    let jpegData = try await self.driver.screenshotJPEG(maxDim: 1280, quality: 0.72)
                    try self.gate.check()
                    let size = self.driver.windowSizePoints()
                    let xml = try await VisionOCRTree.buildXML(
                        from: jpegData,
                        screenPoints: CGSize(width: size.width, height: size.height)
                    )
                    try self.gate.check()
                    return xml
                }
                if mode == "ocr" {
                    let ocrXML = try await buildOCRXML()
                    return ok(ocrXML, sessionId: sid)
                }
                do {
                    let xml = try await driver.pageSourceXML(maxDepth: maxDepth, timeout: timeoutSec)
                    return ok(xml, sessionId: sid)
                } catch let hold as AgentHold {
                    throw hold
                } catch {
                    let nsErr = error as NSError
                    if mode == "xml" || (nsErr.domain == "XCTDaemonErrorDomain" && nsErr.code == 41) {
                        throw error
                    }
                    // WebKit/Safari accessibility snapshot timed out or failed: fall back to on-device Vision OCR.
                    let ocrXML = try await buildOCRXML()
                    return ok(ocrXML, sessionId: sid)
                }

            case ("POST", "/actions"):
                try await driver.ensureSession()
                guard let actions = json["actions"] as? [[String: Any]] else {
                    return fail(400, error: "invalid argument", message: "Missing actions array")
                }
                let waitForIdle = Self.boolOption(json["waitForIdle"]) ?? false
                try await driver.performW3CActions(actions, waitForIdle: waitForIdle)
                return ok(NSNull(), sessionId: sid)

            case ("POST", "/wda/tap/0"), ("POST", "/wda/tap"):
                try await driver.ensureSession()
                let dur = (json["duration"] as? NSNumber)?.doubleValue ?? 0.02
                let waitForIdle = Self.boolOption(json["waitForIdle"]) ?? false
                let pt = try await resolveCoordinates(step: json, op: "tap")
                try await driver.tap(x: pt.x, y: pt.y, duration: dur, waitForIdle: waitForIdle)
                return ok(NSNull(), sessionId: sid)

            case ("POST", "/wda/dragfromtoforduration"):
                try await driver.ensureSession()
                let fx = (json["fromX"] as? NSNumber)?.doubleValue ?? 0
                let fy = (json["fromY"] as? NSNumber)?.doubleValue ?? 0
                let tx = (json["toX"] as? NSNumber)?.doubleValue ?? 0
                let ty = (json["toY"] as? NSNumber)?.doubleValue ?? 0
                let dur = (json["duration"] as? NSNumber)?.doubleValue ?? 0.22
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
                let freq = (json["frequency"] as? NSNumber)?.intValue ?? 120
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

            case ("POST", "/wda/url"):
                try await driver.ensureSession()
                guard let urlStr = json["url"] as? String, !urlStr.isEmpty else {
                    return fail(400, error: "invalid argument", message: "Missing url")
                }
                let bundleID = (json["bundleId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                try await driver.openURL(urlStr, bundleID: bundleID)
                return ok(NSNull(), sessionId: sid)

            case ("POST", "/wda/scroll_to"):
                try await driver.ensureSession()
                guard let label = ((json["label"] as? String) ?? (json["l"] as? String)), !label.isEmpty else {
                    return fail(400, error: "invalid argument", message: "Missing label")
                }
                let direction = (json["direction"] as? String) ?? "down"
                let maxSwipes = Self.intOption(json["maxSwipes"]) ?? 8
                let tap = (json["tap"] as? Bool) ?? false
                let settleMs = Self.intOption(json["settleMs"]) ?? 180
                let result = try await scrollToLabel(
                    label: label,
                    direction: direction,
                    maxSwipes: maxSwipes,
                    tap: tap,
                    settleMs: settleMs
                )
                return ok(result, sessionId: sid)

            case ("GET", "/wda/screen/stealth"):
                let enabled = await onGetStealth?() ?? false
                return ok(["stealth": enabled], sessionId: sid)

            case ("POST", "/wda/screen/stealth"):
                let enabled: Bool
                if let raw = json["enabled"] {
                    guard let num = raw as? NSNumber,
                          CFGetTypeID(num) == CFBooleanGetTypeID() else {
                        return fail(400, error: "invalid argument", message: "enabled must be a boolean")
                    }
                    enabled = num.boolValue
                } else {
                    enabled = true
                }
                let actual = await onSetStealth?(enabled) ?? false
                return ok(["stealth": actual], sessionId: sid)

            case ("GET", "/wda/pasteboard"):
                let text = try await driver.getClipboard()
                return ok(["text": text], sessionId: sid)

            case ("POST", "/wda/pasteboard"):
                guard let text = (json["text"] as? String) ?? (json["content"] as? String) else {
                    return fail(400, error: "invalid argument", message: "Missing text/content")
                }
                try await driver.setClipboard(text)
                return ok(NSNull(), sessionId: sid)

            case ("POST", "/wda/batch"):
                let steps = (json["steps"] as? [[String: Any]]) ?? []
                let observe = BatchObserve(json["observe"])
                if let hold = gate.snapshot.hold,
                   observe.wantsScreen || steps.contains(where: { !Self.passiveBatchOps.contains(Self.batchOp($0)) }) {
                    return held(hold)
                }
                try await driver.ensureSession()
                return await handleBatch(json: json, steps: steps, observe: observe)

            case ("POST", "/wda/authorize"):
                try await driver.ensureSession()
                let result = try await driver.authorizeAutomationMode(timeout: T3InProcessAutomationDriver.interactiveAuthTimeout)
                var payload = diagnosticFields()
                payload["result"] = result
                payload["authorized"] = driver.isAuthorized
                return ok(payload, sessionId: sid)

            case ("POST", "/wda/heal"):
                let interactive = isTruthy(qParams["interactive"])
                let authTimeout: TimeInterval = interactive ? T3InProcessAutomationDriver.interactiveAuthTimeout : 12.0
                let (code, obj) = await healCoordinator.run { [weak self] in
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
                return .json(code, obj)

            case ("GET", "/wda/locked"):
                let gateState = gate.snapshot
                let springboardLocked = DarwinLockStateDetector.isLocked()
                let protectedDataLocked: Bool
                if springboardLocked == nil && !gateState.isLocked {
                    protectedDataLocked = await MainActor.run { !UIApplication.shared.isProtectedDataAvailable }
                } else {
                    protectedDataLocked = false
                }
                let isLocked = gateState.isLocked || (springboardLocked == true) || protectedDataLocked
                let lockSource: String
                if gateState.isLocked && springboardLocked == true {
                    lockSource = "gate+springboard"
                } else if springboardLocked == true {
                    lockSource = "springboard_lockstate"
                } else if gateState.isLocked {
                    lockSource = "gate"
                } else if protectedDataLocked {
                    lockSource = "protected_data"
                } else if springboardLocked == false {
                    lockSource = "springboard_lockstate"
                } else {
                    lockSource = "gate"
                }
                var payload: [String: Any] = [
                    "sessionId": sid,
                    "value": isLocked,
                    "locked": isLocked,
                    "paused": gateState.isPaused,
                    "state": isLocked ? "locked" : (gateState.hold?.state ?? "success"),
                    "source": lockSource
                ]
                if let springboardLocked {
                    payload["springboardLocked"] = springboardLocked
                }
                return .json(200, payload)

            default:
                return fail(404, error: "unknown command", message: "\(method) \(path)")
            }
        } catch let hold as AgentHold {
            return held(hold)
        } catch {
            let nsErr = error as NSError
            if nsErr.domain == "XCTDaemonErrorDomain" && nsErr.code == 41 {
                return .json(403, [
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

    private func handleBatch(json: [String: Any], steps: [[String: Any]], observe: BatchObserve) async -> WDAResponse {
        let batchStart = CFAbsoluteTimeGetCurrent()
        let continueOnError = (json["continueOnError"] as? Bool) ?? false

        var results: [[String: Any]] = []
        results.reserveCapacity(steps.count)
        var allOK = true
        var scrollResult: [String: Any]?
        var clipboardText: String?
        var stealthState: Bool?

        for (idx, step) in steps.enumerated() {
            let stepStart = CFAbsoluteTimeGetCurrent()
            let op = Self.batchOp(step)
            var stepEntry: [String: Any] = ["i": idx, "op": op]

            let stepWaitForIdle = Self.boolOption(step["waitForIdle"]) ?? Self.boolOption(json["waitForIdle"]) ?? false
            do {
                switch op {
                case "tap":
                    let dur = (step["duration"] as? NSNumber)?.doubleValue ?? 0.02
                    let pt = try await resolveCoordinates(step: step, op: op)
                    try await driver.tap(x: pt.x, y: pt.y, duration: dur, waitForIdle: stepWaitForIdle)
                    stepEntry["ok"] = true

                case "tap_ref":
                    let dur = (step["duration"] as? NSNumber)?.doubleValue ?? 0.02
                    guard let ref = (step["ref"] as? String) ?? (step["r"] as? String), !ref.isEmpty else {
                        throw InProcessWDAError(message: "tap_ref: missing ref")
                    }
                    var resolved = step
                    resolved["ref"] = ref
                    let pt = try await resolveCoordinates(step: resolved, op: op)
                    try await driver.tap(x: pt.x, y: pt.y, duration: dur, waitForIdle: stepWaitForIdle)
                    stepEntry["ok"] = true
                    stepEntry["ref"] = ref
                    stepEntry["c"] = [Int(pt.x.rounded()), Int(pt.y.rounded())]

                case "tap_label":
                    let dur = (step["duration"] as? NSNumber)?.doubleValue ?? 0.02
                    guard let label = (step["label"] as? String) ?? (step["l"] as? String), !label.isEmpty else {
                        throw InProcessWDAError(message: "tap_label: missing label")
                    }
                    var resolved = step
                    resolved["label"] = label
                    let pt = try await resolveCoordinates(step: resolved, op: op)
                    try await driver.tap(x: pt.x, y: pt.y, duration: dur, waitForIdle: stepWaitForIdle)
                    stepEntry["ok"] = true
                    if let ref = pt.matchedRef { stepEntry["ref"] = ref }
                    if let lbl = pt.matchedLabel { stepEntry["label"] = lbl }
                    stepEntry["c"] = [Int(pt.x.rounded()), Int(pt.y.rounded())]

                case "tap_and_type":
                    let pt = try await resolveCoordinates(step: step, op: op)
                    let text: String
                    if let arr = step["value"] as? [String] {
                        text = arr.joined()
                    } else if let s = step["text"] as? String {
                        text = s
                    } else if let arr = step["text"] as? [String] {
                        text = arr.joined()
                    } else if let s = step["value"] as? String {
                        text = s
                    } else {
                        throw InProcessWDAError(message: "tap_and_type: missing text/value")
                    }
                    try await driver.tap(x: pt.x, y: pt.y, duration: 0.02, waitForIdle: stepWaitForIdle)
                    let delayMs = max(0, min((step["delayMs"] as? NSNumber)?.intValue ?? 80, 2000))
                    if delayMs > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                    }
                    try gate.check()
                    let submit = (step["submit"] as? Bool) ?? false
                    let finalText = (submit && !text.hasSuffix("\n")) ? (text + "\n") : text
                    let freq = (step["frequency"] as? NSNumber)?.intValue ?? 120
                    try await driver.typeText(finalText, frequency: freq)
                    stepEntry["ok"] = true
                    if let ref = pt.matchedRef { stepEntry["ref"] = ref }
                    if let lbl = pt.matchedLabel { stepEntry["label"] = lbl }
                    stepEntry["c"] = [Int(pt.x.rounded()), Int(pt.y.rounded())]

                case "double_tap":
                    let pt = try await resolveCoordinates(step: step, op: op)
                    try await driver.tap(x: pt.x, y: pt.y, duration: 0.02, waitForIdle: false)
                    try? await Task.sleep(nanoseconds: 45_000_000)
                    try await driver.tap(x: pt.x, y: pt.y, duration: 0.02, waitForIdle: stepWaitForIdle)
                    stepEntry["ok"] = true

                case "long_press":
                    let dur = (step["duration"] as? NSNumber)?.doubleValue ?? 0.65
                    let pt = try await resolveCoordinates(step: step, op: op)
                    try await driver.tap(x: pt.x, y: pt.y, duration: max(0.3, dur), waitForIdle: stepWaitForIdle)
                    stepEntry["ok"] = true

                case "swipe":
                    let fx = (step["fromX"] as? NSNumber)?.doubleValue ?? 0
                    let fy = (step["fromY"] as? NSNumber)?.doubleValue ?? 0
                    let tx = (step["toX"] as? NSNumber)?.doubleValue ?? 0
                    let ty = (step["toY"] as? NSNumber)?.doubleValue ?? 0
                    let dur = (step["duration"] as? NSNumber)?.doubleValue ?? 0.22
                    try await driver.swipe(fromX: fx, fromY: fy, toX: tx, toY: ty, duration: dur)
                    stepEntry["ok"] = true

                case "keys":
                    let text: String
                    if let arr = step["value"] as? [String] {
                        text = arr.joined()
                    } else if let s = step["text"] as? String {
                        text = s
                    } else if let s = step["value"] as? String {
                        text = s
                    } else {
                        throw InProcessWDAError(message: "keys: missing text/value")
                    }
                    let submit = (step["submit"] as? Bool) ?? false
                    let finalText = (submit && !text.hasSuffix("\n")) ? (text + "\n") : text
                    let freq = (step["frequency"] as? NSNumber)?.intValue ?? 120
                    try await driver.typeText(finalText, frequency: freq)
                    stepEntry["ok"] = true

                case "button":
                    let name = (step["button"] as? String) ?? (step["name"] as? String) ?? "home"
                    try await driver.pressButton(name: name)
                    stepEntry["ok"] = true

                case "launch":
                    guard let bundleID = step["bundleId"] as? String, !bundleID.isEmpty else {
                        throw InProcessWDAError(message: "launch: missing bundleId")
                    }
                    try await driver.launchApp(bundleID: bundleID)
                    stepEntry["ok"] = true

                case "activate":
                    guard let bundleID = step["bundleId"] as? String, !bundleID.isEmpty else {
                        throw InProcessWDAError(message: "activate: missing bundleId")
                    }
                    try await driver.activateApp(bundleID: bundleID)
                    stepEntry["ok"] = true

                case "open_url":
                    guard let urlStr = step["url"] as? String, !urlStr.isEmpty else {
                        throw InProcessWDAError(message: "open_url: missing url")
                    }
                    let bundleID = (step["bundleId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    try await driver.openURL(urlStr, bundleID: bundleID)
                    stepEntry["ok"] = true

                case "scroll_to":
                    guard let label = ((step["label"] as? String) ?? (step["l"] as? String)), !label.isEmpty else {
                        throw InProcessWDAError(message: "scroll_to: missing label")
                    }
                    let direction = (step["direction"] as? String) ?? "down"
                    let maxSwipes = Self.intOption(step["maxSwipes"]) ?? 8
                    let tap = (step["tap"] as? Bool) ?? false
                    let settleMs = Self.intOption(step["settleMs"]) ?? 180
                    let res = try await scrollToLabel(
                        label: label,
                        direction: direction,
                        maxSwipes: maxSwipes,
                        tap: tap,
                        settleMs: settleMs
                    )
                    stepEntry["found"] = res["found"]
                    stepEntry["swipes"] = res["swipes"]
                    stepEntry["tapped"] = res["tapped"]
                    if let ref = res["ref"] { stepEntry["ref"] = ref }
                    if let lbl = res["label"] { stepEntry["label"] = lbl }
                    if let c = res["c"] { stepEntry["c"] = c }
                    stepEntry["ok"] = true
                    scrollResult = res

                case "set_clipboard":
                    guard let text = (step["text"] as? String) ?? (step["content"] as? String) else {
                        throw InProcessWDAError(message: "set_clipboard: missing text/content")
                    }
                    try await driver.setClipboard(text)
                    stepEntry["ok"] = true

                case "get_clipboard":
                    let text = try await driver.getClipboard()
                    stepEntry["ok"] = true
                    stepEntry["text"] = text
                    clipboardText = text

                case "stealth":
                    let enabled: Bool
                    if let raw = step["enabled"] {
                        guard let num = raw as? NSNumber,
                              CFGetTypeID(num) == CFBooleanGetTypeID() else {
                            throw InProcessWDAError(message: "stealth requires boolean 'enabled'")
                        }
                        enabled = num.boolValue
                    } else {
                        enabled = true
                    }
                    let actual = await onSetStealth?(enabled) ?? false
                    stepEntry["ok"] = true
                    stepEntry["stealth"] = actual
                    stealthState = actual

                case "wait":
                    let ms = max(0, min((step["ms"] as? NSNumber)?.intValue ?? 100, 10_000))
                    if ms > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                    }
                    stepEntry["ok"] = true

                case "wait_settled":
                    let minMs = (step["minMs"] as? NSNumber)?.intValue ?? 100
                    let maxMs = (step["maxMs"] as? NSNumber)?.intValue ?? 800
                    await waitSettled(minMs: minMs, maxMs: maxMs)
                    stepEntry["ok"] = true

                default:
                    throw InProcessWDAError(message: "Unsupported batch op '\(op)'")
                }
            } catch let hold as AgentHold {
                // Taken over mid-batch: `continueOnError` must not talk past the person.
                stepEntry["ok"] = false
                stepEntry["error"] = hold.code
                results.append(stepEntry)
                return .json(423, ["error": hold.code, "message": hold.message, "results": results])
            } catch {
                allOK = false
                stepEntry["ok"] = false
                stepEntry["error"] = error.localizedDescription
            }

            stepEntry["ms"] = Int(((CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0).rounded())
            results.append(stepEntry)
            if !allOK && !continueOnError {
                break
            }
        }

        if allOK && observe.wantsScreen {
            if let settleMs = Self.intOption(json["settleMs"]), settleMs > 0 {
                let ms = min(settleMs, 10_000)
                try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                if let hold = gate.snapshot.hold {
                    return .json(423, ["error": hold.code, "message": hold.message, "results": results])
                }
            } else if let wsDict = json["waitSettled"] as? [String: Any] {
                let minMs = Self.intOption(wsDict["minMs"]) ?? 80
                let maxMs = Self.intOption(wsDict["maxMs"]) ?? 600
                await waitSettled(minMs: minMs, maxMs: maxMs)
                if let hold = gate.snapshot.hold {
                    return .json(423, ["error": hold.code, "message": hold.message, "results": results])
                }
            } else if (json["waitSettled"] as? Bool) == true {
                await waitSettled(minMs: 80, maxMs: 600)
                if let hold = gate.snapshot.hold {
                    return .json(423, ["error": hold.code, "message": hold.message, "results": results])
                }
            }
        }

        let size = driver.windowSizePoints()
        var response: [String: Any] = [
            "ok": allOK,
            "results": results,
            "pts": [Int(size.width.rounded()), Int(size.height.rounded())]
        ]
        if let scrollResult {
            response["scroll"] = scrollResult
        }
        if let clipboardText {
            response["clipboard"] = clipboardText
        }
        if let stealthState {
            response["stealth"] = stealthState
        }

        if observe.wantsJPEG && observe.wantsElements {
            async let jpegTask = driver.screenshotJPEG(maxDim: observe.maxDim, quality: observe.quality)
            async let elemTask = fetchAndCacheElements()
            do {
                let jpegData = try await jpegTask
                response["jpeg_b64"] = jpegData.base64EncodedString()
            } catch {
                if let hold = (error as? AgentHold) ?? gate.snapshot.hold {
                    return .json(423, ["error": hold.code, "message": hold.message, "results": results])
                }
            }
            do {
                let elemPayload = try await elemTask
                response["elements"] = elemPayload["elements"] ?? []
                response["timedOut"] = elemPayload["timedOut"] ?? false
                if let source = elemPayload["source"] as? String {
                    response["source"] = source
                }
                if let axError = elemPayload["axError"] as? String {
                    response["axError"] = axError
                }
                if let stalledAt = elemPayload["stalledAt"] as? String {
                    response["stalledAt"] = stalledAt
                }
            } catch {
                if let hold = (error as? AgentHold) ?? gate.snapshot.hold {
                    return .json(423, ["error": hold.code, "message": hold.message, "results": results])
                }
                response["elements"] = []
                response["timedOut"] = true
            }
        } else {
            if observe.wantsJPEG {
                do {
                    let jpegData = try await driver.screenshotJPEG(maxDim: observe.maxDim, quality: observe.quality)
                    response["jpeg_b64"] = jpegData.base64EncodedString()
                } catch {
                    if let hold = (error as? AgentHold) ?? gate.snapshot.hold {
                        return .json(423, ["error": hold.code, "message": hold.message, "results": results])
                    }
                }
            }
            if observe.wantsElements {
                let elems: [[String: Any]]
                var elemSource: String?
                do {
                    let elemPayload = try await fetchAndCacheElements()
                    elems = (elemPayload["elements"] as? [[String: Any]]) ?? []
                    elemSource = elemPayload["source"] as? String
                    response["elements"] = elems
                    response["timedOut"] = elemPayload["timedOut"] ?? false
                    if let elemSource {
                        response["source"] = elemSource
                    }
                    if let axError = elemPayload["axError"] as? String {
                        response["axError"] = axError
                    }
                    if let stalledAt = elemPayload["stalledAt"] as? String {
                        response["stalledAt"] = stalledAt
                    }
                } catch {
                    if let hold = (error as? AgentHold) ?? gate.snapshot.hold {
                        return .json(423, ["error": hold.code, "message": hold.message, "results": results])
                    }
                    elems = []
                    response["elements"] = []
                    response["timedOut"] = true
                }
                if observe.fallbackJPEGIfEmpty && (elems.isEmpty || elemSource == "ocr") && gate.snapshot.hold == nil {
                    do {
                        let jpegData = try await driver.screenshotJPEG(maxDim: observe.maxDim, quality: observe.quality)
                        response["jpeg_b64"] = jpegData.base64EncodedString()
                    } catch {
                        if let hold = (error as? AgentHold) ?? gate.snapshot.hold {
                            return .json(423, ["error": hold.code, "message": hold.message, "results": results])
                        }
                    }
                }
            }
        }

        if observe.wantsScreen, let hold = gate.snapshot.hold {
            // Taken over while looking: the steps count, what was seen does not leave the phone.
            return .json(423, ["error": hold.code, "message": hold.message, "results": results])
        }

        response["elapsedMs"] = Int(((CFAbsoluteTimeGetCurrent() - batchStart) * 1000.0).rounded())
        return .json(200, response)
    }
}
