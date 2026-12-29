import CoreGraphics
import Foundation
import UIKit

/// Swift wrapper around `T3InProcessAutomation` (clean-room `XCTRunnerDaemonSession` -> `testmanagerd`).
final class T3InProcessAutomationDriver: InProcessAutomationDriverProtocol {
    static let interactiveAuthTimeout: TimeInterval = 65.0

    /// Every synthesized event and every look at the screen passes through here last, so a pause also
    /// stops a multi-step request that was already running when the person took over.
    private let gate: AgentGate

    private let authQueue = DispatchQueue(label: "dev.t3bridge.driver.auth", qos: .userInitiated)

    init(gate: AgentGate) {
        self.gate = gate
    }

    var isReady: Bool {
        T3InProcessAutomation.isSessionOpen()
    }

    var isSessionInvalidated: Bool {
        T3InProcessAutomation.isSessionInvalidated()
    }

    var isAuthorized: Bool {
        T3InProcessAutomation.isAuthorized()
    }

    var hasProbedAuthorization: Bool {
        T3InProcessAutomation.hasProbedAuthorization()
    }

    var lastAuthError: String {
        T3InProcessAutomation.lastAuthError()
    }

    var lastAuthErrorDomain: String {
        T3InProcessAutomation.lastAuthErrorDomain()
    }

    var lastAuthErrorCode: Int {
        Int(T3InProcessAutomation.lastAuthErrorCode())
    }

    var automationModeEnabled: Bool? {
        T3InProcessAutomation.automationModeEnabled()?.boolValue
    }

    var automationModeRequiresAuth: Bool? {
        T3InProcessAutomation.automationModeRequiresAuthentication()?.boolValue
    }

    var currentPID: Int {
        Int(T3InProcessAutomation.currentPID())
    }

    var lastStatusDetail: String {
        T3InProcessAutomation.lastStatusDetail()
    }

    var sessionUUID: String {
        T3InProcessAutomation.sessionIdentifier()
    }

    private func enableAutomationModeAsync(timeout: TimeInterval) async throws {
        let clampedTimeout = max(1.0, timeout)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var resumed = false

            let finish: (Error?) -> Void = { error in
                lock.lock()
                let shouldResume = !resumed
                resumed = true
                lock.unlock()
                guard shouldResume else { return }
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }

            // Offload blocking ObjC enableAutomationMode onto a dedicated background DispatchQueue
            // so Swift's cooperative thread pool is never blocked during a 60s Face ID prompt.
            authQueue.async {
                T3InProcessAutomation.enableAutomationModeAsync { error in
                    finish(error)
                }
            }

            authQueue.asyncAfter(deadline: .now() + clampedTimeout) {
                let timeoutErr = NSError(
                    domain: "dev.t3bridge.inprocess",
                    code: -74,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Timed out waiting for enableAutomationMode after \(Int(clampedTimeout))s"
                    ]
                )
                finish(timeoutErr)
            }
        }
    }

    func authorizeAutomationMode(timeout: TimeInterval) async throws -> String {
        try await ensureSession()
        try await enableAutomationModeAsync(timeout: timeout)
        return try await verifyAuthorization()
    }

    func verifyAuthorization() async throws -> String {
        T3InProcessAutomation.resetAuthorizationState()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            T3InProcessAutomation.probeAuthorization(withTimeout: 3.0) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
        return T3InProcessAutomation.lastStatusDetail()
    }

    func ensureSession() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            T3InProcessAutomation.ensureSession(withTimeout: 4.0) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func windowSizePoints() -> (width: Double, height: Double) {
        // Zero main-thread wait: read passively cached screen metrics directly.
        let size = T3InProcessAutomation.cachedScreenSizePoints()
        return (Double(size.width), Double(size.height))
    }

    /// Checks again once the capture is done: one that straddles the moment of a pause may already
    /// show what the person paused to keep private.
    private func observe<T>(_ read: () async throws -> T) async throws -> T {
        try gate.check()
        let result = try await read()
        try gate.check()
        return result
    }

    func screenshotBase64PNG() async throws -> String {
        try await observe { try await capturePNG() }.base64EncodedString()
    }

    private func capturePNG() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            T3InProcessAutomation.captureScreenshotPNG(.null) { data, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: InProcessWDAError(message: "Empty screenshot"))
                }
            }
        }
    }

    func screenshotJPEG(maxDim: Int, quality: Double) async throws -> Data {
        try await observe { try await captureJPEG(maxDim: maxDim, quality: quality) }
    }

    private func captureJPEG(maxDim: Int, quality: Double) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            T3InProcessAutomation.captureScreenshotJPEG(withMaxDim: maxDim, quality: CGFloat(quality)) { data, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: InProcessWDAError(message: "Empty JPEG screenshot"))
                }
            }
        }
    }

    func elementsJSON(maxDepth: Int, maxChildren: Int, maxNodes: Int, timeout: TimeInterval) async throws -> [String: Any] {
        try await observe {
            try await readElements(maxDepth: maxDepth, maxChildren: maxChildren, maxNodes: maxNodes, timeout: timeout)
        }
    }

    private func readElements(maxDepth: Int, maxChildren: Int, maxNodes: Int, timeout: TimeInterval) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            T3InProcessAutomation.fetchElements(
                withTimeout: timeout,
                maxDepth: maxDepth,
                maxChildren: maxChildren,
                maxNodes: maxNodes
            ) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let result {
                    continuation.resume(returning: result)
                } else {
                    let size = self.windowSizePoints()
                    continuation.resume(returning: [
                        "pts": [Int(size.width.rounded()), Int(size.height.rounded())],
                        "elements": [],
                        "timedOut": true
                    ])
                }
            }
        }
    }

    /// Waits for UI quiescence by polling low-resolution frames until two consecutive samples match.
    /// Bounded and interruptible by `gate` so it never hangs indefinitely or leaks post-pause frames.
    private func waitForUIIdle(minMs: Int = 60, maxMs: Int = 5000) async {
        let clampedMin = max(0, min(minMs, 3000))
        let clampedMax = max(clampedMin, min(maxMs, 5000))
        let start = CFAbsoluteTimeGetCurrent()
        if clampedMin > 0 {
            try? await Task.sleep(nanoseconds: UInt64(clampedMin) * 1_000_000)
        }
        var previous: Data?
        while Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0) < clampedMax {
            if gate.snapshot.hold != nil { break }
            guard let sample = try? await captureJPEG(maxDim: 120, quality: 0.30) else {
                break
            }
            if gate.snapshot.hold != nil { break }
            if let prev = previous, InProcessWDAServer.framesRoughlyEqual(prev, sample) {
                return
            }
            previous = sample
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            let remainingMs = clampedMax - elapsedMs
            if remainingMs <= 0 { break }
            try? await Task.sleep(nanoseconds: UInt64(min(100, remainingMs)) * 1_000_000)
        }
    }

    func tap(x: Double, y: Double, duration: Double, waitForIdle: Bool) async throws {
        try gate.check()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // Uses testmanagerd implicitConfirmationInterval=0.0 in T3InProcessAutomation so taps
            // never pay the 5.0-5.9s AX quiescence confirmation stall unless waitForIdle is requested.
            T3InProcessAutomation.synthesizeTap(at: CGPoint(x: x, y: y), duration: duration) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
        if waitForIdle {
            await waitForUIIdle()
        }
    }

    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double) async throws {
        try gate.check()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            T3InProcessAutomation.synthesizeSwipe(
                from: CGPoint(x: fromX, y: fromY),
                to: CGPoint(x: toX, y: toY),
                duration: duration
            ) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func performW3CActions(_ actions: [[String: Any]], waitForIdle: Bool) async throws {
        // Minimal W3C pointer action compiler: down -> optional moves -> up.
        for source in actions {
            let type = (source["type"] as? String) ?? "pointer"
            guard type == "pointer",
                  let steps = source["actions"] as? [[String: Any]] else {
                continue
            }

            var currentPoint = CGPoint.zero
            var startPoint: CGPoint?
            var endPoint: CGPoint?
            var totalDurationMs: Double = 0
            var isDown = false

            for step in steps {
                let kind = (step["type"] as? String) ?? ""
                let durMs = (step["duration"] as? NSNumber)?.doubleValue ?? 0
                if let x = (step["x"] as? NSNumber)?.doubleValue,
                   let y = (step["y"] as? NSNumber)?.doubleValue {
                    currentPoint = CGPoint(x: x, y: y)
                }

                switch kind {
                case "pointerMove":
                    if isDown {
                        endPoint = currentPoint
                        totalDurationMs += durMs
                    } else {
                        startPoint = currentPoint
                    }
                case "pointerDown":
                    isDown = true
                    if startPoint == nil { startPoint = currentPoint }
                case "pause":
                    if isDown { totalDurationMs += durMs }
                case "pointerUp":
                    if let s = startPoint {
                        let e = endPoint ?? s
                        let dist = hypot(e.x - s.x, e.y - s.y)
                        let sec = max(0.025, totalDurationMs / 1000.0)
                        if dist > 4.0 {
                            try await swipe(fromX: s.x, fromY: s.y, toX: e.x, toY: e.y, duration: max(0.05, sec))
                            if waitForIdle {
                                await waitForUIIdle()
                            }
                        } else {
                            try await tap(x: s.x, y: s.y, duration: sec, waitForIdle: waitForIdle)
                        }
                    }
                    isDown = false
                    startPoint = nil
                    endPoint = nil
                    totalDurationMs = 0
                default:
                    break
                }
            }
        }
    }

    func pressButton(name: String) async throws {
        try gate.check()
        let lower = name.lowercased()
        let page: UInt = 0x0C
        let usage: UInt
        switch lower {
        case "home": usage = 0x40
        case "volumeup", "volume_up": usage = 0xE9
        case "volumedown", "volume_down": usage = 0xEA
        case "lock", "power": usage = 0x30
        default:
            throw InProcessWDAError(message: "Unsupported button: \(name)")
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            T3InProcessAutomation.performDeviceButtonPage(page, usage: usage, duration: 0.05) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    /// testmanagerd cannot be interrupted mid-string, so long text goes out in one-second pieces.
    func typeText(_ text: String, frequency: Int) async throws {
        var rest = Substring(text)
        repeat {
            try gate.check()
            let piece = rest.prefix(max(20, frequency))
            rest = rest.dropFirst(piece.count)
            try await sendText(String(piece), frequency: frequency)
        } while !rest.isEmpty
    }

    private func sendText(_ text: String, frequency: Int) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            T3InProcessAutomation.sendText(text, maximumFrequency: UInt(max(1, frequency))) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func launchApp(bundleID: String) async throws {
        try gate.check()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            T3InProcessAutomation.launchApp(withBundleID: bundleID) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func activateApp(bundleID: String) async throws {
        try gate.check()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            T3InProcessAutomation.activateApp(withBundleID: bundleID) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    /// Normal opens answer in well under a second. testmanagerd can also accept the request and never
    /// reply, which used to hold the HTTP request open until the tunnel gave up 20s later.
    private static let openURLTimeout: TimeInterval = 3.0

    func openURL(_ urlString: String, bundleID: String?) async throws {
        try gate.check()
        guard let url = URL(string: urlString), let scheme = url.scheme, !scheme.isEmpty else {
            throw InProcessWDAError(message: "Invalid URL: \(urlString)")
        }
        let targetBundle = (bundleID?.isEmpty == false) ? bundleID : nil
        let answered = try await openURLViaDaemon(url, bundleID: targetBundle)
        if answered { return }

        // The person may have paused or locked the phone while we waited.
        try gate.check()
        // Launching still works when URL opens hang, so come to the front and ask UIKit instead.
        guard let ownBundle = Bundle.main.bundleIdentifier else { throw Self.openURLStalled }
        try await launchApp(bundleID: ownBundle)
        guard await Self.waitUntilActive(timeout: 1.5) else { throw Self.openURLStalled }
        try gate.check()
        guard await Self.openWithUIKit(url) else { throw Self.openURLStalled }
    }

    private static let openURLStalled = InProcessWDAError(
        message: "open_url: testmanagerd did not answer and UIKit could not open the URL; restart the bridge session"
    )

    /// Returns false when testmanagerd never replied. Throws the error when it did.
    private func openURLViaDaemon(_ url: URL, bundleID: String?) async throws -> Bool {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
            let once = OneShot()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.openURLTimeout) {
                if once.claim() { continuation.resume(returning: false) }
            }
            T3InProcessAutomation.open(url, bundleID: bundleID) { error in
                guard once.claim() else { return }
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: true)
                }
            }
        }
    }

    @MainActor
    private static func waitUntilActive(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while UIApplication.shared.applicationState != .active {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }

    @MainActor
    private static func openWithUIKit(_ url: URL) async -> Bool {
        await UIApplication.shared.open(url)
    }

    func getClipboard() async throws -> String {
        try gate.check()
        let text = await MainActor.run { UIPasteboard.general.string ?? "" }
        try gate.check()
        return text
    }

    func setClipboard(_ text: String) async throws {
        try gate.check()
        await MainActor.run { UIPasteboard.general.string = text }
        try gate.check()
    }

    func pageSourceXML(maxDepth: Int, timeout: TimeInterval) async throws -> String {
        let clampedDepth = max(1, min(maxDepth, 24))
        let clampedTimeout = max(0.25, min(timeout, 10.0))
        let rawXML = try await observe { try await readPageSource(timeout: clampedTimeout) }
        if clampedDepth < 20 {
            return VisionOCRTree.pruneXMLDepth(rawXML, maxDepth: clampedDepth)
        }
        return rawXML
    }

    private func readPageSource(timeout: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            let lock = NSLock()
            var resumed = false

            let finish: (Result<String, Error>) -> Void = { result in
                lock.lock()
                let shouldResume = !resumed
                resumed = true
                lock.unlock()
                guard shouldResume else { return }
                continuation.resume(with: result)
            }

            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + timeout) {
                let err = NSError(
                    domain: "dev.t3bridge.inprocess",
                    code: -66,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Page source snapshot timed out after \(Int((timeout * 1000.0).rounded()))ms"
                    ]
                )
                finish(.failure(err))
            }

            T3InProcessAutomation.fetchPageSourceXML { xml, error in
                if let error {
                    finish(.failure(error))
                } else {
                    finish(.success(xml ?? "<App/>"))
                }
            }
        }
    }
}

/// Lets exactly one of several racing callbacks win.
private final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }
}
