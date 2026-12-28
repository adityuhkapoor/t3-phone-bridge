import Foundation

protocol BridgeCoreProtocol: AnyObject {
    var usesRealRustCore: Bool { get }
    func probeBridge100Raw() -> String?
    func probeAllInterfacesRaw() -> String?
    func startSession(
        pairingPath: String?,
        ddiDir: String?,
        runnerBundleID: String,
        gatewayWSSURL: String,
        jwtToken: String
    ) -> Int32
    func stopSession() -> Int32
    func notifyNetworkChange()
    func updateJWT(_ token: String) -> Int32
    func statusSnapshot() -> BridgeStatusSnapshot
    func pushFrame(jpeg: Data, width: UInt32, height: UInt32, tsMs: UInt64) -> Int32
}

#if T3BRIDGE_HAS_CORE
final class RustBridgeCoreClient: BridgeCoreProtocol {
    var usesRealRustCore: Bool { true }

    func probeBridge100Raw() -> String? {
        guard let ptr = t3bridge_probe_bridge100() else { return nil }
        defer { t3bridge_free_string(ptr) }
        return String(cString: ptr)
    }

    func probeAllInterfacesRaw() -> String? {
        guard let ptr = t3bridge_probe_all_interfaces() else { return nil }
        defer { t3bridge_free_string(ptr) }
        return String(cString: ptr)
    }

    func startSession(
        pairingPath: String?,
        ddiDir: String?,
        runnerBundleID: String,
        gatewayWSSURL: String,
        jwtToken: String
    ) -> Int32 {
        func withOptionalCString(_ value: String?, _ body: (UnsafePointer<CChar>?) -> Int32) -> Int32 {
            if let value, !value.isEmpty {
                return value.withCString { body($0) }
            }
            return body(nil)
        }

        return withOptionalCString(pairingPath) { pairingPtr in
            withOptionalCString(ddiDir) { ddiPtr in
                runnerBundleID.withCString { runnerPtr in
                    gatewayWSSURL.withCString { wssPtr in
                        jwtToken.withCString { jwtPtr in
                            t3bridge_start_session(pairingPtr, ddiPtr, runnerPtr, wssPtr, jwtPtr)
                        }
                    }
                }
            }
        }
    }

    func stopSession() -> Int32 {
        t3bridge_stop_session()
    }

    func notifyNetworkChange() {
        t3bridge_notify_network_change()
    }

    func updateJWT(_ token: String) -> Int32 {
        token.withCString { jwtPtr in
            t3bridge_update_jwt(jwtPtr)
        }
    }

    func statusSnapshot() -> BridgeStatusSnapshot {
        guard let ptr = t3bridge_status_json() else {
            return BridgeStatusSnapshot(lastError: "null status pointer")
        }
        defer { t3bridge_free_string(ptr) }
        let json = String(cString: ptr)
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(BridgeStatusSnapshot.self, from: data) else {
            return BridgeStatusSnapshot(lastError: "invalid status JSON")
        }
        return decoded
    }

    func pushFrame(jpeg: Data, width: UInt32, height: UInt32, tsMs: UInt64) -> Int32 {
        jpeg.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            return t3bridge_push_frame(base, jpeg.count, width, height, tsMs)
        }
    }
}
#endif

/// Fallback used when libt3bridge_core.a is not linked.
/// Keeps UI, Passkey auth, Face ID pairing unlock, universal probe, and local ReplayKit ingest testable.
final class StubBridgeCoreClient: BridgeCoreProtocol {
    var usesRealRustCore: Bool { false }

    private let lock = NSLock()
    private var snapshot = BridgeStatusSnapshot()
    private var startedAt: Date?

    func probeBridge100Raw() -> String? { nil }
    func probeAllInterfacesRaw() -> String? { nil }

    func startSession(
        pairingPath: String?,
        ddiDir: String?,
        runnerBundleID: String,
        gatewayWSSURL: String,
        jwtToken: String
    ) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        startedAt = Date()
        snapshot = BridgeStatusSnapshot(
            state: pairingPath == nil ? "screen_only" : "active",
            transport: pairingPath == nil ? "screen_only" : "stub",
            wdaReady: false,
            gatewayConnected: false,
            wsConnected: false,
            framesSent: 0,
            bytesSent: 0,
            syslogLines: 0,
            httpProxied: 0,
            uptimeSec: 0,
            rttMs: nil,
            lastError: "Rust core stub"
        )
        return 0
    }

    func stopSession() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        startedAt = nil
        snapshot = BridgeStatusSnapshot(state: "idle")
        return 0
    }

    func notifyNetworkChange() {}

    func updateJWT(_ token: String) -> Int32 {
        token.isEmpty ? -1 : 0
    }

    func statusSnapshot() -> BridgeStatusSnapshot {
        lock.lock()
        defer { lock.unlock() }
        var copy = snapshot
        if let startedAt {
            copy.uptimeSec = UInt64(max(0, Date().timeIntervalSince(startedAt)))
        }
        return copy
    }

    func pushFrame(jpeg: Data, width: UInt32, height: UInt32, tsMs: UInt64) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        snapshot.framesSent += 1
        snapshot.bytesSent += UInt64(jpeg.count)
        return 0
    }
}

enum BridgeCoreFactory {
    static func makeDefault() -> BridgeCoreProtocol {
        #if T3BRIDGE_HAS_CORE
        return RustBridgeCoreClient()
        #else
        return StubBridgeCoreClient()
        #endif
    }
}
