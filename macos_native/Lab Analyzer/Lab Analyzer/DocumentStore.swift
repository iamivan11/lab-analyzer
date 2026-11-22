//
//  DocumentStore.swift
//  Lab Analyzer
//
//  Tracks the user's uploaded medical documents on disk under
//  Application Support (documents/). Parsing + indexing arrive in a later
//  iteration; for now this handles import, listing, and deletion.
//

import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct DocumentFile: Identifiable, Hashable {
    let url: URL
    let sizeBytes: Int64
    var id: String { url.path }
    var name: String { url.lastPathComponent }
}

@MainActor
@Observable
final class DocumentStore {
    private(set) var files: [DocumentFile] = []
    /// Parsed markdown + `BiomarkerStore.docHash` per document name. Filled only
    /// by `reloadParsed`, so reads and hashing happen on load, never in a view body.
    private var parsed: [String: (text: String, hash: String)] = [:]
    /// Parsed markdown of each document that has text, in file order.
    var parsedDocuments: [(name: String, text: String)] {
        files.compactMap { file in
            parsed[file.name].map { (file.name, $0.text) }
        }
    }
    /// Content hashes of `parsedDocuments`.
    var parsedHashes: Set<String> {
        Set(files.compactMap { parsed[$0.name]?.hash })
    }
    /// Test seam: counts or replaces disk reads of parsed markdown.
    private let readText: (URL) -> String?

    /// File types the importer accepts — mirrors the Python
    /// SUPPORTED_EXTENSIONS (.pdf, .png, .jpeg, .jpg).
    static let allowedTypes: [UTType] = [.pdf, .png, .jpeg]

    init(readText: @escaping (URL) -> String? = SecureFile.readString) {
        self.readText = readText
        refresh()
    }

    /// List the documents folder and re-read every parsed markdown.
    func refresh() {
        listFiles()
        reloadParsed()
    }

    private func listFiles() {
        let dir = AppPaths.documentsDir
        let keys: Set<URLResourceKey> = [.fileSizeKey]
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: Array(keys)
        )) ?? []
        let exts: Set<String> = ["pdf", "png", "jpeg", "jpg"]
        files = contents
            .filter { exts.contains($0.pathExtension.lowercased()) }
            .map { url in
                let size = (try? url.resourceValues(forKeys: keys).fileSize) ?? 0
                return DocumentFile(url: url, sizeBytes: Int64(size))
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Re-read every parsed markdown. Call on lock/unlock: while locked the
    /// encrypted files fail to read, which drops the plaintext from memory.
    func reloadParsed() {
        parsed = [:]
        files.forEach(load)
    }

    /// Re-read one document's parsed markdown (after it was written). Ignores
    /// documents no longer listed, so a delete during a parse cannot re-add an entry.
    func reloadParsed(_ file: DocumentFile) {
        guard files.contains(where: { $0.name == file.name }) else { return }
        load(file)
    }

    /// A missing or blank file drops the entry.
    private func load(_ file: DocumentFile) {
        let url = AppPaths.parsedMarkdownURL(forDocument: file.name)
        if let text = readText(url), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parsed[file.name] = (text, BiomarkerStore.docHash(text))
        } else {
            parsed[file.name] = nil
        }
    }

    /// Copy picked files into the documents directory. Skips names that
    /// already exist. Returns the documents actually imported.
    @discardableResult
    func importFiles(_ urls: [URL]) -> [DocumentFile] {
        let dir = AppPaths.documentsDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var added: [DocumentFile] = []
        for src in urls {
            let needsAccess = src.startAccessingSecurityScopedResource()
            defer { if needsAccess { src.stopAccessingSecurityScopedResource() } }
            let dest = dir.appendingPathComponent(src.lastPathComponent)
            guard !FileManager.default.fileExists(atPath: dest.path) else { continue }
            // Write through SecureFile so the document is encrypted at rest
            // when password protection is enabled (plain otherwise).
            if let data = try? Data(contentsOf: src), SecureFile.write(data, to: dest) {
                let size = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? data.count
                added.append(DocumentFile(url: dest, sizeBytes: Int64(size)))
            }
        }
        if !added.isEmpty { refresh() }
        return added
    }

    func delete(_ file: DocumentFile) {
        removeArtifacts(for: file)
        parsed[file.name] = nil
        listFiles()
    }

    func deleteAll() {
        for file in files { removeArtifacts(for: file) }
        refresh()
    }

    private func removeArtifacts(for file: DocumentFile) {
        try? FileManager.default.removeItem(at: file.url)
        try? FileManager.default.removeItem(at: AppPaths.parsedMarkdownURL(forDocument: file.name))
        try? FileManager.default.removeItem(at: AppPaths.parsedMetaURL(forDocument: file.name))
    }
}
