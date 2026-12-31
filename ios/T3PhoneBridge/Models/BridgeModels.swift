import Foundation

enum BridgeDefaults {
    static var appBundleID: String {
        Bundle.main.bundleIdentifier ?? "dev.t3bridge.app"
    }

    static var broadcastExtensionBundleID: String {
        "\(appBundleID).broadcast"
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

    static var defaultMeshPeers: [String] {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "T3DefaultMeshPeers") as? String else {
            return []
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$(") else {
            return []
        }
        return trimmed
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static let callbackScheme = "t3bridge"
    static let ingestPort: UInt16 = 18101
    static let sessionDurationSeconds: TimeInterval = 30 * 60
    static let refreshTokenLifetimeSeconds: TimeInterval = 7 * 24 * 60 * 60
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
    case authExpired = "auth_expired"
    case mountingDDI = "mounting_ddi"
    case launchingWDA = "launching_wda"
    case connected
    case active
    case screenOnly = "screen_only"
    case stopping
    case error

    var isRunning: Bool {
        switch self {
        case .connecting, .reconnecting, .authExpired, .mountingDDI, .launchingWDA, .connected, .active, .screenOnly:
            return true
        case .idle, .stopping, .error:
            return false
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
    var connectedPeers: Int
    var totalPeers: Int
    var framesSent: UInt64
    var bytesSent: UInt64
    var syslogLines: UInt64
    var httpProxied: UInt64
    var uptimeSec: UInt64
    var rttMs: UInt64?
    var lastError: String?
    var agentState: String
    var agentSummary: String
    var agentAction: String
    var agentTargetApp: String
    var agentSeq: UInt64
    var agentUpdatedMs: UInt64

    enum CodingKeys: String, CodingKey {
        case state
        case transport
        case wdaReady = "wda_ready"
        case wdaAuthorized = "wda_authorized"
        case gatewayConnected = "gateway_connected"
        case wsConnected = "ws_connected"
        case connectedPeers = "connected_peers"
        case totalPeers = "total_peers"
        case framesSent = "frames_sent"
        case bytesSent = "bytes_sent"
        case syslogLines = "syslog_lines"
        case httpProxied = "http_proxied"
        case uptimeSec = "uptime_sec"
        case rttMs = "rtt_ms"
        case lastError = "last_error"
        case agentState = "agent_state"
        case agentSummary = "agent_summary"
        case agentAction = "agent_action"
        case agentTargetApp = "agent_target_app"
        case agentSeq = "agent_seq"
        case agentUpdatedMs = "agent_updated_ms"
    }

    init(
        state: String = "idle",
        transport: String = "none",
        wdaReady: Bool = false,
        wdaAuthorized: Bool = false,
        gatewayConnected: Bool = false,
        wsConnected: Bool = false,
        connectedPeers: Int = 0,
        totalPeers: Int = 0,
        framesSent: UInt64 = 0,
        bytesSent: UInt64 = 0,
        syslogLines: UInt64 = 0,
        httpProxied: UInt64 = 0,
        uptimeSec: UInt64 = 0,
        rttMs: UInt64? = nil,
        lastError: String? = nil,
        agentState: String = "idle",
        agentSummary: String = "",
        agentAction: String = "",
        agentTargetApp: String = "",
        agentSeq: UInt64 = 0,
        agentUpdatedMs: UInt64 = 0
    ) {
        self.state = state
        self.transport = transport
        self.wdaReady = wdaReady
        self.wdaAuthorized = wdaAuthorized
        self.gatewayConnected = gatewayConnected
        self.wsConnected = wsConnected
        self.connectedPeers = connectedPeers
        self.totalPeers = totalPeers
        self.framesSent = framesSent
        self.bytesSent = bytesSent
        self.syslogLines = syslogLines
        self.httpProxied = httpProxied
        self.uptimeSec = uptimeSec
        self.rttMs = rttMs
        self.lastError = lastError
        self.agentState = agentState
        self.agentSummary = agentSummary
        self.agentAction = agentAction
        self.agentTargetApp = agentTargetApp
        self.agentSeq = agentSeq
        self.agentUpdatedMs = agentUpdatedMs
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
        let fallbackPeers = wsConnected ? 1 : 0
        connectedPeers = (try? c.decode(Int.self, forKey: .connectedPeers)) ?? fallbackPeers
        totalPeers = (try? c.decode(Int.self, forKey: .totalPeers)) ?? fallbackPeers
        framesSent = (try? c.decode(UInt64.self, forKey: .framesSent)) ?? 0
        bytesSent = (try? c.decode(UInt64.self, forKey: .bytesSent)) ?? 0
        syslogLines = (try? c.decode(UInt64.self, forKey: .syslogLines)) ?? 0
        httpProxied = (try? c.decode(UInt64.self, forKey: .httpProxied)) ?? 0
        uptimeSec = (try? c.decode(UInt64.self, forKey: .uptimeSec)) ?? 0
        rttMs = try? c.decode(UInt64.self, forKey: .rttMs)
        let err = try? c.decode(String.self, forKey: .lastError)
        lastError = (err?.isEmpty == true) ? nil : err
        agentState = (try? c.decode(String.self, forKey: .agentState)) ?? "idle"
        agentSummary = (try? c.decode(String.self, forKey: .agentSummary)) ?? ""
        agentAction = (try? c.decode(String.self, forKey: .agentAction)) ?? ""
        agentTargetApp = (try? c.decode(String.self, forKey: .agentTargetApp)) ?? ""
        agentSeq = (try? c.decode(UInt64.self, forKey: .agentSeq)) ?? 0
        agentUpdatedMs = (try? c.decode(UInt64.self, forKey: .agentUpdatedMs)) ?? 0
    }

    /// Identifies one agent event. `agentSeq` also advances when the gateway replays the same event
    /// after a reconnect, so prefer the event's own timestamp.
    var agentEventID: UInt64 {
        agentUpdatedMs != 0 ? agentUpdatedMs : agentSeq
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
    var refreshToken: String? = nil
    var refreshExpiresAt: Date? = nil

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

    func usableRefreshToken(at now: Date = Date()) -> String? {
        guard let refreshToken, !refreshToken.isEmpty else { return nil }
        if let refreshExpiresAt, refreshExpiresAt <= now { return nil }
        return refreshToken
    }

    func isExpired(at now: Date = Date(), leeway: TimeInterval = 30) -> Bool {
        guard let exp = expirationDate else { return false }
        return now.addingTimeInterval(leeway) >= exp
    }

    /// When the lease is old enough to renew proactively.
    var refreshDueDate: Date {
        let ttl = expirationDate?.timeIntervalSince(issuedAt) ?? BridgeDefaults.sessionDurationSeconds
        return ttl > 60 ? issuedAt.addingTimeInterval(ttl * 0.75) : issuedAt
    }

    func needsRefresh(at now: Date = Date()) -> Bool {
        now >= refreshDueDate
    }
}

/// Whether the agent can actually touch this phone.
enum ControlAccess: Equatable {
    case off
    case waiting
    /// testmanagerd refused this process (error 41). One tap fixes it.
    case needsAuthorization
    case ready
}

/// Why the agent may neither touch the phone nor look at it right now.
enum AgentHold: Error, Equatable {
    /// "My Turn": the person paused the session.
    case paused
    /// The phone is locked.
    case locked

    var code: String {
        switch self {
        case .paused: return "paused_by_user"
        case .locked: return "device_locked"
        }
    }

    var message: String {
        switch self {
        case .paused: return "The user paused the session. Wait until they resume."
        case .locked: return "The phone is locked. Wait until the user unlocks it."
        }
    }

    /// `state` in `GET /status` and `GET /wda/locked`.
    var state: String {
        switch self {
        case .paused: return "paused"
        case .locked: return "sleeping"
        }
    }
}

/// The one place that decides whether the agent may use the phone. Written on the main actor and read
/// from the WDA queue around every synthesized event and every look at the screen.
final class AgentGate: @unchecked Sendable {
    struct Snapshot: Equatable {
        var isPaused = false
        var isLocked = false

        /// Unlocking comes first, so a phone that is both reports locked.
        var hold: AgentHold? {
            if isLocked { return .locked }
            return isPaused ? .paused : nil
        }
    }

    private let lock = NSLock()
    private var current = Snapshot()

    var snapshot: Snapshot {
        lock.withLock { current }
    }

    /// Both flags change together, so waking into Paused never opens a gap for the agent.
    func set(isPaused: Bool, isLocked: Bool) {
        lock.withLock { current = Snapshot(isPaused: isPaused, isLocked: isLocked) }
    }

    func check() throws {
        if let hold = snapshot.hold { throw hold }
    }
}

/// How long a locked phone keeps its session before turning itself off.
enum LockAutoOff: Int, CaseIterable, Identifiable {
    case fiveMinutes = 300
    case tenMinutes = 600
    case off = 0

    var id: Int { rawValue }

    var interval: TimeInterval? {
        self == .off ? nil : TimeInterval(rawValue)
    }

    var label: String {
        switch self {
        case .fiveMinutes: return "5 min"
        case .tenMinutes: return "10 min"
        case .off: return "Off"
        }
    }
}
