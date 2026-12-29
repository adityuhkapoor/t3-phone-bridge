import Foundation

enum BridgeDefaults {
    static var appBundleID: String {
        Bundle.main.bundleIdentifier ?? "dev.t3bridge.app"
    }

    static var broadcastExtensionBundleID: String {
        if let value = Bundle.main.object(forInfoDictionaryKey: "T3BroadcastBundleID") as? String,
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !value.contains("$(") {
            return value
        }
        return "\(appBundleID).broadcast"
    }

    static var defaultRunnerBundleID: String {
        if let value = Bundle.main.object(forInfoDictionaryKey: "T3DefaultRunnerBundleID") as? String,
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !value.contains("$(") {
            return value
        }
        return ""
    }

    static var defaultGatewayHTTPS: String {
        if let value = Bundle.main.object(forInfoDictionaryKey: "T3DefaultGatewayURL") as? String,
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !value.contains("$(") {
            return value
        }
        return ""
    }

    static let callbackScheme = "t3bridge"
    static let ingestPort: UInt16 = 18101
    static let sessionDurationSeconds: TimeInterval = 30 * 60
    static let wdaPort: UInt16 = 8100
    static let rppairingPort: UInt16 = 49152
    static let lockdownPort: UInt16 = 62078
    static let clashLoopbackHost = "10.7.0.1"
    static let bridge100MappedIPv6 = "::ffff:172.20.10.1"
}

struct GatewayProfile: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var httpsURL: String
}

enum BridgeSessionState: String, Codable, Equatable {
    case idle
    case connecting
    case reconnecting
    case mountingDDI = "mounting_ddi"
    case launchingWDA = "launching_wda"
    case connected
    case active
    case screenOnly = "screen_only"
    case stopping
    case error

    var isRunning: Bool {
        switch self {
        case .connecting, .reconnecting, .mountingDDI, .launchingWDA, .connected, .active, .screenOnly:
            return true
        case .idle, .stopping, .error:
            return false
        }
    }

    var label: String {
        switch self {
        case .idle: return "Idle"
        case .connecting: return "Connecting"
        case .reconnecting: return "Reconnecting"
        case .mountingDDI: return "Mounting DDI"
        case .launchingWDA: return "Launching WDA"
        case .connected, .active: return "Live"
        case .screenOnly: return "Screen Only"
        case .stopping: return "Stopping"
        case .error: return "Error"
        }
    }
}

struct BridgeStatusSnapshot: Codable, Equatable {
    var state: String
    var transport: String
    var wdaReady: Bool
    var wdaAuthorized: Bool
    var gatewayConnected: Bool
    var wsConnected: Bool
    var framesSent: UInt64
    var bytesSent: UInt64
    var syslogLines: UInt64
    var httpProxied: UInt64
    var uptimeSec: UInt64
    var rttMs: UInt64?
    var lastError: String?

    enum CodingKeys: String, CodingKey {
        case state
        case transport
        case wdaReady = "wda_ready"
        case wdaAuthorized = "wda_authorized"
        case gatewayConnected = "gateway_connected"
        case wsConnected = "ws_connected"
        case framesSent = "frames_sent"
        case bytesSent = "bytes_sent"
        case syslogLines = "syslog_lines"
        case httpProxied = "http_proxied"
        case uptimeSec = "uptime_sec"
        case rttMs = "rtt_ms"
        case lastError = "last_error"
    }

    init(
        state: String = "idle",
        transport: String = "none",
        wdaReady: Bool = false,
        wdaAuthorized: Bool = false,
        gatewayConnected: Bool = false,
        wsConnected: Bool = false,
        framesSent: UInt64 = 0,
        bytesSent: UInt64 = 0,
        syslogLines: UInt64 = 0,
        httpProxied: UInt64 = 0,
        uptimeSec: UInt64 = 0,
        rttMs: UInt64? = nil,
        lastError: String? = nil
    ) {
        self.state = state
        self.transport = transport
        self.wdaReady = wdaReady
        self.wdaAuthorized = wdaAuthorized
        self.gatewayConnected = gatewayConnected
        self.wsConnected = wsConnected
        self.framesSent = framesSent
        self.bytesSent = bytesSent
        self.syslogLines = syslogLines
        self.httpProxied = httpProxied
        self.uptimeSec = uptimeSec
        self.rttMs = rttMs
        self.lastError = lastError
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = (try? c.decode(String.self, forKey: .state)) ?? "idle"
        transport = (try? c.decode(String.self, forKey: .transport)) ?? "none"
        wdaReady = (try? c.decode(Bool.self, forKey: .wdaReady)) ?? false
        wdaAuthorized = (try? c.decode(Bool.self, forKey: .wdaAuthorized)) ?? false
        let gw = try? c.decode(Bool.self, forKey: .gatewayConnected)
        let ws = try? c.decode(Bool.self, forKey: .wsConnected)
        gatewayConnected = gw ?? ws ?? false
        wsConnected = ws ?? gw ?? false
        framesSent = (try? c.decode(UInt64.self, forKey: .framesSent)) ?? 0
        bytesSent = (try? c.decode(UInt64.self, forKey: .bytesSent)) ?? 0
        syslogLines = (try? c.decode(UInt64.self, forKey: .syslogLines)) ?? 0
        httpProxied = (try? c.decode(UInt64.self, forKey: .httpProxied)) ?? 0
        uptimeSec = (try? c.decode(UInt64.self, forKey: .uptimeSec)) ?? 0
        rttMs = try? c.decode(UInt64.self, forKey: .rttMs)
        let err = try? c.decode(String.self, forKey: .lastError)
        lastError = (err?.isEmpty == true) ? nil : err
    }

    var parsedState: BridgeSessionState {
        BridgeSessionState(rawValue: state) ?? .idle
    }
}

struct InterfaceInfo: Identifiable, Codable, Equatable {
    var id: String { name }
    let name: String
    let index: UInt32
    let flags: [String]
    let ipv4: [String]
    let ipv6: [String]
}

struct DDIAutomationProbe: Codable, Equatable {
    let dlopenOK: Bool
    let dlerror: String?
    let xcaxClientPresent: Bool
    let xcaxSharedNonNil: Bool
    let xctSessionPresent: Bool
    let xctSharedNonNil: Bool
    let authorized: Bool?
    let authError: String?
    let detail: String

    var isUsable: Bool {
        dlopenOK && (xcaxSharedNonNil || xctSharedNonNil) && (authorized == true)
    }

    var badgeText: String {
        if isUsable { return "OPEN" }
        if dlopenOK && (xcaxSharedNonNil || xctSharedNonNil) && authorized == false {
            if let authError, authError.contains("41") {
                return "UNAUTH (41)"
            }
            return "UNAUTH"
        }
        if dlopenOK && (xcaxClientPresent || xctSessionPresent) { return "loaded" }
        if dlopenOK { return "no classes" }
        return "blocked"
    }
}

struct EndpointProbeResult: Identifiable, Codable, Equatable {
    let id: String
    let iface: String
    let mode: String
    let label: String
    let endpoint: String
    let port: UInt16
    let open: Bool
    let tcpOpen: Bool
    let rppairingOk: Bool?
    let latencyMs: Int?
    let errnoCode: Int32?
    let detail: String

    var isVerifiedPairingOpen: Bool {
        port == BridgeDefaults.rppairingPort && rppairingOk == true
    }

    var isLocalRejected: Bool {
        port == BridgeDefaults.rppairingPort && tcpOpen && rppairingOk == false
    }
}

struct Gate0ProbeReport: Equatable {
    let timestamp: Date
    let lo0Index: UInt32
    let bridge100Present: Bool
    let bridge100Address: String?
    let cellularActive: Bool
    let wifiActive: Bool
    let utunInterfaces: [String]
    let interfaces: [InterfaceInfo]
    let endpoints: [EndpointProbeResult]
    let ddiAutomation: DDIAutomationProbe
    let coreProbeJSON: String?
    let rawJSON: String

    var wdaReachable: Bool {
        endpoints.contains { $0.port == BridgeDefaults.wdaPort && $0.open }
    }

    var winningPairingEndpoint: EndpointProbeResult? {
        endpoints.first { $0.port == BridgeDefaults.rppairingPort && $0.rppairingOk == true }
    }

    var bridge100Works: Bool {
        endpoints.contains { $0.iface.hasPrefix("bridge") && $0.isVerifiedPairingOpen }
    }

    var wifiSelfWorks: Bool {
        endpoints.contains { $0.iface == "en0" && $0.isVerifiedPairingOpen }
    }

    var clashLoopbackWorks: Bool {
        endpoints.contains { $0.iface == "loopback_vpn" && $0.isVerifiedPairingOpen }
    }

    var verdict: String {
        if wdaReachable {
            return "PASS WDA already listening on 127.0.0.1:8100"
        }
        if let winner = winningPairingEndpoint {
            return "PASS \(winner.iface) (\(winner.mode)) RPPairing OK"
        }
        if ddiAutomation.isUsable {
            return "DDI XCTAutomationSupport OPEN & authorized"
        }
        if ddiAutomation.xcaxSharedNonNil && ddiAutomation.authorized == false {
            return "DDI session open, PID unauthorized (41) — needs RSD pairing"
        }
        if endpoints.contains(where: { $0.isLocalRejected }) {
            return "Self-IPs rejected by isLocal — turn ON Clash Mi (10.7.0.1)"
        }
        if !wifiActive && !bridge100Present && cellularActive {
            return "Cellular only — enable Clash Mi (10.7.0.1)"
        }
        return "Screen-only available (enable Clash Mi for tap)"
    }
}

struct StoredAuthSession: Codable, Equatable {
    let jwt: String
    let gatewayWSSURL: String
    let issuedAt: Date

    var expirationDate: Date? {
        let segments = jwt.split(separator: ".")
        guard segments.count >= 2 else { return nil }
        var base64 = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = json["exp"] as? TimeInterval else {
            return nil
        }
        return Date(timeIntervalSince1970: exp)
    }

    func isExpired(at now: Date = Date(), leeway: TimeInterval = 30) -> Bool {
        guard let exp = expirationDate else { return false }
        return now.addingTimeInterval(leeway) >= exp
    }

    func needsRefresh(at now: Date = Date(), fraction: Double = 0.75) -> Bool {
        let ttl: TimeInterval
        if let exp = expirationDate {
            ttl = exp.timeIntervalSince(issuedAt)
        } else {
            ttl = BridgeDefaults.sessionDurationSeconds
        }
        guard ttl > 60 else { return true }
        return now.timeIntervalSince(issuedAt) >= ttl * fraction
    }
}
