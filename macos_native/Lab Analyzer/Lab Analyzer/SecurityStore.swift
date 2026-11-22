//
//  SecurityStore.swift
//  Lab Analyzer
//
//  Manages optional password protection. When enabled, a random data key
//  encrypts user files (via SecureFile); that data key is itself wrapped
//  by a PBKDF2 key derived from the password and stored in security.json.
//  Unlocking re-derives the password key, unwraps the data key, and holds
//  it in memory for the session.
//

import Foundation
import SwiftUI

private let verifierBytes = Data("lab-analyzer-password-verifier".utf8)

private struct SecurityFile: Codable {
    var schemaVersion: Int
    var iterations: Int
    var salt: String
    var encryptedDataKey: Crypto.Sealed
    var verifier: Crypto.Sealed

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case iterations
        case salt
        case encryptedDataKey = "encrypted_data_key"
        case verifier
    }
}

@MainActor
@Observable
final class SecurityStore {
    /// True if a password has been set up (security.json exists).
    private(set) var isConfigured: Bool
    /// True while configured but the data key hasn't been unlocked yet.
    private(set) var isLocked: Bool

    /// The session data key; nil when locked or unprotected.
    private(set) var dataKey: Data?

    private var fileURL: URL {
        AppPaths.dataDir.appendingPathComponent("security.json")
    }

    init() {
        let exists = FileManager.default.fileExists(
            atPath: AppPaths.dataDir.appendingPathComponent("security.json").path)
        isConfigured = exists
        isLocked = exists
        dataKey = nil
    }

    // MARK: Unlock

    @discardableResult
    func unlock(password: String) -> Bool {
        guard let file = load(), let key = unwrap(password: password, file: file) else {
            return false
        }
        dataKey = key
        isLocked = false
        SecureFile.sessionKey = key
        return true
    }

    func lock() {
        dataKey = nil
        isLocked = isConfigured
        SecureFile.sessionKey = nil
    }

    // MARK: Enable / change / disable

    /// Turn on protection for the first time. Generates a data key,
    /// encrypts existing files with it, and persists the wrapped key.
    func enable(password: String) throws {
        guard !password.isEmpty else { throw LlamaError.message("Password cannot be empty.") }
        guard !isConfigured else { throw LlamaError.message("Protection is already enabled.") }
        let key = Crypto.randomBytes(Crypto.keyBytes)
        try writeSecurityFile(password: password, dataKey: key)
        dataKey = key
        SecureFile.sessionKey = key
        let failed = SecureFile.encryptExistingFiles()
        if !failed.isEmpty {
            // Roll back so we never leave a half-encrypted, key-bearing store
            // that claims to be protected.
            _ = SecureFile.decryptExistingFiles()
            try? FileManager.default.removeItem(at: fileURL)
            SecureFile.sessionKey = nil
            dataKey = nil
            throw LlamaError.message(
                "Could not encrypt all files; protection was not enabled.")
        }
        isConfigured = true
        isLocked = false
    }

    /// Re-wrap the data key under a new password.
    func changePassword(current: String, new: String) throws {
        guard !new.isEmpty else { throw LlamaError.message("Password cannot be empty.") }
        guard let file = load(), let key = unwrap(password: current, file: file) else {
            throw LlamaError.message("Current password is incorrect.")
        }
        try writeSecurityFile(password: new, dataKey: key)
        dataKey = key
        SecureFile.sessionKey = key
        isLocked = false
    }

    /// Decrypt all files back to plaintext and remove protection.
    func disable(password: String) throws {
        guard let file = load(), let key = unwrap(password: password, file: file) else {
            throw LlamaError.message("Password is incorrect.")
        }
        SecureFile.sessionKey = key
        let failed = SecureFile.decryptExistingFiles()
        guard failed.isEmpty else {
            // CRITICAL: some files didn't revert to plaintext. Keep the key
            // and security.json so they stay recoverable — destroying the key
            // now would lose them forever. Leave protection enabled.
            dataKey = key
            isLocked = false
            throw LlamaError.message(
                "Could not decrypt all files; protection was left enabled. "
                + "Try again or restart the app.")
        }
        try? FileManager.default.removeItem(at: fileURL)
        SecureFile.sessionKey = nil
        dataKey = nil
        isConfigured = false
        isLocked = false
    }

    // MARK: Internals

    private func load() -> SecurityFile? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(SecurityFile.self, from: data)
    }

    private func unwrap(password: String, file: SecurityFile) -> Data? {
        guard let salt = Data(base64Encoded: file.salt) else { return nil }
        let passwordKey = Crypto.deriveKey(
            password: password, salt: salt, iterations: file.iterations)
        // Verify before trusting the unwrapped key.
        guard let check = Crypto.decrypt(file.verifier, key: passwordKey), check == verifierBytes
        else { return nil }
        return Crypto.decrypt(file.encryptedDataKey, key: passwordKey)
    }

    private func writeSecurityFile(password: String, dataKey: Data) throws {
        let salt = Crypto.randomBytes(Crypto.saltBytes)
        let passwordKey = Crypto.deriveKey(
            password: password, salt: salt, iterations: Crypto.iterations)
        guard let wrapped = Crypto.encrypt(dataKey, key: passwordKey),
              let verifier = Crypto.encrypt(verifierBytes, key: passwordKey)
        else { throw LlamaError.message("Could not secure the password.") }

        let file = SecurityFile(
            schemaVersion: 1, iterations: Crypto.iterations,
            salt: salt.base64EncodedString(),
            encryptedDataKey: wrapped, verifier: verifier)
        let data = try JSONEncoder().encode(file)
        try FileManager.default.createDirectory(
            at: AppPaths.dataDir, withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }
}
