//
//  Crypto.swift
//  Lab Analyzer
//
//  Password-derived encryption primitives, matching the Python security
//  module's scheme: PBKDF2-SHA256 (600k iterations) to derive a key from
//  the password, AES-256-GCM for encryption. A random data key is wrapped
//  by the password key so the password can change without re-encrypting
//  every file.
//

import CommonCrypto
import CryptoKit
import Foundation

enum Crypto {
    static let iterations = 600_000
    static let saltBytes = 16
    static let keyBytes = 32

    /// One AES-GCM ciphertext blob, stored as base64 fields. Layout matches
    /// the Python payload: `ciphertext` is the GCM ciphertext with the
    /// 16-byte tag appended.
    struct Sealed: Codable {
        var nonce: String
        var ciphertext: String
    }

    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        return data
    }

    static func deriveKey(password: String, salt: Data, iterations: Int) -> Data {
        var derived = Data(count: keyBytes)
        let pw = Data(password.utf8)
        let status = derived.withUnsafeMutableBytes { dPtr in
            salt.withUnsafeBytes { sPtr in
                pw.withUnsafeBytes { pPtr in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pPtr.baseAddress, pw.count,
                        sPtr.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        dPtr.bindMemory(to: UInt8.self).baseAddress, keyBytes
                    )
                }
            }
        }
        return status == kCCSuccess ? derived : Data()
    }

    static func encrypt(_ plaintext: Data, key: Data) -> Sealed? {
        guard let sealed = try? AES.GCM.seal(plaintext, using: SymmetricKey(data: key)) else {
            return nil
        }
        let nonce = Data(sealed.nonce)
        let ctWithTag = sealed.ciphertext + sealed.tag
        return Sealed(nonce: nonce.base64EncodedString(),
                      ciphertext: ctWithTag.base64EncodedString())
    }

    static func decrypt(_ sealed: Sealed, key: Data) -> Data? {
        guard let nonceData = Data(base64Encoded: sealed.nonce),
              let ctWithTag = Data(base64Encoded: sealed.ciphertext),
              ctWithTag.count >= 16,
              let nonce = try? AES.GCM.Nonce(data: nonceData)
        else { return nil }
        let tag = ctWithTag.suffix(16)
        let ct = ctWithTag.prefix(ctWithTag.count - 16)
        guard let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag) else {
            return nil
        }
        return try? AES.GCM.open(box, using: SymmetricKey(data: key))
    }
}
