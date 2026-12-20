import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import Security

nonisolated enum PhoneApproval {
    private typealias Key = SecureEnclave.P256.Signing.PrivateKey

    private static func key(context: LAContext, create: Bool) throws -> Key {
        guard SecureEnclave.isAvailable, let service = Bundle.main.bundleIdentifier else {
            throw FleetFailure.unavailable
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "command-approval-v1",
            kSecAttrSynchronizable as String: false
        ]
        var request = query
        request[kSecReturnData as String] = true
        request[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecSuccess, let handle = result as? Data,
           let key = try? Key(dataRepresentation: handle, authenticationContext: context) {
            return key
        }
        guard create, status == errSecItemNotFound,
              let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                           [.privateKeyUsage, .userPresence], nil),
              let key = try? Key(accessControl: access, authenticationContext: context)
        else { throw FleetFailure.unavailable }

        // Only the Secure Enclave on this iPhone can use this wrapped handle.
        var item = query
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        item[kSecValueData as String] = key.dataRepresentation
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw FleetFailure.unavailable }
        return key
    }

    private static func publicKey(create: Bool) throws -> P256.Signing.PublicKey {
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        return try key(context: context, create: create).publicKey
    }

    private static var exportURL: URL {
        URL.applicationSupportDirectory.appending(path: "drive-approval.pub")
    }

    @concurrent static func identifier() async -> String? {
        let file = exportURL
        guard let metadata = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey,
                                                                .fileProtectionKey, .isExcludedFromBackupKey]),
              metadata.isRegularFile == true,
              metadata.fileProtection == .complete, metadata.isExcludedFromBackup == true,
              let raw = try? publicKey(create: false).x963Representation,
              metadata.fileSize == raw.base64EncodedData().count,
              (try? Data(contentsOf: file)) == raw.base64EncodedData() else { return nil }
        return Data(SHA256.hash(data: raw)).base64EncodedString()
    }

    static func provision() async throws -> String {
        guard !Task.isCancelled else { throw FleetFailure.cancelled }
        let publicKey = try publicKey(create: true)
        let raw = publicKey.x963Representation
        var nonce = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, nonce.count, &nonce) == errSecSuccess else {
            throw FleetFailure.unavailable
        }
        let challenge = Data("Atrium Drive phone enrollment v1\n\(raw.base64EncodedString())\n\(Data(nonce).base64EncodedString())".utf8)
        let proof = try await sign(challenge, reason: "Set up this iPhone to approve vehicle controls.")
        guard let signature = try? P256.Signing.ECDSASignature(derRepresentation: proof),
              publicKey.isValidSignature(signature, for: challenge) else { throw FleetFailure.unavailable }
        guard !Task.isCancelled else { throw FleetFailure.cancelled }

        // Apply both protections before the trusted Mac can see the public key at its final path.
        let folder = URL.applicationSupportDirectory
        var staged = folder.appending(path: UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try raw.base64EncodedData().write(to: staged, options: [.withoutOverwriting, .completeFileProtection])
            defer { try? FileManager.default.removeItem(at: staged) }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try staged.setResourceValues(values)
            try Task.checkCancellation()
            guard rename(staged.path, exportURL.path) == 0, let id = await identifier() else {
                throw FleetFailure.unavailable
            }
            return id
        } catch is CancellationError {
            throw FleetFailure.cancelled
        } catch {
            throw FleetFailure.unavailable
        }
    }

    static func authenticationFailure(_ error: Error) -> FleetFailure {
        if Task.isCancelled || error is CancellationError { return .cancelled }
        if let failure = error as? LAError {
            switch failure.code {
            case .userCancel: return .cancelled
            case .systemCancel, .appCancel, .notInteractive: return .approvalInterrupted
            default: return .approvalFailed
            }
        }
        let failure = error as NSError
        if failure.domain == NSOSStatusErrorDomain {
            if failure.code == Int(errSecUserCanceled) { return .cancelled }
            if failure.code == Int(errSecAuthFailed) { return .approvalFailed }
        }
        return .unavailable
    }

    static func sign(_ message: Data, reason: String) async throws -> Data {
        guard SecureEnclave.isAvailable, !message.isEmpty, !reason.isEmpty else { throw FleetFailure.unavailable }
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        defer { context.invalidate() }
        do {
            try Task.checkCancellation()
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
                throw FleetFailure.approvalFailed
            }
            try Task.checkCancellation()
            // The signing key also enforces user presence with this operation's context.
            let signature = try key(context: context, create: false).signature(for: message)
            try Task.checkCancellation()
            return signature.derRepresentation
        } catch let failure as FleetFailure {
            throw failure
        } catch {
            throw authenticationFailure(error)
        }
    }
}
