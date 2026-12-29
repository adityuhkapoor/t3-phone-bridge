import CoreGraphics
import Foundation
import UIKit

/// Swift wrapper around `T3InProcessAutomation` (clean-room `XCTRunnerDaemonSession` -> `testmanagerd`).
final class T3InProcessAutomationDriver: InProcessAutomationDriverProtocol {
    var isReady: Bool {
        T3InProcessAutomation.isSessionOpen()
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

    var currentPID: Int {
        Int(T3InProcessAutomation.currentPID())
    }

    var lastStatusDetail: String {
        T3InProcessAutomation.lastStatusDetail()
    }

    var sessionUUID: String {
        T3InProcessAutomation.sessionIdentifier()
    }

    func authorizeAutomationMode() async throws -> String {
        try? T3InProcessAutomation.enableAutomationMode()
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
        if Thread.isMainThread {
            let bounds = UIScreen.main.bounds
            return (Double(bounds.width), Double(bounds.height))
        }
        var size: (Double, Double) = (393, 852)
        DispatchQueue.main.sync {
            let bounds = UIScreen.main.bounds
            size = (Double(bounds.width), Double(bounds.height))
        }
        return size
    }

    func screenshotBase64PNG() async throws -> String {
        let data: Data = try await withCheckedThrowingContinuation { continuation in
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
        return data.base64EncodedString()
    }

    func tap(x: Double, y: Double, duration: Double) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            T3InProcessAutomation.synthesizeTap(at: CGPoint(x: x, y: y), duration: duration) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double) async throws {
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

    func performW3CActions(_ actions: [[String: Any]]) async throws {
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
                        let sec = max(0.05, totalDurationMs / 1000.0)
                        if dist > 4.0 {
                            try await swipe(fromX: s.x, fromY: s.y, toX: e.x, toY: e.y, duration: sec)
                        } else {
                            try await tap(x: s.x, y: s.y, duration: sec)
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

    func typeText(_ text: String, frequency: Int) async throws {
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

    func pageSourceXML() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            T3InProcessAutomation.fetchPageSourceXML { xml, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: xml ?? "<App/>")
                }
            }
        }
    }
}
