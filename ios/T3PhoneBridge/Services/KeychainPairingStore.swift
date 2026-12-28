import Foundation
import LocalAuthentication
import Security

enum PairingStoreError: LocalizedError {
    case missingPairingFile
    case biometricDenied(String)
    case keychainFailure(OSStatus)
    case invalidFile

    var errorDescription: String? {
        switch self {
        case .missingPairingFile:
            return "Import a .mobiledevicepairing file first"
        case .biometricDenied(let msg):
            return msg
        case .keychainFailure(let status):
            return "Keychain error (\(status))"
        case .invalidFile:
            return "Selected file is empty or unreadable"
        }
    }
}

final class KeychainPairingStore {
    private static let service = "dev.t3bridge.app.pairing"
    private static let account = "mobiledevicepairing"

    var tempPairingURL: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("t3bridge_active.mobiledevicepairing")
    }

    func hasStoredPairing() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true
        ]
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    func importPairingFile(from url: URL) throws -> Int {
        let didStart = url.startAccessingSecurityScopedResource()
        defer {
            if didStart { url.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else {
            throw PairingStoreError.invalidFile
        }
        try store(data: data)
        return data.count
    }

    func store(data: Data) throws {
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
            throw PairingStoreError.keychainFailure(status)
        }
    }

    func deletePairing() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account
        ]
        SecItemDelete(query as CFDictionary)
        wipeTempPairingFile()
    }

    /// Prompts Face ID (with passcode fallback) via LAContext, reads pairing data from Keychain,
    /// writes it to a temporary sandbox file for libt3bridge_core.a, and returns its path.
    func unlockAndMaterializePairing(reason: String = "Unlock pairing file for remote debug") async throws -> URL {
        guard hasStoredPairing() else {
            throw PairingStoreError.missingPairingFile
        }

        try await authenticateWithBiometrics(reason: reason)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            throw PairingStoreError.keychainFailure(status)
        }

        let target = tempPairingURL
        try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return target
    }

    func wipeTempPairingFile() {
        let target = tempPairingURL
        if FileManager.default.fileExists(atPath: target.path) {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: target.path),
               let size = attrs[.size] as? Int, size > 0 {
                let zeros = Data(repeating: 0, count: min(size, 65536))
                try? zeros.write(to: target, options: .atomic)
            }
            try? FileManager.default.removeItem(at: target)
        }
    }

    private func authenticateWithBiometrics(reason: String) async throws {
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        var authError: NSError?
        let policy: LAPolicy = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError)
            ? .deviceOwnerAuthenticationWithBiometrics
            : .deviceOwnerAuthentication

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            context.evaluatePolicy(policy, localizedReason: reason) { success, error in
                if success {
                    continuation.resume(returning: ())
                } else {
                    let message = error?.localizedDescription ?? "Face ID denied"
                    continuation.resume(throwing: PairingStoreError.biometricDenied(message))
                }
            }
        }
    }
}
