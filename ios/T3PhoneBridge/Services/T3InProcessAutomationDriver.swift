import CoreGraphics
import Foundation
import UIKit
import notify

/// Lock-state probe via `com.apple.springboard.lockstate` Darwin notify, catching locked states
/// during iOS's passcode grace period or on passcode-less devices where `isProtectedDataAvailable`
/// may remain `true`.
private enum DriverLockStateDetector {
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

/// Swift wrapper around `T3InProcessAutomation` (clean-room `XCTRunnerDaemonSession` -> `testmanagerd`).
final class T3InProcessAutomationDriver: InProcessAutomationDriverProtocol {
    static let interactiveAuthTimeout: TimeInterval = 65.0
    static let errorDomain = "T3InProcessAutomationDriver"
    static let foregroundRequiredErrorCode = -75
    static let sessionWedgedErrorCode = -76
    static let foregroundRequiredMessage = "Open T3 Bridge in the foreground while unlocked and tap Authorize Control."
    static let sessionWedgedMessage = "Automation session timed out. Force-quit and reopen T3 Bridge to reset."

    /// Every synthesized event and every look at the screen passes through here last, so a pause also
    /// stops a multi-step request that was already running when the person took over.
    private let gate: AgentGate

    private let authQueue = DispatchQueue(label: "dev.t3bridge.driver.auth", qos: .userInitiated)
    private let wedgeLock = NSLock()
    private var _sessionWedged = false
    private var _consecutiveForegroundAutoModeTimeouts = 0

    var isSessionWedged: Bool {
        wedgeLock.withLock { _sessionWedged }
    }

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

    private static func makeSessionWedgedError() -> NSError {
        NSError(
            domain: errorDomain,
            code: sessionWedgedErrorCode,
            userInfo: [NSLocalizedDescriptionKey: sessionWedgedMessage]
        )
    }

    private static func makeForegroundRequiredError() -> NSError {
        NSError(
            domain: errorDomain,
            code: foregroundRequiredErrorCode,
            userInfo: [NSLocalizedDescriptionKey: foregroundRequiredMessage]
        )
    }

    private func recordAutoModeSuccess() {
        wedgeLock.withLock {
            _sessionWedged = false
            _consecutiveForegroundAutoModeTimeouts = 0
        }
    }

    private func recordForegroundAutoModeTimeout(immediateLatch: Bool) -> Bool {
        wedgeLock.withLock {
            _consecutiveForegroundAutoModeTimeouts += 1
            if immediateLatch || _consecutiveForegroundAutoModeTimeouts >= 2 {
                _sessionWedged = true
            }
            return _sessionWedged
        }
    }

    private func isCurrentlyForegroundUnlocked() async -> Bool {
        if DriverLockStateDetector.isLocked() == true {
            return false
        }
        return await MainActor.run {
            UIApplication.shared.isProtectedDataAvailable
                && UIApplication.shared.applicationState == .active
        }
    }

    /// Guards interactive `enableAutomationMode` calls so we never enqueue onto `gAutoModeWorkQueue`
    /// when the session is already wedged or when interactive auth is needed while locked/backgrounded.
    /// Returns `true` if the device is currently unlocked and the app is `.active`.
    private func checkCanAttemptEnableAutomationMode() async throws -> Bool {
        if isSessionWedged {
            throw Self.makeSessionWedgedError()
        }
        let requiresInteractiveAuth = automationModeRequiresAuth != false
        let foregroundUnlocked = await isCurrentlyForegroundUnlocked()
        if requiresInteractiveAuth && !foregroundUnlocked {
            throw Self.makeForegroundRequiredError()
        }
        return foregroundUnlocked
    }

    private func enableAutomationModeAsync(timeout: TimeInterval) async throws {
        let attemptedForegroundUnlocked = try await checkCanAttemptEnableAutomationMode()
        let clampedTimeout = max(1.0, timeout)
        do {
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
                authQueue.async { [weak self] in
                    T3InProcessAutomation.enableAutomationModeAsync { error in
                        if error == nil {
                            self?.recordAutoModeSuccess()
                        }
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
            recordAutoModeSuccess()
        } catch {
            let nsErr = error as NSError
            let isXCTFutureTimeout = nsErr.domain == "com.apple.dt.XCTest.XCTFuture" && nsErr.code == 1000
            let isDriverTimeout = nsErr.domain == "dev.t3bridge.inprocess" && nsErr.code == -74
            if attemptedForegroundUnlocked && (isXCTFutureTimeout || isDriverTimeout) {
                let stillForegroundUnlocked = await isCurrentlyForegroundUnlocked()
                if stillForegroundUnlocked && recordForegroundAutoModeTimeout(immediateLatch: isXCTFutureTimeout) {
                    throw Self.makeSessionWedgedError()
                }
            }
            throw error
        }
    }

    func authorizeAutomationMode(timeout: TimeInterval) async throws -> String {
        if isSessionWedged {
            throw Self.makeSessionWedgedError()
        }
        if automationModeRequiresAuth == true {
            _ = try await checkCanAttemptEnableAutomationMode()
        }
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

        let wasOwnAppActive = lower == "home"
            ? await MainActor.run { UIApplication.shared.applicationState == .active }
            : false

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            T3InProcessAutomation.performDeviceButtonPage(page, usage: usage, duration: 0.05) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }

        if wasOwnAppActive {
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            let stillActive = await MainActor.run { UIApplication.shared.applicationState == .active }
            if stillActive {
                try await launchApp(bundleID: "com.apple.springboard")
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

    /// Opens normally answer in well under a second. A dropped reply must not hold the HTTP request open
    /// until the tunnel gives up.
    private static let openURLTimeout: TimeInterval = 5.0

    func openURL(_ urlString: String, bundleID: String?) async throws {
        try gate.check()
        guard let url = URL(string: urlString), let scheme = url.scheme, !scheme.isEmpty else {
            throw InProcessWDAError(message: "Invalid URL: \(urlString)")
        }
        let targetBundle = (bundleID?.isEmpty == false) ? bundleID : nil
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OneShot()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.openURLTimeout) {
                guard once.claim() else { return }
                continuation.resume(throwing: InProcessWDAError(message: "open_url: testmanagerd did not reply"))
            }
            T3InProcessAutomation.open(url, bundleID: targetBundle) { error in
                guard once.claim() else { return }
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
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
