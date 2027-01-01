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
    @Published var meshPeerURLs: [String] {
        didSet { UserDefaults.standard.set(meshPeerURLs, forKey: Self.meshPeerURLsKey) }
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
    /// What the person should read right now. Hero ring, Live Activity, and banners all follow it.
    @Published private(set) var phase: BridgePhase = .offline
    @Published private(set) var summary = ""
    @Published private(set) var control: ControlAccess = .off
    @Published private(set) var leaseEndsAt: Date?
    /// "My Turn": the session stays connected but the agent cannot touch anything.
    @Published private(set) var isPaused = false
    /// "Sleeping": the phone is locked. Wakes by itself or turns off, see `deviceDidUnlock`.
    @Published private(set) var isDeviceLocked = false
    /// OLED stealth dark-screen mode (never persisted across app kills).
    @Published private(set) var stealthMode: Bool = false
    @Published var lockAutoOff: LockAutoOff {
        didSet {
            UserDefaults.standard.set(lockAutoOff.rawValue, forKey: Self.lockAutoOffKey)
            updateTelemetryCache()
        }
    }
    @Published var autoResumeOnUnlock: Bool {
        didSet {
            UserDefaults.standard.set(autoResumeOnUnlock, forKey: Self.autoResumeOnUnlockKey)
            updateTelemetryCache()
        }
    }
    @Published var autoStartOnLaunch: Bool {
        didSet {
            UserDefaults.standard.set(autoStartOnLaunch, forKey: Self.autoStartOnLaunchKey)
            updateTelemetryCache()
        }
    }
    @Published private(set) var isAuthorizing = false
    @Published private(set) var automationSessionWedged = false
    @Published private(set) var bannerMessage: String?
    @Published private(set) var ddiPresent = false
    @Published private(set) var networkSummary = "Ready"

    let usesRealRustCore: Bool
    let feedback = FeedbackCoordinator()
    private(set) var leaseDuration: TimeInterval = BridgeDefaults.sessionDurationSeconds

    private static let gatewayURLKey = "t3bridge.gatewayBaseURL"
    private static let meshPeerURLsKey = "t3bridge.meshPeerURLs"
    private static let runnerIDKey = "t3bridge.runnerBundleID"
    private static let profilesKey = "t3bridge.gatewayProfiles"
    private static let lockAutoOffKey = "t3bridge.lockAutoOff"
    private static let autoResumeOnUnlockKey = "t3bridge.autoResumeOnUnlock"
    private static let autoStartOnLaunchKey = "t3bridge.autoStartOnLaunch"
    /// How long a session waits for a Passkey before it shuts itself down.
    private static let authPauseLimit: TimeInterval = 10 * 60
    /// A shorter lock is a dimmed screen or a stray button press. Anything longer means the person
    /// may come back to do something of their own, so the agent waits for an explicit Resume.
    private static let briefLock: TimeInterval = 60
    /// Low-frequency safety net; core pushes every state change immediately via `t3bridge_set_status_callback`.
    private static let coreSilenceLimit: TimeInterval = 30
    private static let wedgedBannerMessage = "Automation session stuck — swipe-quit and reopen T3 Bridge."
    /// Follows a connection change closely, then leaves the rest to the core's own check-ins.
    private static let settleDelays: [TimeInterval] = [0.25, 0.5, 0.75, 1, 2]

    private let authManager = PasskeyAuthManager()
    private let pairingStore = KeychainPairingStore()
    private let audioKeepAlive = SilentAudioKeepAlive()
    private let ingestServer = FrameIngestServer()
    private let gate = AgentGate()
    private let telemetryCache = DeviceTelemetryCache()
    private let inProcessDriver: T3InProcessAutomationDriver
    private let inProcessWDA: InProcessWDAServer
    private let core: BridgeCoreProtocol

    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "dev.t3bridge.nwpath", qos: .userInitiated)
    private var lifecycleObservers: [NSObjectProtocol] = []
    private let inbox = ActivityInbox()

    /// Moments at which something will have changed without anyone telling us. One timer serves all
    /// of them, armed for the earliest and otherwise silent.
    private enum Wake { case settle, followUp, feedback, auth, coreSilence }
    private var wakes: [Wake: Date] = [:]
    private var wakeTimer: DispatchSourceTimer?
    private var settleAttempt = 0

    private var lockedAt: Date?
    private var autoOffAt: Date?
    private var autoOffWork: DispatchWorkItem?
    /// `phase` before a pause or lock covers it.
    private var agentPhase: BridgePhase = .offline
    private var expiryDate: Date?
    private var sessionStartedAt: Date?
    private var reconnectingSince: Date?
    private var lastFramesSent: UInt64 = 0
    private var lastFrameAt: Date?

    private var refreshTask: Task<StoredAuthSession, Error>?
    private var lastRefreshAttempt = Date.distantPast
    private var lastAuthRefreshCompletedAt: Date?
    private var lastWakeProbeAt = Date.distantPast
    private var refreshFailures = 0
    private var refreshRefused = false
    /// The gateway ended our sign-in, as opposed to never having signed in.
    private var authLapsed = false
    private var authPausedAt: Date?
    private var pendingHealAuthSession: StoredAuthSession?
    private var lastWdaAuthorized = false
    private var wdaAuthLapsed = false
    private var lastControlAuthError: String?
    private var didAttemptAutoStart = false
    private var savedBrightness: CGFloat?
    private var activePairingPath: String?

    private init() {
        self.core = BridgeCoreFactory.makeDefault()
        self.usesRealRustCore = core.usesRealRustCore
        let driver = T3InProcessAutomationDriver(gate: gate)
        self.inProcessDriver = driver
        self.inProcessWDA = InProcessWDAServer(port: BridgeDefaults.wdaPort, driver: driver, gate: gate)
        self.lockAutoOff = (UserDefaults.standard.object(forKey: Self.lockAutoOffKey) as? Int)
            .flatMap(LockAutoOff.init) ?? .off
        self.autoResumeOnUnlock = (UserDefaults.standard.object(forKey: Self.autoResumeOnUnlockKey) as? Bool) ?? true
        self.autoStartOnLaunch = (UserDefaults.standard.object(forKey: Self.autoStartOnLaunchKey) as? Bool) ?? true
        UIDevice.current.isBatteryMonitoringEnabled = true

        let savedGateway = UserDefaults.standard.string(forKey: Self.gatewayURLKey) ?? ""
        self.gatewayBaseURL = savedGateway.isEmpty ? BridgeDefaults.defaultGatewayHTTPS : savedGateway

        self.meshPeerURLs = Self.loadMeshPeers()

        let savedRunner = UserDefaults.standard.string(forKey: Self.runnerIDKey) ?? ""
        self.runnerBundleID = savedRunner.isEmpty ? BridgeDefaults.defaultRunnerBundleID : savedRunner

        self.gatewayProfiles = Self.loadProfiles(defaultURL: self.gatewayBaseURL)
        self.authSession = authManager.loadStoredSession()
        if let stored = authSession {
            // Re-save moves items written by older builds to after-first-unlock protection.
            authManager.save(session: stored)
        }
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
                if !self.broadcastLive { self.broadcastLive = true }
            }
        }
        ingestServer.onBroadcastStopped = { [weak self] in
            Task { @MainActor in
                self?.broadcastLive = false
            }
        }
        inProcessWDA.telemetryProvider = { [telemetryCache] in
            telemetryCache.snapshotDictionary()
        }
        inProcessWDA.onGetStealth = { [weak self] in
            await self?.stealthMode ?? false
        }
        inProcessWDA.onSetStealth = { [weak self] enabled in
            guard let self else { return false }
            await self.setStealthMode(enabled)
            return await self.stealthMode
        }
        inProcessWDA.onPrepareHeal = { [weak self] in
            await self?.prepareForRemoteHeal()
        }
        inProcessWDA.onHealComplete = { [weak self] authorized, errorMessage in
            await self?.finishRemoteHeal(authorized: authorized, errorMessage: errorMessage)
        }
        inProcessWDA.onActivity = { [weak self, inbox] activity in
            guard inbox.post(activity) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handleActivity() }
            }
        }
        core.setStatusCallback { [weak self, inbox] in
            guard inbox.postCoreStatus() else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handleActivity() }
            }
        }
        feedback.onRecheck = { [weak self] delay in
            guard let self else { return }
            // Two things can be held back at once; the later one asks again.
            let due = Date().addingTimeInterval(max(0.05, delay))
            self.wake(.feedback, at: self.wakes[.feedback].map { min($0, due) } ?? due)
        }
        observeLifecycle()
        updateTelemetryCache()
        // Clears a hold left behind by a run that was killed while paused.
        syncGate()

        importDroppedPairingIfPresent()
        hasPairingFile = pairingStore.hasStoredPairing()
    }

    var isSessionActive: Bool {
        expiryDate != nil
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

    private static func loadMeshPeers() -> [String] {
        let rawList: [String]
        if let saved = UserDefaults.standard.stringArray(forKey: meshPeerURLsKey) {
            rawList = saved
        } else {
            rawList = BridgeDefaults.defaultMeshPeers
        }
        return normalizePeerList(rawList)
    }

    private static func isCleartextAllowedHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" {
            return true
        }
        // RFC 6598 Tailscale CGNAT IPv4 (100.64.0.0/10) — WireGuard-encrypted at the kernel layer.
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4 {
            let octets = parts.compactMap { UInt8($0) }
            if octets.count == 4, octets[0] == 100, octets[1] >= 64, octets[1] <= 127 {
                return true
            }
        }
        // Tailscale IPv6 (fd7a:115c:a1e0::/48) — WireGuard-encrypted at the kernel layer.
        if host.hasPrefix("fd7a:115c:a1e0:") {
            return true
        }
        return false
    }

    static func normalizePeerBaseURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "ws" || scheme == "wss",
              let host = components.host, !host.isEmpty else {
            return nil
        }
        if (scheme == "http" || scheme == "ws") && !isCleartextAllowedHost(host) {
            return nil
        }
        components.scheme = scheme
        components.query = nil
        components.fragment = nil
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if path.lowercased().hasSuffix("/ws/bridge") {
            path.removeLast("/ws/bridge".count)
            while path.hasSuffix("/") {
                path.removeLast()
            }
        }
        components.path = path
        guard var normalized = components.string else { return nil }
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized.isEmpty ? nil : normalized
    }

    static func toWebSocketURL(_ raw: String) -> String? {
        guard let base = normalizePeerBaseURL(raw),
              var components = URLComponents(string: base),
              let scheme = components.scheme?.lowercased() else {
            return nil
        }
        switch scheme {
        case "http": components.scheme = "ws"
        case "https": components.scheme = "wss"
        case "ws", "wss": components.scheme = scheme
        default: return nil
        }
        if !components.path.lowercased().hasSuffix("/ws/bridge") {
            components.path += "/ws/bridge"
        }
        return components.string
    }

    static func toHTTPBaseURL(_ raw: String) -> String? {
        guard let base = normalizePeerBaseURL(raw),
              var components = URLComponents(string: base),
              let scheme = components.scheme?.lowercased() else {
            return nil
        }
        switch scheme {
        case "ws": components.scheme = "http"
        case "wss": components.scheme = "https"
        case "http", "https": components.scheme = scheme
        default: return nil
        }
        return components.string
    }

    static func buildMeshWebSocketURLString(
        primaryBaseURL: String,
        authGatewayWSS: String?,
        meshPeers: [String]
    ) -> String {
        var result: [String] = []
        var seen = Set<String>()
        func appendIfNew(_ candidate: String?) {
            guard let ws = candidate.flatMap(toWebSocketURL) else { return }
            let key = ws.lowercased()
            if seen.insert(key).inserted {
                result.append(ws)
            }
        }
        appendIfNew(authGatewayWSS ?? primaryBaseURL)
        if result.isEmpty {
            appendIfNew(primaryBaseURL)
        }
        for peer in meshPeers {
            appendIfNew(peer)
        }
        if result.isEmpty {
            return authGatewayWSS ?? primaryBaseURL
        }
        return result.joined(separator: ",")
    }

    static func buildRefreshCandidateURLs(primaryBaseURL: String, meshPeers: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in [primaryBaseURL] + meshPeers {
            guard let httpBase = toHTTPBaseURL(raw) else { continue }
            let key = httpBase.lowercased()
            if seen.insert(key).inserted {
                result.append(httpBase)
            }
        }
        return result
    }

    private static func normalizePeerList(_ rawList: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in rawList {
            guard let normalized = normalizePeerBaseURL(raw) else { continue }
            let key = normalized.lowercased()
            if seen.insert(key).inserted {
                result.append(normalized)
            }
        }
        return result
    }

    @discardableResult
    func addMeshPeer(_ raw: String) -> Bool {
        guard let normalized = Self.normalizePeerBaseURL(raw) else { return false }
        let key = normalized.lowercased()
        guard !meshPeerURLs.contains(where: { $0.lowercased() == key }) else { return false }
        meshPeerURLs.append(normalized)
        restartCoreWithCurrentPeers()
        return true
    }

    func removeMeshPeer(_ url: String) {
        let targetKey = (Self.normalizePeerBaseURL(url) ?? url).lowercased()
        let before = meshPeerURLs.count
        meshPeerURLs.removeAll { (Self.normalizePeerBaseURL($0) ?? $0).lowercased() == targetKey }
        if meshPeerURLs.count != before {
            restartCoreWithCurrentPeers()
        }
    }

    private func restartCoreWithCurrentPeers() {
        guard isSessionActive, authPausedAt == nil, let current = authSession else { return }
        let combinedWSS = Self.buildMeshWebSocketURLString(
            primaryBaseURL: gatewayBaseURL,
            authGatewayWSS: current.gatewayWSSURL,
            meshPeers: meshPeerURLs
        )
        let ddiPath = ddiDirectoryURL?.path
        let pairingPath = activePairingPath.flatMap {
            FileManager.default.fileExists(atPath: $0) ? $0 : nil
        }
        _ = core.stopSession()
        let rc = core.startSession(
            pairingPath: pairingPath,
            ddiDir: ddiPath,
            runnerBundleID: runnerBundleID,
            gatewayWSSURL: combinedWSS,
            jwtToken: current.jwt
        )
        if rc != 0 {
            stopSession()
            bannerMessage = "Core restart failed (\(rc))"
            return
        }
        lastFramesSent = core.statusSnapshot().framesSent
        reconnectingSince = nil
        settleAttempt = 0
        refresh()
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
            leaveGateway()
        }
        gatewayBaseURL = cleaned
        bannerMessage = nil
    }

    /// Tokens belong to one gateway; never carry them, or a running session, to another.
    private func leaveGateway() {
        if isSessionActive { stopSession() }
        forgetAuth()
        authLapsed = false
        updatePresentation()
    }

    func selectGatewayProfile(_ profile: GatewayProfile) {
        guard gatewayBaseURL != profile.httpsURL else { return }
        leaveGateway()
        gatewayBaseURL = profile.httpsURL
        bannerMessage = nil
    }

    func removeGatewayProfile(_ profile: GatewayProfile) {
        gatewayProfiles.removeAll { $0.id == profile.id }
        persistProfiles()
        if gatewayBaseURL == profile.httpsURL {
            leaveGateway()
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
            bannerMessage = "Add a gateway first"
            return
        }
        isBusy = true
        bannerMessage = nil
        defer { isBusy = false }

        do {
            resume(with: try await promptForPasskey())
        } catch PasskeyAuthError.cancelled {
            bannerMessage = nil
        } catch {
            bannerMessage = error.localizedDescription
        }
    }

    private func isTrustedGatewayHost(_ candidateURLString: String) -> Bool {
        guard let candidateHost = URL(string: candidateURLString)?.host?.lowercased(),
              !candidateHost.isEmpty else {
            return false
        }
        let configuredHosts: [String] = ([gatewayBaseURL] + gatewayProfiles.map(\.httpsURL))
            .compactMap { URL(string: $0)?.host?.lowercased() }
            .filter { !$0.isEmpty }
        if configuredHosts.isEmpty {
            return true
        }
        return configuredHosts.contains(candidateHost)
    }

    private static func formatAuthError(_ error: Error) -> String {
        let nsErr = error as NSError
        if nsErr.domain == "com.apple.LocalAuthentication" && nsErr.code == -1004 {
            return "Unlock iPhone and tap Authorize (\(nsErr.domain)(\(nsErr.code)): \(nsErr.localizedDescription))"
        }
        if nsErr.domain == "com.apple.LocalAuthentication" && nsErr.code == -2 {
            return "Authentication cancelled (\(nsErr.domain)(\(nsErr.code)): \(nsErr.localizedDescription))"
        }
        return "\(nsErr.domain)(\(nsErr.code)): \(nsErr.localizedDescription)"
    }

    /// Runs before `POST /wda/heal` authorizes in-process WDA.
    /// Deliberately does NOT call `resume(with:)` / `core.updateJWT()` or `core.notifyNetworkChange()`
    /// so the live WSS stays intact until the HTTP response is built and delivered back to the gateway.
    func prepareForRemoteHeal() async {
        audioKeepAlive.ensureRunning()
        if isSessionActive, let current = authSession, current.isExpired() || current.needsRefresh() {
            if let updated = try? await refreshAuth(), isSessionActive {
                pendingHealAuthSession = updated
            }
        }
    }

    func finishRemoteHeal(authorized: Bool, errorMessage: String?) {
        let pendingAuth = pendingHealAuthSession
        pendingHealAuthSession = nil
        if authorized {
            wdaAuthLapsed = false
            if bannerMessage == lastControlAuthError {
                bannerMessage = nil
            }
            lastControlAuthError = nil
        } else if let errorMessage, !errorMessage.isEmpty {
            lastControlAuthError = errorMessage
            bannerMessage = errorMessage
        }
        let wedged = inProcessDriver.isSessionWedged
        if wedged != automationSessionWedged {
            automationSessionWedged = wedged
        }
        if wedged {
            lastControlAuthError = Self.wedgedBannerMessage
            bannerMessage = Self.wedgedBannerMessage
        }
        if isSessionActive {
            core.notifyHealthChange()
        }
        status = core.statusSnapshot()
        updatePresentation()
        if let pendingAuth, isSessionActive {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.isSessionActive, self.authSession == pendingAuth else { return }
                self.resume(with: pendingAuth)
            }
        }
    }

    func healSession() {
        audioKeepAlive.ensureRunning()
        guard isSessionActive else { return }
        Task {
            if let current = authSession, current.isExpired() || current.needsRefresh() {
                if let updated = try? await refreshAuth() {
                    resume(with: updated)
                }
            }
            do {
                try await inProcessDriver.ensureSession()
                _ = try await inProcessDriver.authorizeAutomationMode(timeout: T3InProcessAutomationDriver.interactiveAuthTimeout)
                finishRemoteHeal(authorized: inProcessDriver.isAuthorized, errorMessage: nil)
            } catch {
                finishRemoteHeal(authorized: false, errorMessage: Self.formatAuthError(error))
            }
            if !status.wsConnected {
                core.notifyNetworkChange()
            }
        }
    }

    func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == BridgeDefaults.callbackScheme else { return }
        if url.host == "auth" {
            do {
                let session = try PasskeyAuthManager.parseCallbackURL(url, fallbackBaseURL: gatewayBaseURL)
                guard isTrustedGatewayHost(session.gatewayWSSURL) else {
                    bannerMessage = "Untrusted gateway host ignored"
                    return
                }
                adopt(session)
                resume(with: session)
                bannerMessage = nil
            } catch {
                bannerMessage = error.localizedDescription
            }
        } else if url.host == "config" {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let items = components?.queryItems ?? []
            if let rawURL = items.first(where: { $0.name == "url" })?.value,
               rawURL.lowercased().hasPrefix("https://") {
                let name = items.first(where: { $0.name == "name" })?.value ?? ""
                saveGatewayProfile(name: name, httpsURL: rawURL)
            }
        } else if url.host == "heal" {
            healSession()
        } else if url.host == "start" {
            Task { await startSession() }
        } else if url.host == "stop" {
            stopSession()
        }
    }

    func signOut() {
        stopSession()
        forgetAuth()
        authLapsed = false
        updatePresentation()
        bannerMessage = nil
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

    // MARK: Auth

    /// Returns a session good enough to start with, prompting for a Passkey only when interactive
    /// and the gateway has actually refused us or there is nothing left to refresh with.
    private func resolveValidAuthSession(interactive: Bool = true) async throws -> StoredAuthSession {
        guard let current = authSession else {
            if !interactive { throw PasskeyAuthError.cancelled }
            return try await promptForPasskey()
        }
        if !current.isExpired() && !current.needsRefresh() { return current }
        do {
            return try await refreshAuth()
        } catch PasskeyAuthError.unauthorized {
            forgetAuth()
            authLapsed = true
            updatePresentation()
            if !interactive { throw PasskeyAuthError.cancelled }
            return try await promptForPasskey()
        } catch {
            // Offline or gateway hiccup: a JWT with life left still works.
            if !current.isExpired() { return current }
            throw error
        }
    }

    private func promptForPasskey() async throws -> StoredAuthSession {
        let session = try await authManager.signIn(gatewayBaseURLString: gatewayBaseURL)
        adopt(session)
        return session
    }

    /// Hands a fresh sign-in to a session that was waiting for it.
    private func resume(with session: StoredAuthSession) {
        if isSessionActive {
            authPausedAt = nil
            applyToLiveSession(session)
        }
        updatePresentation()
    }

    private func adopt(_ session: StoredAuthSession) {
        authManager.save(session: session)
        authSession = session
        authLapsed = false
        refreshRefused = false
        lastAuthRefreshCompletedAt = Date()
        feedback.clearAuthExpired()
    }

    private func forgetAuth() {
        authManager.clearSession()
        authSession = nil
    }

    /// Single-flight: refresh tokens may rotate, so two concurrent exchanges could burn the session.
    private func refreshAuth() async throws -> StoredAuthSession {
        if let refreshTask { return try await refreshTask.value }
        guard let current = authSession else { throw PasskeyAuthError.unauthorized }
        let baseURL = gatewayBaseURL
        let candidates = Self.buildRefreshCandidateURLs(primaryBaseURL: baseURL, meshPeers: meshPeerURLs)
        let task = Task { @MainActor in
            let result: Result<StoredAuthSession, Error>
            var lastTransientError: Error?
            var primaryUnauthorized = false
            var sawUnauthorized = false
            var refreshed: StoredAuthSession?
            for (index, candidate) in candidates.enumerated() {
                // Signed out, signed in again, or switched gateway meanwhile: stop immediately.
                guard authSession == current, gatewayBaseURL == baseURL else { throw CancellationError() }
                do {
                    refreshed = try await authManager.refreshToken(gatewayBaseURLString: candidate, current: current)
                    break
                } catch PasskeyAuthError.unauthorized {
                    sawUnauthorized = true
                    if index == 0 {
                        primaryUnauthorized = true
                    }
                } catch {
                    lastTransientError = error
                }
            }
            if let refreshed {
                result = .success(refreshed)
            } else if primaryUnauthorized || sawUnauthorized {
                result = .failure(PasskeyAuthError.unauthorized)
            } else if let lastTransientError {
                result = .failure(lastTransientError)
            } else {
                result = .failure(PasskeyAuthError.invalidGatewayURL)
            }
            // Signed out, signed in again, or switched gateway meanwhile: this answer, good or bad,
            // is about a session that no longer exists.
            guard authSession == current, gatewayBaseURL == baseURL else { throw CancellationError() }
            let updated = try result.get()
            adopt(updated)
            return updated
        }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    /// Keeps the lease alive: proactively past 75% of the JWT's life, urgently once it is rejected.
    private func maintainAuth(rejected: Bool) {
        guard refreshTask == nil, let current = authSession else { return }
        let now = Date()
        let urgent = rejected || current.isExpired(leeway: 0)

        if refreshRefused {
            if urgent { lapseAuth() }
            return
        }
        guard urgent || current.needsRefresh() else { return }
        // Core needs a moment to reconnect with a token it was just handed.
        if rejected, let done = lastAuthRefreshCompletedAt, now.timeIntervalSince(done) < 5 { return }
        let wait = urgent ? min(60, 3 * pow(2, Double(min(refreshFailures, 5)))) : 60
        guard now.timeIntervalSince(lastRefreshAttempt) >= wait else { return }
        lastRefreshAttempt = now
        refreshFailures += 1

        Task {
            do {
                let updated = try await refreshAuth()
                if isSessionActive {
                    applyToLiveSession(updated)
                }
            } catch PasskeyAuthError.unauthorized {
                // Keep a still-valid lease running to its end instead of cutting it short.
                refreshRefused = true
                if urgent { lapseAuth() }
            } catch {
                // Offline: keep the refresh token and retry with backoff.
            }
        }
    }

    private func applyToLiveSession(_ session: StoredAuthSession) {
        setLease(session)
        _ = core.updateJWT(session.jwt)
    }

    private func setLease(_ session: StoredAuthSession) {
        let now = Date()
        let end = session.expirationDate.flatMap { $0 > now ? $0 : nil }
            ?? now.addingTimeInterval(BridgeDefaults.sessionDurationSeconds)
        expiryDate = end
        leaseEndsAt = end
        leaseDuration = max(1, end.timeIntervalSince(session.issuedAt))
    }

    /// The gateway refused to renew. If it has also dropped the socket, hold the session so one
    /// Passkey tap resumes it in place; otherwise end remote control now.
    private func lapseAuth() {
        guard authPausedAt == nil else { return }
        let canHold = isSessionActive && !status.wsConnected
        forgetAuth()
        authLapsed = true
        bannerMessage = nil
        if canHold {
            authPausedAt = Date()
            leaseEndsAt = nil
        } else if isSessionActive {
            stopSession()
            feedback.announceAuthExpired()
        }
        updatePresentation()
    }

    /// Only for cores that predate the `auth_expired` state.
    private static func isTokenRejection(_ message: String?) -> Bool {
        guard let lower = message?.lowercased(), !lower.contains("wda"), !lower.contains("xct") else { return false }
        return ["401", "403", "unauthorized", "forbidden", "jwt expired", "token expired", "invalid token", "missing bearer"]
            .contains(where: lower.contains)
    }

    // MARK: Pause, lock, and Auto-Off

    /// Returns false when there is no session to pause.
    @discardableResult
    func togglePause() -> Bool {
        guard isSessionActive else { return false }
        isPaused.toggle()
        syncGate()
        syncAudioKeepAlive()
        refresh()
        return true
    }

    /// Pauses silent audio while locked and paused so battery drains near zero,
    /// and resumes it cleanly whenever unlocked or unpaused during an active session.
    private func syncAudioKeepAlive() {
        if isSessionActive && !(isPaused && isDeviceLocked) {
            if audioKeepAlive.isRunning {
                audioKeepAlive.ensureRunning()
            } else {
                audioKeepAlive.start()
            }
        } else {
            audioKeepAlive.stop()
        }
    }

    /// The gate changes before any UI does, so the agent is stopped by the time anyone sees it.
    private func syncGate() {
        gate.set(isPaused: isPaused, isLocked: isDeviceLocked)
        ScreenHold.publish(gate.snapshot.hold != nil)
        if isSessionActive {
            core.notifyHealthChange()
        }
    }

    @MainActor
    func setStealthMode(_ enabled: Bool) {
        if enabled {
            guard isSessionActive, !isDeviceLocked else {
                if stealthMode {
                    setStealthMode(false)
                }
                return
            }
            guard !stealthMode else { return }
            savedBrightness = UIScreen.main.brightness
            UIScreen.main.brightness = 0.0
            stealthMode = true
            updateIdleTimer()
            updateTelemetryCache()
        } else {
            if let prev = savedBrightness {
                UIScreen.main.brightness = prev
                savedBrightness = nil
            }
            if stealthMode {
                stealthMode = false
            }
            updateIdleTimer()
            updateTelemetryCache()
        }
    }

    @MainActor
    func toggleStealthMode() {
        setStealthMode(!stealthMode)
    }

    @MainActor
    func lockDevice() async {
        guard isSessionActive, !isDeviceLocked else { return }
        do {
            try await inProcessDriver.ensureSession()
            guard isSessionActive, !isDeviceLocked else { return }
            try await inProcessDriver.pressButton(name: "lock")
        } catch {
            // Best-effort hardware lock press.
        }
    }

    private func deviceDidLock() {
        guard !isDeviceLocked else { return }
        isDeviceLocked = true
        syncGate()
        syncAudioKeepAlive()
        setStealthMode(false)
        beginSleep()
        refresh()
    }

    private func beginSleep() {
        guard isSessionActive else { return }
        let now = Date()
        lockedAt = now
        guard let limit = lockAutoOff.interval else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isDeviceLocked else { return }
                self.stopSession()
            }
        }
        autoOffWork = work
        autoOffAt = now.addingTimeInterval(limit)
        // Wall clock, so time the CPU spends asleep counts too.
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + limit, execute: work)
    }

    private func deviceDidUnlock() {
        guard isDeviceLocked else { return }
        let away = lockedAt.map { Date().timeIntervalSince($0) } ?? 0
        cancelAutoOff()
        isDeviceLocked = false
        if isSessionActive {
            if let limit = lockAutoOff.interval, away >= limit {
                // Unlocked in the same instant Auto-Off was due.
                stopSession()
                return
            }
            // A clock that moved backwards tells us nothing, so take the careful branch.
            if !autoResumeOnUnlock && (away < 0 || away >= Self.briefLock) { isPaused = true }
        }
        syncGate()
        syncAudioKeepAlive()
        handleWakeOrForeground(reason: "unlock")
    }

    private func handleWakeOrForeground(reason _: String) {
        guard isSessionActive else { return }
        audioKeepAlive.ensureRunning()
        // Clear retry backoffs on wake/unlock/foreground so auth refresh and UI settle run immediately.
        lastRefreshAttempt = .distantPast
        refreshFailures = 0
        settleAttempt = 0
        if authPausedAt == nil {
            let now = Date()
            if now.timeIntervalSince(lastWakeProbeAt) >= 0.75 {
                lastWakeProbeAt = now
                // Triggers an eager 0ms reconnect if backed off, or a non-destructive 450ms probe
                // if the socket claims connected (catches half-open zombies after screen lock).
                core.notifyNetworkChange()
            }
        }
        refresh()
    }

    private func cancelAutoOff() {
        autoOffWork?.cancel()
        autoOffWork = nil
        autoOffAt = nil
        lockedAt = nil
    }

    private func observeLifecycle() {
        observe(UIApplication.protectedDataWillBecomeUnavailableNotification) { $0.deviceDidLock() }
        observe(UIApplication.protectedDataDidBecomeAvailableNotification) { $0.deviceDidUnlock() }
        observe(UIApplication.willEnterForegroundNotification) { controller in
            controller.handleWakeOrForeground(reason: "foreground")
        }
        observe(UIApplication.didBecomeActiveNotification) { controller in
            // On screen and still marked asleep means an unlock went missing.
            if UIApplication.shared.isProtectedDataAvailable { controller.deviceDidUnlock() }
            controller.handleWakeOrForeground(reason: "active")
        }
        observe(UIApplication.didEnterBackgroundNotification) { $0.updateIdleTimer() }
        observe(UIApplication.willTerminateNotification) { controller in
            controller.setStealthMode(false)
            UIApplication.shared.isIdleTimerDisabled = false
        }
        observe(UIScreen.capturedDidChangeNotification) { controller in
            controller.refresh()
            // Frames still in flight can outlive the capture by a moment.
            controller.wake(.followUp, after: 3.2)
        }
        observe(UIDevice.batteryLevelDidChangeNotification) { $0.updateTelemetryCache() }
        observe(UIDevice.batteryStateDidChangeNotification) { $0.updateTelemetryCache() }
    }

    private func updateTelemetryCache() {
        let rawLevel = UIDevice.current.batteryLevel
        let batteryLevel = rawLevel < 0 ? -1.0 : (Double(rawLevel) * 100.0).rounded() / 100.0
        let batteryState: String
        switch UIDevice.current.batteryState {
        case .charging: batteryState = "charging"
        case .full: batteryState = "full"
        case .unplugged: batteryState = "unplugged"
        case .unknown: batteryState = "unknown"
        @unknown default: batteryState = "unknown"
        }
        telemetryCache.update(
            batteryLevel: batteryLevel,
            batteryState: batteryState,
            autoResumeOnUnlock: autoResumeOnUnlock,
            autoStartOnLaunch: autoStartOnLaunch,
            lockAutoOffSec: lockAutoOff.rawValue,
            stealth: stealthMode
        )
    }

    private func observe(_ name: Notification.Name, _ handler: @escaping @MainActor (BridgeController) -> Void) {
        lifecycleObservers.append(
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self)
                }
            }
        )
    }

    /// Only a foreground app may hold the screen on, and only while the agent may use the phone.
    private func updateIdleTimer() {
        let keepAwake = isSessionActive && !isDeviceLocked && authPausedAt == nil && gate.snapshot.hold == nil
            && (stealthMode || UIApplication.shared.applicationState != .background)
        if UIApplication.shared.isIdleTimerDisabled != keepAwake {
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
    }

    // MARK: Session

    func autoStartIfEligible() async {
        guard !didAttemptAutoStart else { return }
        didAttemptAutoStart = true
        guard autoStartOnLaunch, !isSessionActive, !isBusy, !needsGatewaySetup, authSession != nil else {
            return
        }
        await startSession(interactive: false)
    }

    func startSession() async {
        await startSession(interactive: true)
    }

    func startSession(interactive: Bool) async {
        guard !isBusy else { return }
        if authPausedAt != nil {
            if interactive {
                await signInWithPasskey()
            }
            return
        }
        guard !isSessionActive else { return }
        guard !needsGatewaySetup else {
            if interactive {
                bannerMessage = "Add a gateway first"
            }
            return
        }
        isBusy = true
        if interactive {
            bannerMessage = nil
        }
        defer { isBusy = false }

        do {
            let validAuth = try await resolveValidAuthSession(interactive: interactive)

            // Without a pairing file the session still runs; control then depends on in-process WDA.
            var pairingPath: String?
            if interactive && hasPairingFile {
                let pairingURL = try await pairingStore.unlockAndMaterializePairing()
                pairingPath = pairingURL.path
            }

            isDeviceLocked = !UIApplication.shared.isProtectedDataAvailable
            syncGate()

            // Start in-process WDA server on 127.0.0.1:8100 and authorize UI testing up front.
            // testmanagerd clears automation-enabled on app exit, so a fresh session starts
            // unauthorized until enableAutomationMode runs. Interactive starts allow the full
            // Face ID timeout; non-interactive auto-starts only call enableAutomationMode when XAM explicitly reports authentication is not required
            // or while foreground active and unlocked (where iOS succeeds silently), so background
            // and lock-screen launches never pop Face ID or block gAutoModeWorkQueue.
            do {
                try await inProcessDriver.ensureSession()
                if !interactive {
                    do {
                        _ = try await inProcessDriver.verifyAuthorization()
                        lastControlAuthError = nil
                    } catch {
                        let isLiveActiveUnlocked = !isDeviceLocked
                            && UIApplication.shared.isProtectedDataAvailable
                            && UIApplication.shared.applicationState == .active
                        let canSilentAuth = inProcessDriver.automationModeRequiresAuth == false
                            || isLiveActiveUnlocked
                        if canSilentAuth {
                            _ = try await inProcessDriver.authorizeAutomationMode(timeout: 3.0)
                            lastControlAuthError = nil
                        } else {
                            lastControlAuthError = Self.formatAuthError(error)
                        }
                    }
                } else if inProcessDriver.isAuthorized {
                    do {
                        _ = try await inProcessDriver.verifyAuthorization()
                    } catch {
                        _ = try await inProcessDriver.authorizeAutomationMode(timeout: T3InProcessAutomationDriver.interactiveAuthTimeout)
                    }
                    lastControlAuthError = nil
                } else {
                    _ = try await inProcessDriver.authorizeAutomationMode(timeout: T3InProcessAutomationDriver.interactiveAuthTimeout)
                    lastControlAuthError = nil
                }
            } catch {
                lastControlAuthError = Self.formatAuthError(error)
            }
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
            activePairingPath = pairingPath
            lastFramesSent = core.statusSnapshot().framesSent
            let combinedWSS = Self.buildMeshWebSocketURLString(
                primaryBaseURL: gatewayBaseURL,
                authGatewayWSS: validAuth.gatewayWSSURL,
                meshPeers: meshPeerURLs
            )
            let rc = core.startSession(
                pairingPath: pairingPath,
                ddiDir: ddiPath,
                runnerBundleID: runnerBundleID,
                gatewayWSSURL: combinedWSS,
                jwtToken: validAuth.jwt
            )

            guard rc == 0 else {
                stopSession()
                if interactive {
                    bannerMessage = "Core start failed (\(rc))"
                }
                return
            }

            sessionStartedAt = Date()
            setLease(validAuth)
            syncAudioKeepAlive()
            startPathMonitor()
            feedback.begin()
            if isDeviceLocked { beginSleep() }
            refresh()
        } catch PasskeyAuthError.cancelled {
            stopSession()
        } catch {
            stopSession()
            if interactive {
                bannerMessage = error.localizedDescription
            }
        }
    }

    func stopSession() {
        cancelWakes()
        stopPathMonitor()
        expiryDate = nil
        leaseEndsAt = nil
        sessionStartedAt = nil
        authPausedAt = nil
        reconnectingSince = nil
        refreshFailures = 0
        lastRefreshAttempt = .distantPast
        lastWakeProbeAt = .distantPast
        pendingHealAuthSession = nil
        lastWdaAuthorized = false
        wdaAuthLapsed = false
        lastControlAuthError = nil
        broadcastLive = false
        isPaused = false
        setStealthMode(false)
        cancelAutoOff()
        syncGate()

        _ = core.stopSession()
        activePairingPath = nil
        inProcessWDA.stop()
        ingestServer.stop()
        syncAudioKeepAlive()
        pairingStore.wipeTempPairingFile()
        feedback.end()
        status = core.statusSnapshot()
        updatePresentation()
    }

    /// One-tap recovery from error 41: iOS asks for Face ID / passcode, then control turns on in place.
    func authorizeControl() async {
        guard !isAuthorizing else { return }
        isAuthorizing = true
        defer {
            isAuthorizing = false
            let wedged = inProcessDriver.isSessionWedged
            if wedged != automationSessionWedged {
                automationSessionWedged = wedged
            }
        }
        do {
            _ = try await inProcessDriver.authorizeAutomationMode(timeout: T3InProcessAutomationDriver.interactiveAuthTimeout)
            wdaAuthLapsed = false
            if bannerMessage == lastControlAuthError {
                bannerMessage = nil
            }
            lastControlAuthError = nil
        } catch {
            let nsErr = error as NSError
            let isWedged = inProcessDriver.isSessionWedged
                || (nsErr.domain == T3InProcessAutomationDriver.errorDomain && nsErr.code == T3InProcessAutomationDriver.sessionWedgedErrorCode)
            if isWedged {
                automationSessionWedged = true
                lastControlAuthError = Self.wedgedBannerMessage
                bannerMessage = Self.wedgedBannerMessage
            } else {
                let msg = Self.formatAuthError(error)
                lastControlAuthError = msg
                bannerMessage = msg
            }
        }
        if isSessionActive {
            core.notifyHealthChange()
        }
        status = core.statusSnapshot()
        updatePresentation()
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
            let sig = "\(path.status)|\(ifaceSig)"
            let label = Self.describePath(path)

            let hadPrevious = !lastPathSig.isEmpty
            let changed = lastPathSig != sig || lastIfaceSig != ifaceSig
            lastPathSig = sig
            lastIfaceSig = ifaceSig
            let cameBack = hadPrevious && changed && path.status == .satisfied
            if cameBack {
                coreRef.notifyNetworkChange()
            }

            Task { @MainActor [weak self] in
                self?.networkSummary = label
                if cameBack {
                    self?.lastRefreshAttempt = .distantPast
                    self?.refreshFailures = 0
                    self?.settleAttempt = 0
                }
                self?.refresh()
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

    // MARK: Events

    /// Drains whatever the WDA server saw since the last visit.
    private func handleActivity() {
        let sawFinishedRequest = inbox.drain()
        guard isSessionActive else { return }
        refresh()
        // The gateway reports what follows an action only after it has our response.
        if sawFinishedRequest { wake(.followUp, after: 1) }
    }

    private func wake(_ kind: Wake, after delay: TimeInterval) {
        wake(kind, at: Date().addingTimeInterval(max(0.05, delay)))
    }

    private func wake(_ kind: Wake, at date: Date?) {
        guard isSessionActive else { return }
        wakes[kind] = date
        armWakeTimer()
    }

    private func armWakeTimer() {
        guard let next = wakes.values.min() else { return }
        let timer: DispatchSourceTimer
        if let wakeTimer {
            timer = wakeTimer
        } else {
            timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.wakeTimerFired() }
            }
            timer.activate()
            wakeTimer = timer
        }
        timer.schedule(wallDeadline: .now() + max(0.05, next.timeIntervalSinceNow), leeway: .milliseconds(50))
    }

    private func wakeTimerFired() {
        // Within the timer's leeway counts as due.
        let now = Date().addingTimeInterval(0.05)
        wakes = wakes.filter { $0.value > now }
        refresh()
        armWakeTimer()
    }

    private func cancelWakes() {
        wakeTimer?.cancel()
        wakeTimer = nil
        wakes = [:]
        settleAttempt = 0
    }

    /// Schedules the next look, for the few things that change without an event.
    private func planWakes() {
        guard isSessionActive else { return }
        wake(.coreSilence, after: Self.coreSilenceLimit)

        if let authPausedAt {
            wake(.auth, at: authPausedAt.addingTimeInterval(Self.authPauseLimit + 0.5))
        } else {
            // Once overdue, retries ride on the core's check-ins.
            wake(.auth, at: authSession.map(\.refreshDueDate).flatMap { $0 > Date() ? $0 : nil })
        }

        switch status.parsedState {
        case .connecting, .mountingDDI, .launchingWDA, .idle, .reconnecting, .authExpired:
            guard wakes[.settle] == nil, settleAttempt < Self.settleDelays.count else { return }
            wake(.settle, after: Self.settleDelays[settleAttempt])
            settleAttempt += 1
        default:
            wake(.settle, at: nil)
            settleAttempt = 0
        }
    }

    /// Reads the core once and brings everything in line with it. Runs only when something happened.
    private func refresh() {
        guard isSessionActive else { return }
        // Stopping mid-way clears every wake, and `planWakes` then has nothing to do.
        defer { planWakes() }
        audioKeepAlive.ensureRunning()
        var next = core.statusSnapshot()
        // Nothing shows uptime, so its ticking must not redraw the UI.
        next.uptimeSec = status.uptimeSec
        if next != status { status = next }
        trackBroadcast()

        if let authPausedAt {
            if Date().timeIntervalSince(authPausedAt) > Self.authPauseLimit {
                stopSession()
            } else {
                updatePresentation()
            }
            return
        }

        let pastStartupGrace = sessionStartedAt.map { Date().timeIntervalSince($0) > 2 } ?? true
        if status.wsConnected { refreshFailures = 0 }
        let rejected = status.parsedState == .authExpired
            || (!status.wsConnected && Self.isTokenRejection(status.lastError))

        if !rejected && (status.parsedState == .error || (status.parsedState == .idle && pastStartupGrace)) {
            let reason = status.lastError
            stopSession()
            bannerMessage = reason
            return
        }
        maintainAuth(rejected: rejected)
        updatePresentation()
    }

    /// Frames stop on a still screen, so capture state decides once frames have been seen.
    private func trackBroadcast() {
        guard core.usesRealRustCore else { return }
        if status.framesSent != lastFramesSent {
            lastFramesSent = status.framesSent
            lastFrameAt = Date()
        }
        guard let lastFrameAt, let sessionStartedAt, lastFrameAt >= sessionStartedAt else {
            if broadcastLive { broadcastLive = false }
            return
        }
        let live = UIScreen.main.isCaptured || Date().timeIntervalSince(lastFrameAt) < 3
        if live != broadcastLive { broadcastLive = live }
    }

    // MARK: Presentation

    private func updatePresentation() {
        updateIdleTimer()
        var didNotifyHealth = false
        let wedged = inProcessDriver.isSessionWedged
        if wedged != automationSessionWedged { automationSessionWedged = wedged }
        if lastWdaAuthorized && !status.wdaAuthorized && !inProcessDriver.isAuthorized {
            wdaAuthLapsed = true
            if isSessionActive {
                core.notifyHealthChange()
                didNotifyHealth = true
            }
        } else if status.wdaAuthorized || inProcessDriver.isAuthorized {
            wdaAuthLapsed = false
        }
        lastWdaAuthorized = status.wdaAuthorized
        agentPhase = resolveAgentPhase()
        let agentSummary = Self.tidy(agentLine(for: agentPhase))
        let nextPhase = covered(agentPhase)
        if nextPhase != phase { phase = nextPhase }
        let previousControl = control
        let nextControl = resolveControl()
        if nextControl != control { control = nextControl }
        if nextControl == .ready {
            if bannerMessage == lastControlAuthError {
                bannerMessage = nil
            }
            lastControlAuthError = nil
        } else if nextControl == .needsAuthorization {
            if previousControl != .needsAuthorization && isSessionActive && !didNotifyHealth {
                core.notifyHealthChange()
            }
            if bannerMessage == nil {
                let driverErr = inProcessDriver.lastAuthError
                let actionable = lastControlAuthError ?? (driverErr.isEmpty ? nil : driverErr)
                if let actionable, !actionable.isEmpty {
                    bannerMessage = actionable
                }
            }
        }
        let nextSummary = nextPhase == agentPhase ? agentSummary : ""
        if nextSummary != summary { summary = nextSummary }

        guard isSessionActive else { return }
        feedback.sync(
            T3BridgeActivityAttributes.ContentState(
                phase: phase,
                summary: summary,
                action: phase == .acting ? status.agentAction : "",
                wdaReady: control == .ready,
                countdown: countdown(for: phase)
            ),
            agentPhase: agentPhase,
            agentSummary: agentSummary,
            event: status.agentEventID
        )
    }

    /// Whatever ends the session first: Auto-Off while asleep, the sign-in lease otherwise.
    private func countdown(for phase: BridgePhase) -> ClosedRange<Date>? {
        if phase == .sleeping, let lockedAt, let autoOffAt, autoOffAt > Date() {
            return lockedAt...autoOffAt
        }
        guard let leaseEndsAt, leaseEndsAt > Date() else { return nil }
        return leaseEndsAt.addingTimeInterval(-leaseDuration)...leaseEndsAt
    }

    /// A pause or lock outranks anything the agent reports, but not a session that needs sign-in.
    private func covered(_ phase: BridgePhase) -> BridgePhase {
        switch phase {
        case .offline, .authExpired: return phase
        default:
            switch gate.snapshot.hold {
            case .locked: return .sleeping
            case .paused: return .paused
            case nil: return phase
            }
        }
    }

    private func resolveAgentPhase() -> BridgePhase {
        if authPausedAt != nil { return .authExpired }
        guard isSessionActive else { return authLapsed ? .authExpired : .offline }

        switch status.parsedState {
        case .reconnecting, .authExpired:
            // A clean Wi-Fi to 5G handoff is over in well under a second; do not flash it.
            let since = reconnectingSince ?? Date()
            reconnectingSince = since
            if Date().timeIntervalSince(since) >= 1 { return .reconnecting }
            return agentPhase == .offline ? .connecting : agentPhase
        case .connecting, .mountingDDI, .launchingWDA, .idle:
            reconnectingSince = nil
            return .connecting
        default:
            reconnectingSince = nil
        }

        switch status.agentState {
        case "cooking": return .cooking
        case "acting": return .acting
        case "needs_user": return .needsUser
        case "done": return .done
        default: return .ready
        }
    }

    private func agentLine(for phase: BridgePhase) -> String {
        switch phase {
        case .cooking, .needsUser, .done:
            return status.agentSummary
        case .acting:
            return status.agentSummary.isEmpty ? status.agentTargetApp : status.agentSummary
        default:
            return ""
        }
    }

    private func resolveControl() -> ControlAccess {
        guard isSessionActive, authPausedAt == nil else { return .off }
        if wdaAuthLapsed {
            return .needsAuthorization
        }
        if inProcessDriver.automationModeEnabled == false && inProcessDriver.automationModeRequiresAuth == true {
            return .needsAuthorization
        }
        if (status.wdaReady && status.wdaAuthorized) || inProcessDriver.isAuthorized { return .ready }
        if (inProcessDriver.hasProbedAuthorization && !inProcessDriver.isAuthorized)
            || !inProcessDriver.lastAuthError.isEmpty
            || lastControlAuthError != nil {
            return .needsAuthorization
        }
        return .waiting
    }

    /// Agent text is untrusted for layout: one line, bounded, no separators.
    private static func tidy(_ text: String) -> String {
        let flat = text
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·•")))
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return flat.count > 80 ? flat.prefix(79).trimmingCharacters(in: .whitespaces) + "…" : flat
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

/// Passively cached device and cruise-control telemetry read from the WDA queue without blocking on main.
private final class DeviceTelemetryCache: @unchecked Sendable {
    private struct Snapshot {
        var batteryLevel: Double = -1.0
        var batteryState: String = "unknown"
        var autoResumeOnUnlock: Bool = true
        var autoStartOnLaunch: Bool = true
        var lockAutoOffSec: Int = LockAutoOff.off.rawValue
        var stealth: Bool = false
    }

    private let lock = NSLock()
    private var current = Snapshot()

    func update(
        batteryLevel: Double,
        batteryState: String,
        autoResumeOnUnlock: Bool,
        autoStartOnLaunch: Bool,
        lockAutoOffSec: Int,
        stealth: Bool
    ) {
        lock.withLock {
            current = Snapshot(
                batteryLevel: batteryLevel,
                batteryState: batteryState,
                autoResumeOnUnlock: autoResumeOnUnlock,
                autoStartOnLaunch: autoStartOnLaunch,
                lockAutoOffSec: lockAutoOffSec,
                stealth: stealth
            )
        }
    }

    func snapshotDictionary() -> [String: Any] {
        let snap = lock.withLock { current }
        let thermalState: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermalState = "nominal"
        case .fair: thermalState = "fair"
        case .serious: thermalState = "serious"
        case .critical: thermalState = "critical"
        @unknown default: thermalState = "nominal"
        }
        return [
            "batteryLevel": snap.batteryLevel,
            "batteryState": snap.batteryState,
            "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "thermalState": thermalState,
            "autoResumeOnUnlock": snap.autoResumeOnUnlock,
            "autoStartOnLaunch": snap.autoStartOnLaunch,
            "lockAutoOffSec": snap.lockAutoOffSec,
            "stealth": snap.stealth
        ]
    }
}

/// Collapses bursts of WDA requests and core status pushes into one main-thread visit.
private final class ActivityInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    private var sawFinishedRequest = false

    /// Returns true when the caller has to schedule the visit.
    func post(_ activity: WDAActivity) -> Bool {
        lock.withLock {
            if activity == .requestFinished { sawFinishedRequest = true }
            defer { pending = true }
            return !pending
        }
    }

    /// Returns true when the caller has to schedule the visit for a core status push.
    func postCoreStatus() -> Bool {
        lock.withLock {
            defer { pending = true }
            return !pending
        }
    }

    /// Returns whether an agent request finished since the last visit.
    func drain() -> Bool {
        lock.withLock {
            defer {
                pending = false
                sawFinishedRequest = false
            }
            return sawFinishedRequest
        }
    }
}
