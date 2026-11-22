//
//  SecureFile.swift
//  Lab Analyzer
//
//  Transparent at-rest encryption for user-data files. When a session key
//  is set (password unlocked), reads/writes are AES-GCM encrypted with a
//  short magic header; otherwise they pass through as plaintext. Stores
//  route their file I/O through here so enabling protection encrypts
//  everything without changing call sites.
//

import CryptoKit
import Foundation

enum SecureFile {
    /// Set after unlock / enable; cleared on lock. nil ⇒ plaintext I/O.
    static var sessionKey: Data?

    private static let magic = Data("LAENC1".utf8)  // 6 bytes

    // MARK: Read / write

    /// Read a file, decrypting if it's an encrypted envelope. Returns nil
    /// if the file is missing or can't be decrypted (e.g. still locked).
    static func read(_ url: URL) -> Data? {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        guard raw.starts(with: magic) else { return raw }  // plaintext
        guard let key = sessionKey else { return nil }
        let combined = raw.dropFirst(magic.count)
        guard let box = try? AES.GCM.SealedBox(combined: combined),
              let plain = try? AES.GCM.open(box, using: SymmetricKey(data: key))
        else { return nil }
        return plain
    }

    static func readString(_ url: URL) -> String? {
        read(url).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Write a file, encrypting when a session key is present. When a key is
    /// set, encryption MUST succeed — we never silently fall back to writing
    /// plaintext (that would leave a "protected" file unencrypted).
    @discardableResult
    static func write(_ data: Data, to url: URL) -> Bool {
        let payload: Data
        if let key = sessionKey {
            guard let sealed = try? AES.GCM.seal(data, using: SymmetricKey(data: key)),
                  let combined = sealed.combined else { return false }
            payload = magic + combined
        } else {
            payload = data
        }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? payload.write(to: url, options: .atomic)) != nil
    }

    @discardableResult
    static func writeString(_ string: String, to url: URL) -> Bool {
        write(Data(string.utf8), to: url)
    }

    // MARK: Bulk conversion

    /// Encrypt every plaintext protected file (called when enabling).
    /// Returns the files that could NOT be encrypted so the caller can abort.
    static func encryptExistingFiles() -> [URL] {
        var failed: [URL] = []
        for url in protectedFiles() {
            guard let raw = try? Data(contentsOf: url), !raw.starts(with: magic) else { continue }
            if !write(raw, to: url) { failed.append(url) }
        }
        return failed
    }

    /// Decrypt every encrypted protected file back to plaintext (called when
    /// disabling). Returns the files that could NOT be reverted — the caller
    /// must keep the key/security.json if this is non-empty, or those files
    /// become permanently unreadable.
    static func decryptExistingFiles() -> [URL] {
        guard let key = sessionKey else { return protectedFiles() }
        var failed: [URL] = []
        for url in protectedFiles() {
            guard let raw = try? Data(contentsOf: url) else { failed.append(url); continue }
            if !raw.starts(with: magic) { continue }  // already plaintext
            let combined = raw.dropFirst(magic.count)
            guard let box = try? AES.GCM.SealedBox(combined: combined),
                  let plain = try? AES.GCM.open(box, using: SymmetricKey(data: key))
            else { failed.append(url); continue }
            if (try? plain.write(to: url, options: .atomic)) == nil { failed.append(url) }
        }
        return failed
    }

    // MARK: Protected set

    /// All user-data files covered by protection: derived text/JSON plus the
    /// raw uploaded document binaries (which the parser loads via SecureFile,
    /// so they can be encrypted at rest).
    static func protectedFiles() -> [URL] {
        let data = AppPaths.dataDir
        var urls: [URL] = [
            data.appendingPathComponent("profile.json"),
            data.appendingPathComponent("biomarkers.json"),
            data.appendingPathComponent("doc_index.json"),
            data.appendingPathComponent("reports/health_report.md"),
            data.appendingPathComponent("reports/health_report.meta.json"),
        ]
        urls += globFiles(in: data.appendingPathComponent("chats"), ext: "json")
        urls += globFiles(in: AppPaths.parsingOutputDir, ext: "md")
        urls += globFiles(in: AppPaths.parsingOutputDir, ext: "json")  // *.meta.json
        urls += allFiles(in: AppPaths.documentsDir)                    // raw uploads
        return urls.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func globFiles(in dir: URL, ext: String) -> [URL] {
        allFiles(in: dir).filter { $0.pathExtension == ext }
    }

    private static func allFiles(in dir: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
    }
}
