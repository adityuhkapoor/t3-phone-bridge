import AuthenticationServices
import Foundation
import Security
import UIKit

enum PasskeyAuthError: LocalizedError {
    case invalidGatewayURL
    case sessionFailed(String)
    case missingCallbackToken
    case cancelled
    case unauthorized

    var errorDescription: String? {
        switch self {
        case .invalidGatewayURL:
            return "Invalid gateway URL"
        case .sessionFailed(let msg):
            return msg
        case .missingCallbackToken:
            return "Callback missing jwt or gateway"
        case .cancelled:
            return "Sign-in cancelled"
        case .unauthorized:
            return "Session expired"
        }
    }
}

@MainActor
final class PasskeyAuthManager: NSObject, ASWebAuthenticationPresentationContextProviding {
    private static let service = "dev.t3bridge.app.auth"
    private static let account = "gateway_session"

    private var activeSession: ASWebAuthenticationSession?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        return window ?? ASPresentationAnchor()
    }

    /// Opens the gateway's WebAuthn Passkey sheet in Safari via ASWebAuthenticationSession.
    /// Zero paid entitlements required (no Associated Domains).
    func signIn(gatewayBaseURLString: String) async throws -> StoredAuthSession {
        let trimmed = gatewayBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              components.host?.isEmpty == false else {
            throw PasskeyAuthError.invalidGatewayURL
        }

        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "\(basePath)/auth/passkey"
        components.queryItems = [
            URLQueryItem(name: "redirect", value: "\(BridgeDefaults.callbackScheme)://auth")
        ]

        guard let authURL = components.url else {
            throw PasskeyAuthError.invalidGatewayURL
        }

        let callbackURL: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: authURL,
                callbackURLScheme: BridgeDefaults.callbackScheme
            ) { [weak self] url, error in
                Task { @MainActor in
                    self?.activeSession = nil
                }
                if let error {
                    if let authError = error as? ASWebAuthenticationSessionError,
                       authError.code == .canceledLogin {
                        continuation.resume(throwing: PasskeyAuthError.cancelled)
                    } else {
                        continuation.resume(throwing: PasskeyAuthError.sessionFailed(error.localizedDescription))
                    }
                    return
                }
                guard let url else {
                    continuation.resume(throwing: PasskeyAuthError.missingCallbackToken)
                    return
                }
                continuation.resume(returning: url)
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.activeSession = session

            if !session.start() {
                self.activeSession = nil
                continuation.resume(throwing: PasskeyAuthError.sessionFailed("Unable to launch Safari auth session"))
            }
        }

        return try Self.parseCallbackURL(callbackURL, fallbackBaseURL: trimmed)
    }

    /// Trades the refresh token (or, for gateways without one, the still-valid JWT) for a new session.
    /// Throws `.unauthorized` only when the gateway refuses or nothing usable is left; every other
    /// error is transient and safe to retry. The caller owns persisting the result.
    func refreshToken(gatewayBaseURLString: String, current: StoredAuthSession) async throws -> StoredAuthSession {
        let trimmed = gatewayBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              components.host?.isEmpty == false else {
            throw PasskeyAuthError.invalidGatewayURL
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "\(basePath)/auth/refresh"
        components.queryItems = nil
        guard let refreshURL = components.url else {
            throw PasskeyAuthError.invalidGatewayURL
        }

        var request = URLRequest(url: refreshURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let refresh = current.usableRefreshToken() {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["refresh": refresh])
        } else if !current.isExpired(leeway: 0) {
            request.setValue("Bearer \(current.jwt)", forHTTPHeaderField: "Authorization")
        } else {
            throw PasskeyAuthError.unauthorized
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PasskeyAuthError.sessionFailed("Invalid refresh response")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw PasskeyAuthError.unauthorized
        }
        guard (200..<300).contains(http.statusCode),
              let reply = try? JSONDecoder().decode(RefreshReply.self, from: data),
              let nextJWT = reply.jwt ?? reply.token,
              !nextJWT.isEmpty else {
            throw PasskeyAuthError.sessionFailed("Refresh failed (HTTP \(http.statusCode))")
        }

        let now = Date()
        var next = StoredAuthSession(
            jwt: nextJWT,
            gatewayWSSURL: reply.gateway.flatMap { $0.isEmpty ? nil : $0 } ?? current.gatewayWSSURL,
            issuedAt: now,
            refreshToken: current.refreshToken,
            refreshExpiresAt: current.refreshExpiresAt
        )
        if let rotated = reply.refresh, !rotated.isEmpty {
            next.refreshToken = rotated
            next.refreshExpiresAt = now.addingTimeInterval(
                reply.refreshExpiresInSec ?? BridgeDefaults.refreshTokenLifetimeSeconds
            )
        }
        return next
    }

    private struct RefreshReply: Decodable {
        let jwt: String?
        let token: String?
        let refresh: String?
        let gateway: String?
        let refreshExpiresInSec: TimeInterval?
    }

    static func parseCallbackURL(_ url: URL, fallbackBaseURL: String) throws -> StoredAuthSession {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw PasskeyAuthError.missingCallbackToken
        }
        let items = components.queryItems ?? []
        func value(_ names: String...) -> String? {
            let raw = items.first { names.contains($0.name) }?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return raw?.isEmpty == false ? raw : nil
        }
        guard let jwt = value("jwt", "token") else {
            throw PasskeyAuthError.missingCallbackToken
        }

        let wssURL: String
        if let provided = value("gateway") {
            wssURL = provided
        } else {
            let derived = fallbackBaseURL
                .replacingOccurrences(of: "https://", with: "wss://")
                .replacingOccurrences(of: "http://", with: "ws://")
            wssURL = "\(derived)/ws/bridge"
        }

        let now = Date()
        let refresh = value("refresh")
        return StoredAuthSession(
            jwt: jwt,
            gatewayWSSURL: wssURL,
            issuedAt: now,
            refreshToken: refresh,
            refreshExpiresAt: refresh.map { _ in now.addingTimeInterval(BridgeDefaults.refreshTokenLifetimeSeconds) }
        )
    }

    private static let itemQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account
    ]

    func loadStoredSession() -> StoredAuthSession? {
        var query = Self.itemQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(StoredAuthSession.self, from: data)
    }

    /// Best effort: a Keychain failure must never cost the live session its fresh token.
    /// AfterFirstUnlock, because background refreshes rotate the token while the phone is locked.
    @discardableResult
    func save(session: StoredAuthSession) -> Bool {
        guard let data = try? JSONEncoder().encode(session) else { return false }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(Self.itemQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.itemQuery.merging(attributes) { $1 } as CFDictionary, nil)
        }
        if status != errSecSuccess {
            NSLog("T3BRIDGE auth keychain save failed: %d", status)
        }
        return status == errSecSuccess
    }

    func clearSession() {
        SecItemDelete(Self.itemQuery as CFDictionary)
    }
}
