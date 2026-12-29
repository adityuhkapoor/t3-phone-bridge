import Combine
import Foundation
import Network
import SwiftUI
import UIKit

@MainActor
final class BridgeController: ObservableObject {
    static let shared = BridgeController()

    @Published var gatewayBaseURL: String {
        didSet { UserDefaults.standard.set(gatewayBaseURL, forKey: Self.gatewayURLKey) }
    }
    @Published var runnerBundleID: String {
        didSet { UserDefaults.standard.set(runnerBundleID, forKey: Self.runnerIDKey) }
    }
    @Published private(set) var gatewayProfiles: [GatewayProfile] = []
    @Published private(set) var authSession: StoredAuthSession?
    @Published private(set) var hasPairingFile = false
    @Published private(set) var status = BridgeStatusSnapshot()
    @Published private(set) var probeReport: Gate0ProbeReport?
    @Published private(set) var isProbing = false
    @Published private(set) var isBusy = false
    @Published private(set) var broadcastLive = false
    @Published private(set) var remainingSeconds: TimeInterval = BridgeDefaults.sessionDurationSeconds
    @Published private(set) var bannerMessage: String?
    @Published private(set) var ddiPresent = false
    @Published private(set) var networkSummary = "Ready"

    let usesRealRustCore: Bool

    private static let gatewayURLKey = "t3bridge.gatewayBaseURL"
    private static let runnerIDKey = "t3bridge.runnerBundleID"
    private static let profilesKey = "t3bridge.gatewayProfiles"

    private let authManager = PasskeyAuthManager()
    private let pairingStore = KeychainPairingStore()
    private let audioKeepAlive = SilentAudioKeepAlive()
    private let ingestServer = FrameIngestServer()
    private let inProcessDriver = T3InProcessAutomationDriver()
    private lazy var inProcessWDA = InProcessWDAServer(port: BridgeDefaults.wdaPort, driver: inProcessDriver)
    private let core: BridgeCoreProtocol

    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "dev.t3bridge.nwpath", qos: .userInitiated)
    private var statusTimer: Timer?
    private var expiryDate: Date?
    private var sessionStartedAt: Date?
    private var isRefreshingToken = false
    private var lastRefreshAttempt = Date.distantPast
    private var lastAuthRefreshCompletedAt: Date?

    private init() {
        self.core = BridgeCoreFactory.makeDefault()
        self.usesRealRustCore = core.usesRealRustCore

        let savedGateway = UserDefaults.standard.string(forKey: Self.gatewayURLKey) ?? ""
        self.gatewayBaseURL = savedGateway.isEmpty ? BridgeDefaults.defaultGatewayHTTPS : savedGateway

        let savedRunner = UserDefaults.standard.string(forKey: Self.runnerIDKey) ?? ""
        self.runnerBundleID = savedRunner.isEmpty ? BridgeDefaults.defaultRunnerBundleID : savedRunner

        self.gatewayProfiles = Self.loadProfiles(defaultURL: self.gatewayBaseURL)
        self.authSession = authManager.loadStoredSession()
        self.hasPairingFile = pairingStore.hasStoredPairing()
        self.ddiPresent = Self.checkDDIDirectory()

        ingestServer.onFrame = { [weak self] event in
            guard let self else { return }
            _ = self.core.pushFrame(
                jpeg: event.data,
                width: event.width,
                height: event.height,
                tsMs: event.tsMs
            )
            Task { @MainActor in
                self.broadcastLive = true
            }
        }
        ingestServer.onBroadcastStopped = { [weak self] in
            Task { @MainActor in
                self?.broadcastLive = false
            }
        }

        importDroppedPairingIfPresent()
        hasPairingFile = pairingStore.hasStoredPairing()
    }

    var isSessionActive: Bool {
        status.parsedState.isRunning
    }

    var isScreenOnlyActive: Bool {
        isSessionActive && !status.wdaReady
    }

    var isAuthExpired: Bool {
        authSession?.isExpired() ?? false
    }

    var needsGatewaySetup: Bool {
        gatewayBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var ddiDirectoryURL: URL? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = docs.appendingPathComponent("DDI", isDirectory: true)
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }

    private static func checkDDIDirectory() -> Bool {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return false
        }
        let dir = docs.appendingPathComponent("DDI", isDirectory: true)
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func loadProfiles(defaultURL: String) -> [GatewayProfile] {
        var list: [GatewayProfile] = []
        if let data = UserDefaults.standard.data(forKey: profilesKey),
           let decoded = try? JSONDecoder().decode([GatewayProfile].self, from: data) {
            list = decoded
        }
        if !defaultURL.isEmpty && !list.contains(where: { $0.httpsURL == defaultURL }) {
            let host = URL(string: defaultURL)?.host ?? "Default"
            list.insert(GatewayProfile(id: UUID().uuidString, name: host, httpsURL: defaultURL), at: 0)
        }
        return list
    }

    func saveGatewayProfile(name: String, httpsURL: String) {
        let cleaned = httpsURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleaned.isEmpty else { return }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = label.isEmpty ? (URL(string: cleaned)?.host ?? "Gateway") : label

        if let idx = gatewayProfiles.firstIndex(where: { $0.httpsURL == cleaned }) {
            gatewayProfiles[idx].name = displayName
        } else {
            gatewayProfiles.insert(GatewayProfile(id: UUID().uuidString, name: displayName, httpsURL: cleaned), at: 0)
        }
        persistProfiles()
        if !gatewayBaseURL.isEmpty && gatewayBaseURL != cleaned {
            authManager.clearSession()
            authSession = nil
        }
        gatewayBaseURL = cleaned
        bannerMessage = "Gateway set: \(displayName)"
    }

    func selectGatewayProfile(_ profile: GatewayProfile) {
        guard gatewayBaseURL != profile.httpsURL else { return }
        gatewayBaseURL = profile.httpsURL
        authManager.clearSession()
        authSession = nil
        bannerMessage = "Switched to \(profile.name)"
    }

    func removeGatewayProfile(_ profile: GatewayProfile) {
        gatewayProfiles.removeAll { $0.id == profile.id }
        persistProfiles()
        if gatewayBaseURL == profile.httpsURL {
            gatewayBaseURL = gatewayProfiles.first?.httpsURL ?? ""
        }
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(gatewayProfiles) {
            UserDefaults.standard.set(data, forKey: Self.profilesKey)
        }
    }

    func signInWithPasskey() async {
        guard !isBusy else { return }
        guard !needsGatewaySetup else {
            bannerMessage = "Enter a gateway URL first"
            return
        }
        isBusy = true
        bannerMessage = nil
        defer { isBusy = false }

        do {
            let session = try await authManager.signIn(gatewayBaseURLString: gatewayBaseURL)
            authSession = session
            saveGatewayProfile(name: URL(string: gatewayBaseURL)?.host ?? "Gateway", httpsURL: gatewayBaseURL)
            bannerMessage = "Passkey verified"
        } catch PasskeyAuthError.cancelled {
            bannerMessage = nil
        } catch {
            bannerMessage = error.localizedDescription
        }
    }

    func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == BridgeDefaults.callbackScheme else { return }
        if url.host == "auth" {
            do {
                let session = try PasskeyAuthManager.parseCallbackURL(url, fallbackBaseURL: gatewayBaseURL)
                try authManager.save(session: session)
                authSession = session
                bannerMessage = "Passkey verified"
            } catch {
                bannerMessage = error.localizedDescription
            }
        } else if url.host == "config" {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let items = components?.queryItems ?? []
            if let rawURL = items.first(where: { $0.name == "url" })?.value {
                let name = items.first(where: { $0.name == "name" })?.value ?? ""
                saveGatewayProfile(name: name, httpsURL: rawURL)
            }
        } else if url.host == "start" {
            Task { await startSession() }
        } else if url.host == "stop" {
            stopSession()
        }
    }

    func signOut() {
        stopSession()
        authManager.clearSession()
        authSession = nil
        bannerMessage = "Signed out"
    }

    func importPairing(url: URL) {
        do {
            let bytes = try pairingStore.importPairingFile(from: url)
            hasPairingFile = true
            bannerMessage = "Pairing saved (\(bytes) B)"
        } catch {
            bannerMessage = error.localizedDescription
        }
    }

    /// Picks up a pairing file pushed via CoreDevice (`Documents/device.mobiledevicepairing`),
    /// moves it into Keychain (unlocked only via Face ID), and deletes the plaintext copy.
    private func importDroppedPairingIfPresent() {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }
        let dropped = docs.appendingPathComponent("device.mobiledevicepairing")
        guard FileManager.default.fileExists(atPath: dropped.path),
              let data = try? Data(contentsOf: dropped),
              !data.isEmpty else {
            return
        }
        if (try? pairingStore.store(data: data)) != nil {
            let zeros = Data(repeating: 0, count: min(data.count, 65536))
            try? zeros.write(to: dropped, options: .atomic)
            try? FileManager.default.removeItem(at: dropped)
            bannerMessage = "Pairing imported to Keychain"
        }
    }

    func removePairing() {
        stopSession()
        pairingStore.deletePairing()
        hasPairingFile = false
        bannerMessage = "Pairing removed"
    }

    func runGate0Probe() async {
        guard !isProbing else { return }
        isProbing = true
        defer { isProbing = false }

        let coreJSON = await Task.detached(priority: .userInitiated) { [core] in
            core.probeAllInterfacesRaw() ?? core.probeBridge100Raw()
        }.value
        let report = await NetworkProbeService.probeAllLocalInterfaces(coreProbeJSON: coreJSON)
        probeReport = report

        let compact = report.rawJSON.replacingOccurrences(of: "\n", with: " ")
        print("T3BRIDGE_AUTO_PROBE_JSON: \(compact)")
        fflush(stdout)
        NSLog("T3BRIDGE_AUTO_PROBE_DDI: %@", report.ddiAutomation.detail)
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let outURL = docs.appendingPathComponent("probe_result.json")
            try? report.rawJSON.write(to: outURL, atomically: true, encoding: .utf8)
        }
    }

    func copyProbeJSON() {
        guard let json = probeReport?.rawJSON else { return }
        UIPasteboard.general.string = json
        bannerMessage = "Probe JSON copied"
    }

    private func resolveValidAuthSession() async throws -> StoredAuthSession {
        if let current = authSession {
            if current.isExpired(leeway: 30) {
                authManager.clearSession()
                authSession = nil
                bannerMessage = "Session expired — sign in with Passkey"
            } else if current.needsRefresh(fraction: 0.75) {
                do {
                    let refreshed = try await authManager.refreshToken(
                        gatewayBaseURLString: gatewayBaseURL,
                        current: current
                    )
                    authSession = refreshed
                    lastAuthRefreshCompletedAt = Date()
                    bannerMessage = nil
                    return refreshed
                } catch PasskeyAuthError.unauthorized {
                    authManager.clearSession()
                    authSession = nil
                    bannerMessage = "Session expired — sign in with Passkey"
                } catch {
                    // Transient network failure while token is still valid — proceed with current JWT.
                    return current
                }
            } else {
                return current
            }
        }

        let session = try await authManager.signIn(gatewayBaseURLString: gatewayBaseURL)
        authSession = session
        lastAuthRefreshCompletedAt = Date()
        bannerMessage = nil
        return session
    }

    private static func isUnauthorizedError(_ message: String?) -> Bool {
        guard let lower = message?.lowercased(), !lower.isEmpty else { return false }
        return lower.contains("401")
            || lower.contains("unauthorized")
            || lower.contains("403")
            || lower.contains("forbidden")
            || lower.contains("jwt expired")
            || lower.contains("token expired")
            || lower.contains("invalid token")
            || lower.contains("missing bearer")
    }

    private func handleUnauthorized() {
        stopSession()
        authManager.clearSession()
        authSession = nil
        bannerMessage = PasskeyAuthError.unauthorized.localizedDescription
    }

    func startSession() async {
        guard !isBusy && !isSessionActive else { return }
        guard !needsGatewaySetup else {
            bannerMessage = "Configure a gateway URL first"
            return
        }
        isBusy = true
        bannerMessage = nil
        defer { isBusy = false }

        do {
            let validAuth = try await resolveValidAuthSession()

            // Optional pairing: if missing (or user cancels Face ID), degrade gracefully to Screen-Only mode.
            var pairingPath: String?
            if hasPairingFile {
                let pairingURL = try await pairingStore.unlockAndMaterializePairing()
                pairingPath = pairingURL.path
            }

            // Start in-process WDA server on 127.0.0.1:8100 and probe actual UI testing auth
            // so /status reports truthful ready/authorized state (never masking error 41).
            try? await inProcessDriver.ensureSession()
            _ = try? await inProcessDriver.verifyAuthorization()
            try? inProcessWDA.start()

            // Start silent audio keepalive ONLY during active debug sessions -> 0% idle drain.
            audioKeepAlive.start()

            // When real Rust core is linked, core binds 127.0.0.1:18101 directly.
            // In stub mode, Swift binds 127.0.0.1:18101 so ReplayKit frames can be tested locally.
            if !core.usesRealRustCore {
                try? ingestServer.start(port: BridgeDefaults.ingestPort)
            }

            ddiPresent = Self.checkDDIDirectory()
            let ddiPath = ddiDirectoryURL?.path
            let rc = core.startSession(
                pairingPath: pairingPath,
                ddiDir: ddiPath,
                runnerBundleID: runnerBundleID,
                gatewayWSSURL: validAuth.gatewayWSSURL,
                jwtToken: validAuth.jwt
            )

            guard rc == 0 else {
                audioKeepAlive.stop()
                ingestServer.stop()
                pairingStore.wipeTempPairingFile()
                bannerMessage = "Core start failed (\(rc))"
                return
            }

            let now = Date()
            sessionStartedAt = now
            if let exp = validAuth.expirationDate, exp > now {
                expiryDate = exp
                remainingSeconds = exp.timeIntervalSince(now)
            } else {
                expiryDate = now.addingTimeInterval(BridgeDefaults.sessionDurationSeconds)
                remainingSeconds = BridgeDefaults.sessionDurationSeconds
            }
            startPathMonitor()
            status = core.statusSnapshot()
            startPolling()

            if pairingPath == nil {
                bannerMessage = "Screen Live — enable Wi-Fi/Hotspot for tap"
            }
        } catch PasskeyAuthError.cancelled {
            audioKeepAlive.stop()
            ingestServer.stop()
            pairingStore.wipeTempPairingFile()
            bannerMessage = PasskeyAuthError.cancelled.localizedDescription
        } catch {
            audioKeepAlive.stop()
            ingestServer.stop()
            pairingStore.wipeTempPairingFile()
            bannerMessage = error.localizedDescription
        }
    }

    func stopSession() {
        statusTimer?.invalidate()
        statusTimer = nil
        stopPathMonitor()
        expiryDate = nil
        sessionStartedAt = nil
        remainingSeconds = BridgeDefaults.sessionDurationSeconds
        broadcastLive = false

        _ = core.stopSession()
        inProcessWDA.stop()
        ingestServer.stop()
        audioKeepAlive.stop()
        pairingStore.wipeTempPairingFile()
        status = core.statusSnapshot()
    }

    private func startPathMonitor() {
        stopPathMonitor()
        let monitor = NWPathMonitor()
        let coreRef = self.core
        // Serial-queue-confined state: avoids MainActor hop so Wi-Fi <-> Cellular
        // handoffs trigger immediate 0ms active probe + reconnect even while backgrounded.
        var lastPathSig = ""
        var lastIfaceSig = ""
        monitor.pathUpdateHandler = { [weak self] path in
            let ifaceList = path.availableInterfaces
                .filter { path.usesInterfaceType($0.type) }
                .map(\.name)
                .sorted()
                .joined(separator: ",")
            var activeTypes: [String] = []
            if path.usesInterfaceType(.wifi) { activeTypes.append("wifi") }
            if path.usesInterfaceType(.cellular) { activeTypes.append("cellular") }
            if path.usesInterfaceType(.wiredEthernet) { activeTypes.append("wired") }
            if path.usesInterfaceType(.other) { activeTypes.append("other") }
            let ifaceSig = "\(activeTypes.joined(separator: ","))|\(ifaceList)"
            let sig = "\(path.status)|\(ifaceSig)|\(path.isExpensive)|\(path.isConstrained)"
            let label = Self.describePath(path)

            let hadPrevious = !lastPathSig.isEmpty
            let changed = lastPathSig != sig || lastIfaceSig != ifaceSig
            lastPathSig = sig
            lastIfaceSig = ifaceSig
            if hadPrevious && changed && path.status == .satisfied {
                coreRef.notifyNetworkChange()
            }

            Task { @MainActor [weak self] in
                self?.networkSummary = label
            }
        }
        monitor.start(queue: pathQueue)
        pathMonitor = monitor
    }

    private func stopPathMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    nonisolated private static func describePath(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "Offline" }
        var parts: [String] = []
        if path.usesInterfaceType(.wifi) { parts.append("Wi-Fi") }
        if path.usesInterfaceType(.cellular) { parts.append("Cellular") }
        if path.usesInterfaceType(.wiredEthernet) { parts.append("Ethernet") }
        if path.usesInterfaceType(.other) { parts.append("VPN") }
        return parts.isEmpty ? "Online" : parts.joined(separator: " ")
    }

    private func startPolling() {
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
    }

    private func tick() {
        if let expiryDate {
            let left = expiryDate.timeIntervalSinceNow
            if left <= 0 {
                handleUnauthorized()
                return
            }
            remainingSeconds = left
        }
        status = core.statusSnapshot()
        let pastStartupGrace = sessionStartedAt.map { Date().timeIntervalSince($0) > 2.0 } ?? true
        let recentRefresh = lastAuthRefreshCompletedAt.map { Date().timeIntervalSince($0) < 5.0 } ?? false

        if !status.wsConnected && !isRefreshingToken && !recentRefresh && Self.isUnauthorizedError(status.lastError) {
            if status.parsedState == .reconnecting || status.parsedState == .error || (status.parsedState == .idle && pastStartupGrace) {
                handleUnauthorized()
                return
            }
        }

        if status.parsedState == .error {
            if expiryDate != nil {
                if let err = status.lastError {
                    bannerMessage = err
                }
                stopSession()
            }
            return
        }
        if status.parsedState == .idle {
            if expiryDate != nil && pastStartupGrace {
                if let err = status.lastError {
                    bannerMessage = err
                }
                stopSession()
            }
            return
        }
        maybeRefreshJWT()
    }

    /// Refreshes JWT proactively at 75% TTL so active sessions survive past 30 minutes seamlessly.
    private func maybeRefreshJWT() {
        guard !isRefreshingToken,
              let current = authSession,
              Date().timeIntervalSince(lastRefreshAttempt) > 60 else {
            return
        }
        guard current.needsRefresh(fraction: 0.75) else { return }

        isRefreshingToken = true
        lastRefreshAttempt = Date()
        let baseURL = gatewayBaseURL

        Task { @MainActor in
            defer { self.isRefreshingToken = false }
            do {
                let updated = try await self.authManager.refreshToken(gatewayBaseURLString: baseURL, current: current)
                self.authSession = updated
                self.lastAuthRefreshCompletedAt = Date()
                _ = self.core.updateJWT(updated.jwt)
                if let exp = updated.expirationDate {
                    self.expiryDate = exp
                } else {
                    self.expiryDate = Date().addingTimeInterval(BridgeDefaults.sessionDurationSeconds)
                }
            } catch PasskeyAuthError.unauthorized {
                self.handleUnauthorized()
            } catch {
                // Transient offline drop — retry on next minute window.
            }
        }
    }

    func formattedCountdown() -> String {
        let total = max(0, Int(remainingSeconds))
        let minutes = total / 60
        let seconds = total % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    func formattedBytes(_ bytes: UInt64) -> String {
        if bytes >= 1_048_576 {
            return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        }
        if bytes >= 1024 {
            return String(format: "%.0f KB", Double(bytes) / 1024.0)
        }
        return "\(bytes) B"
    }
}
