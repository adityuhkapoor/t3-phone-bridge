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
            return "Passkey sign-in cancelled"
        case .unauthorized:
            return "Session expired — sign in with Passkey"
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

        let parsed = try Self.parseCallbackURL(callbackURL, fallbackBaseURL: trimmed)
        try save(session: parsed)
        return parsed
    }

    /// Calls `POST /auth/refresh` with the current Bearer JWT for sliding session renewal.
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
        request.setValue("Bearer \(current.jwt)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PasskeyAuthError.sessionFailed("Invalid refresh response")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw PasskeyAuthError.unauthorized
        }
        guard (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let nextJWT = (json["jwt"] as? String) ?? (json["token"] as? String),
              !nextJWT.isEmpty else {
            throw PasskeyAuthError.sessionFailed("Refresh failed (HTTP \(http.statusCode))")
        }

        let wssURL = (json["gateway"] as? String) ?? current.gatewayWSSURL
        let updated = StoredAuthSession(jwt: nextJWT, gatewayWSSURL: wssURL, issuedAt: Date())
        try save(session: updated)
        return updated
    }

    static func parseCallbackURL(_ url: URL, fallbackBaseURL: String) throws -> StoredAuthSession {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw PasskeyAuthError.missingCallbackToken
        }
        let items = components.queryItems ?? []
        let jwt = items.first(where: { $0.name == "jwt" || $0.name == "token" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !jwt.isEmpty else {
            throw PasskeyAuthError.missingCallbackToken
        }

        let providedGateway = items.first(where: { $0.name == "gateway" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let wssURL: String
        if let providedGateway, !providedGateway.isEmpty {
            wssURL = providedGateway
        } else {
            let derived = fallbackBaseURL
                .replacingOccurrences(of: "https://", with: "wss://")
                .replacingOccurrences(of: "http://", with: "ws://")
            wssURL = "\(derived)/ws/bridge"
        }

        return StoredAuthSession(jwt: jwt, gatewayWSSURL: wssURL, issuedAt: Date())
    }

    func loadStoredSession() -> StoredAuthSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(StoredAuthSession.self, from: data)
    }

    func save(session: StoredAuthSession) throws {
        let data = try JSONEncoder().encode(session)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account
        ]
        SecItemDelete(query as CFDictionary)

        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw PasskeyAuthError.sessionFailed("Keychain save failed (\(status))")
        }
    }

    func clearSession() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
