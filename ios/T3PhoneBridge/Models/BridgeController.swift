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
    /// What the person should read right now. Hero ring, Live Activity, and banners all follow it.
    @Published private(set) var phase: BridgePhase = .offline
    @Published private(set) var summary = ""
    @Published private(set) var control: ControlAccess = .off
    @Published private(set) var leaseEndsAt: Date?
    @Published private(set) var isAuthorizing = false
    @Published private(set) var bannerMessage: String?
    @Published private(set) var ddiPresent = false
    @Published private(set) var networkSummary = "Ready"

    let usesRealRustCore: Bool
    let feedback = FeedbackCoordinator()
    private(set) var leaseDuration: TimeInterval = BridgeDefaults.sessionDurationSeconds

    private static let gatewayURLKey = "t3bridge.gatewayBaseURL"
    private static let runnerIDKey = "t3bridge.runnerBundleID"
    private static let profilesKey = "t3bridge.gatewayProfiles"
    /// How long a session waits for a Passkey before it shuts itself down.
    private static let authPauseLimit: TimeInterval = 10 * 60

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
    private var reconnectingSince: Date?
    private var lastFramesSent: UInt64 = 0
    private var lastFrameAt: Date?

    private var refreshTask: Task<StoredAuthSession, Error>?
    private var lastRefreshAttempt = Date.distantPast
    private var lastAuthRefreshCompletedAt: Date?
    private var refreshFailures = 0
    private var refreshRefused = false
    /// The gateway ended our sign-in, as opposed to never having signed in.
    private var authLapsed = false
    private var authPausedAt: Date?
    private var lastControlAuthError: String?

    private init() {
        self.core = BridgeCoreFactory.makeDefault()
        self.usesRealRustCore = core.usesRealRustCore

        let savedGateway = UserDefaults.standard.string(forKey: Self.gatewayURLKey) ?? ""
        self.gatewayBaseURL = savedGateway.isEmpty ? BridgeDefaults.defaultGatewayHTTPS : savedGateway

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
                self.broadcastLive = true
            }
        }
        ingestServer.onBroadcastStopped = { [weak self] in
            Task { @MainActor in
                self?.broadcastLive = false
            }
        }
        inProcessWDA.onPrepareHeal = { [weak self] in
            await self?.prepareForRemoteHeal()
        }
        inProcessWDA.onHealComplete = { [weak self] authorized, errorMessage in
            await self?.finishRemoteHeal(authorized: authorized, errorMessage: errorMessage)
        }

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
    /// Deliberately does NOT call `core.notifyNetworkChange()` so the live WSS stays intact
    /// until the HTTP response is delivered back to the gateway.
    func prepareForRemoteHeal() async {
        audioKeepAlive.ensureRunning()
        if isSessionActive, let current = authSession, current.isExpired() || current.needsRefresh() {
            if let updated = try? await refreshAuth() {
                resume(with: updated)
            }
        }
    }

    func finishRemoteHeal(authorized: Bool, errorMessage: String?) {
        if authorized {
            if bannerMessage == lastControlAuthError {
                bannerMessage = nil
            }
            lastControlAuthError = nil
        } else if let errorMessage, !errorMessage.isEmpty {
            lastControlAuthError = errorMessage
            bannerMessage = errorMessage
        }
        status = core.statusSnapshot()
        updatePresentation()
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

    /// Returns a session good enough to start with, prompting for a Passkey only when the gateway
    /// has actually refused us or there is nothing left to refresh with.
    private func resolveValidAuthSession() async throws -> StoredAuthSession {
        guard let current = authSession else { return try await promptForPasskey() }
        if !current.isExpired() && !current.needsRefresh() { return current }
        do {
            return try await refreshAuth()
        } catch PasskeyAuthError.unauthorized {
            forgetAuth()
            authLapsed = true
            updatePresentation()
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
        let task = Task { @MainActor in
            let result: Result<StoredAuthSession, Error>
            do {
                result = .success(try await authManager.refreshToken(gatewayBaseURLString: baseURL, current: current))
            } catch {
                result = .failure(error)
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

    // MARK: Session

    func startSession() async {
        guard !isBusy else { return }
        if authPausedAt != nil {
            await signInWithPasskey()
            return
        }
        guard !isSessionActive else { return }
        guard !needsGatewaySetup else {
            bannerMessage = "Add a gateway first"
            return
        }
        isBusy = true
        bannerMessage = nil
        defer { isBusy = false }

        do {
            let validAuth = try await resolveValidAuthSession()

            // Without a pairing file the session still runs; control then depends on in-process WDA.
            var pairingPath: String?
            if hasPairingFile {
                let pairingURL = try await pairingStore.unlockAndMaterializePairing()
                pairingPath = pairingURL.path
            }

            // Start in-process WDA server on 127.0.0.1:8100 and authorize UI testing up front.
            // testmanagerd clears automation-enabled on app exit, so a fresh session starts
            // unauthorized until enableAutomationMode runs. Since the user just tapped Start
            // Session in the foreground, attempt authorization once right away (silent <100ms
            // when unlocked/trusted, or Face ID in place) before falling back to .needsAuthorization.
            do {
                try await inProcessDriver.ensureSession()
                if inProcessDriver.isAuthorized {
                    do {
                        _ = try await inProcessDriver.verifyAuthorization()
                    } catch {
                        _ = try await inProcessDriver.authorizeAutomationMode(
                            timeout: T3InProcessAutomationDriver.interactiveAuthTimeout
                        )
                    }
                } else {
                    _ = try await inProcessDriver.authorizeAutomationMode(
                        timeout: T3InProcessAutomationDriver.interactiveAuthTimeout
                    )
                }
                lastControlAuthError = nil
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
            lastFramesSent = core.statusSnapshot().framesSent
            let rc = core.startSession(
                pairingPath: pairingPath,
                ddiDir: ddiPath,
                runnerBundleID: runnerBundleID,
                gatewayWSSURL: validAuth.gatewayWSSURL,
                jwtToken: validAuth.jwt
            )

            guard rc == 0 else {
                stopSession()
                bannerMessage = "Core start failed (\(rc))"
                return
            }

            sessionStartedAt = Date()
            setLease(validAuth)
            startPathMonitor()
            status = core.statusSnapshot()
            feedback.begin(event: status.agentEventID)
            updatePresentation()
            startPolling()
        } catch PasskeyAuthError.cancelled {
            stopSession()
        } catch {
            stopSession()
            bannerMessage = error.localizedDescription
        }
    }

    func stopSession() {
        statusTimer?.invalidate()
        statusTimer = nil
        stopPathMonitor()
        expiryDate = nil
        leaseEndsAt = nil
        sessionStartedAt = nil
        authPausedAt = nil
        reconnectingSince = nil
        refreshFailures = 0
        lastRefreshAttempt = .distantPast
        lastControlAuthError = nil
        broadcastLive = false

        _ = core.stopSession()
        inProcessWDA.stop()
        ingestServer.stop()
        audioKeepAlive.stop()
        pairingStore.wipeTempPairingFile()
        feedback.end()
        status = core.statusSnapshot()
        updatePresentation()
    }

    /// One-tap recovery from error 41: iOS asks for Face ID / passcode, then control turns on in place.
    func authorizeControl() async {
        guard !isAuthorizing else { return }
        isAuthorizing = true
        defer { isAuthorizing = false }
        do {
            _ = try await inProcessDriver.authorizeAutomationMode(timeout: T3InProcessAutomationDriver.interactiveAuthTimeout)
            if bannerMessage == lastControlAuthError {
                bannerMessage = nil
            }
            lastControlAuthError = nil
        } catch {
            let msg = Self.formatAuthError(error)
            lastControlAuthError = msg
            bannerMessage = msg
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
            let sig = "\(path.status)|\(ifaceSig)|\(path.isExpensive)|\(path.isConstrained)"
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
                }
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
        guard isSessionActive else { return }
        audioKeepAlive.ensureRunning()
        let next = core.statusSnapshot()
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
        let nextPhase = resolvePhase()
        if nextPhase != phase { phase = nextPhase }
        let nextControl = resolveControl()
        if nextControl != control { control = nextControl }
        if nextControl == .ready {
            if bannerMessage == lastControlAuthError {
                bannerMessage = nil
            }
            lastControlAuthError = nil
        } else if nextControl == .needsAuthorization, bannerMessage == nil {
            let driverErr = inProcessDriver.lastAuthError
            let actionable = lastControlAuthError ?? (driverErr.isEmpty ? nil : driverErr)
            if let actionable, !actionable.isEmpty {
                bannerMessage = actionable
            }
        }
        let nextSummary = Self.tidy(agentLine(for: nextPhase))
        if nextSummary != summary { summary = nextSummary }

        guard isSessionActive else { return }
        feedback.sync(
            T3BridgeActivityAttributes.ContentState(
                phase: phase,
                summary: summary,
                action: phase == .acting ? status.agentAction : "",
                wdaReady: control == .ready,
                rttMs: status.wsConnected ? status.rttMs : nil,
                sessionEndsAt: leaseEndsAt.flatMap { $0 > Date() ? $0 : nil }
            ),
            event: status.agentEventID
        )
    }

    private func resolvePhase() -> BridgePhase {
        if authPausedAt != nil { return .authExpired }
        guard isSessionActive else { return authLapsed ? .authExpired : .offline }

        switch status.parsedState {
        case .reconnecting, .authExpired:
            // A clean Wi-Fi to 5G handoff is over in well under a second; do not flash it.
            let since = reconnectingSince ?? Date()
            reconnectingSince = since
            if Date().timeIntervalSince(since) >= 1 { return .reconnecting }
            return phase == .offline ? .connecting : phase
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
