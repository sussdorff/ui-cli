import CryptoKit
import Foundation
import LocalAuthentication
import Security

// File-based macOS Keychain items can be used by a locally signed command-line tool.
// Only a device-bound envelope goes into this item. Secure Enclave key use requires
// user presence independently of the login Keychain's ACL, including in clamshell mode.
struct Credential: Codable, Equatable {
    let target: Target
    // Missing on the original Touch ID-only envelopes. Never silently migrate their ACL.
    private let protection: String?
    let privateKeyRepresentation: Data
    let encapsulatedKey: Data
    let ciphertext: Data

    static let policy = LAPolicy.deviceOwnerAuthentication
    static let policyName = "deviceOwnerAuthentication"
    static let unavailable = "macOS approval requires Secure Enclave and an unlocked desktop " +
        "with a login password. Check ui api status."
    static let upgrade = "The stored key requires Touch ID. Run ui api enroll --key-stdin again to enable Mac password approval."
    var needsReenrollment: Bool { protection != Self.policyName }

    struct Capabilities {
        let secureEnclave: Bool
        let ownerAuthentication: Bool
        let ownerStatus: Int
        let touchID: Bool
        let biometryStatus: Int

        var ready: Bool { secureEnclave && ownerAuthentication }
    }

    static func capabilities() -> Capabilities {
        let owner = LAContext()
        var error: NSError?
        let available = owner.canEvaluatePolicy(policy, error: &error)
        // A closed laptop can report systemCancel for biometrics while allowing its password.
        // Keep this diagnostic on a separate context and out of the approval decision.
        let biometric = LAContext()
        var biometricError: NSError?
        let touchID = biometric.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                                   error: &biometricError) && biometric.biometryType == .touchID
        return Capabilities(secureEnclave: SecureEnclave.isAvailable,
                            ownerAuthentication: available, ownerStatus: error?.code ?? 0,
                            touchID: touchID, biometryStatus: biometricError?.code ?? 0)
    }

    static func authenticate(reason: String) async throws -> LAContext {
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        guard SecureEnclave.isAvailable, context.canEvaluatePolicy(policy, error: nil) else {
            throw Failure(unavailable)
        }
        do {
            guard try await context.evaluatePolicy(policy, localizedReason: reason)
            else { throw Failure("Mac approval declined.") }
            return context
        } catch {
            context.invalidate()
            throw Failure("Mac approval cancelled or unavailable. No change was sent.")
        }
    }

    static func keyAccess() throws -> SecAccessControl {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                [.privateKeyUsage, .userPresence], &error) else {
            throw Failure("Cannot require user presence for the Secure Enclave key.")
        }
        return access
    }

    init(target: Target, secret: String, context: LAContext) throws {
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(
            accessControl: Self.keyAccess(), authenticationContext: context
        )
        var sender = try HPKE.Sender(recipientKey: key.publicKey,
                                     ciphersuite: .P256_SHA256_AES_GCM_256, info: target.binding)
        self.target = target
        protection = Self.policyName
        privateKeyRepresentation = key.dataRepresentation
        encapsulatedKey = sender.encapsulatedKey
        ciphertext = try sender.seal(Data(secret.utf8))
        guard try open(context: context) == secret else {
            throw Failure("Credential validation failed.")
        }
    }

    func open(context: LAContext) throws -> String {
        guard !needsReenrollment else { throw Failure(Self.upgrade) }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(
            dataRepresentation: privateKeyRepresentation, authenticationContext: context
        )
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: .P256_SHA256_AES_GCM_256,
                                           info: target.binding, encapsulatedKey: encapsulatedKey)
        let bytes = try recipient.open(ciphertext)
        guard let secret = String(data: bytes, encoding: .utf8), Self.valid(secret) else {
            throw Failure("Invalid credential.")
        }
        return secret
    }

    static func valid(_ secret: String) -> Bool {
        !secret.isEmpty && secret.utf8.allSatisfy { $0 >= 33 && $0 <= 126 }
    }

    // The descriptor belongs to the caller's private input, never to the JSON command.
    static func readKey(_ file: FileHandle) throws -> String {
        let limit = 4096
        var data = Data()
        while data.count <= limit + 2,
              let chunk = try file.read(upToCount: limit + 3 - data.count), !chunk.isEmpty {
            data.append(chunk)
        }
        if data.last == 10 {
            data.removeLast()
            if data.last == 13 { data.removeLast() }
        }
        guard data.count <= limit, let key = String(data: data, encoding: .utf8), valid(key) else {
            throw Failure("Expected one non-empty local API key on redirected input.")
        }
        return key
    }

    private static let query: Object = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "de.cognovis.ui-cli.network",
        kSecAttrAccount as String: "local-console-v1"
    ]

    static func load() throws -> Credential? {
        var query = Self.query
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &item)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let bytes = item as? Data else {
            throw Failure("Keychain unavailable (\(result)).")
        }
        let record = try JSONDecoder().decode(Self.self, from: bytes)
        let t = record.target
        guard try Target(controller: t.controller, site: t.siteId, pin: t.certificateSHA256) == t
        else { throw Failure("Invalid enrollment record.") }
        return record
    }

    func save(replace: Bool) throws {
        let data = try JSONEncoder().encode(self)
        let changes = [kSecValueData as String: data]
        let result: OSStatus
        if replace {
            result = SecItemUpdate(Self.query as CFDictionary, changes as CFDictionary)
        } else {
            var item = Self.query
            item[kSecValueData as String] = data
            result = SecItemAdd(item as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw Failure("Keychain update failed (\(result)).") }
    }
}
