//
//  DocumentIndex.swift
//  Lab Analyzer
//
//  Lightweight on-device vector index over the parsed-document markdown.
//  Chunks each document, embeds the chunks, and retrieves the most
//  similar ones for a chat query — the native stand-in for the Python
//  ChromaDB knowledge base.
//

import Foundation
import SwiftUI

nonisolated struct IndexedChunk: Codable, Sendable {
    let source: String
    let text: String
    /// Unit length, so cosine similarity is a plain dot product. On disk: base64
    /// of packed little-endian Float32 (JSONEncoder's default for `Data`).
    let vector: [Float]
    var reportDate: String = ""
    var reportType: String = ""
    var chunkIndex: Int = 0

    init(source: String, text: String, vector: [Float],
         reportDate: String = "", reportType: String = "", chunkIndex: Int = 0) {
        self.source = source
        self.text = text
        self.vector = vector
        self.reportDate = reportDate
        self.reportType = reportType
        self.chunkIndex = chunkIndex
    }

    private enum CodingKeys: String, CodingKey {
        case source, text, vector, reportDate, reportType, chunkIndex
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(String.self, forKey: .source)
        text = try c.decode(String.self, forKey: .text)
        vector = Self.unpack(try c.decode(Data.self, forKey: .vector))
        reportDate = try c.decode(String.self, forKey: .reportDate)
        reportType = try c.decode(String.self, forKey: .reportType)
        chunkIndex = try c.decode(Int.self, forKey: .chunkIndex)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(source, forKey: .source)
        try c.encode(text, forKey: .text)
        try c.encode(Self.pack(vector), forKey: .vector)
        try c.encode(reportDate, forKey: .reportDate)
        try c.encode(reportType, forKey: .reportType)
        try c.encode(chunkIndex, forKey: .chunkIndex)
    }

    // Memory layout is little-endian on every supported host (arm64, x86_64).
    static func pack(_ vector: [Float]) -> Data {
        vector.withUnsafeBytes { Data($0) }
    }

    static func unpack(_ data: Data) -> [Float] {
        [Float](unsafeUninitializedCapacity: data.count / MemoryLayout<Float>.size) { buffer, count in
            count = data.copyBytes(to: buffer) / MemoryLayout<Float>.size
        }
    }
}

/// What the index needs from the embedding model (a seam for tests).
@MainActor
protocol TextEmbedder: AnyObject {
    func embed(_ texts: [String]) async throws -> [[Double]]
}

extension Embedder: TextEmbedder {}

@MainActor
@Observable
final class DocumentIndex {
    enum State: Equatable {
        case idle
        case building(done: Int, total: Int)
    }

    private(set) var chunks: [IndexedChunk] = [] { didSet { chunksVersion += 1 } }
    // Bumped on every change to `chunks`: a save that encoded an older state drops itself.
    private var chunksVersion = 0
    private(set) var state: State = .idle
    /// Documents whose last embedding failed. Skipped by `sync` (so a chat
    /// send does not re-embed them every time) until an explicit reindex or
    /// a newly parsed document retries them.
    private(set) var failedSources: Set<String> = []

    /// Nemotron-3-Embed-1B is asymmetric: queries and chunks get different prefixes.
    static let queryPrefix = "query: "
    static let documentPrefix = "passage: "

    /// Source document names currently represented in the index.
    var indexedSources: Set<String> { Set(chunks.map(\.source)) }
    var isEmpty: Bool { chunks.isEmpty }

    private let chunkSize = 500
    private let chunkOverlap = 100
    private let topK = 15

    private var fileURL: URL {
        AppPaths.dataDir.appendingPathComponent("doc_index.json")
    }

    // In-flight build, one at a time (parse, chat send and Reindex can overlap).
    private var running: Task<Void, Never>?
    // Bumped by clear(): a build that began earlier must not refill the index.
    private var clearCount = 0
    // removeDocument() sequence number per name. A build drops a document
    // removed after its caller read the document list (even while queued).
    private var removalCount = 0
    private var removedAt: [String: Int] = [:]

    /// Index state at the moment a caller read its document list.
    private struct Snapshot {
        let clearCount: Int
        let removalCount: Int
    }
    private var snapshot: Snapshot { Snapshot(clearCount: clearCount, removalCount: removalCount) }
    private func isRemoved(_ name: String, since at: Snapshot) -> Bool {
        (removedAt[name] ?? 0) > at.removalCount
    }

    init() { reload() }

    /// Loads the saved index in the background. Queued before any build, so a
    /// build never starts from a half-loaded index.
    func reload() {
        let at = snapshot
        Task {
            await serialized {
                guard let data = SecureFile.read(self.fileURL) else { return }
                guard let loaded = await Self.decode(data) else {
                    try? FileManager.default.removeItem(at: self.fileURL)  // stale: the next sync rebuilds it
                    return
                }
                guard self.clearCount == at.clearCount else { return }
                self.chunks = loaded.filter { !self.isRemoved($0.source, since: at) }
                // A delete that arrived while loading found no chunks to drop: persist it now.
                if self.chunks.count != loaded.count { await self.save() }
            }
        }
    }

    /// On-disk form. Vectors only mean something for the embedder that made them.
    nonisolated struct Saved: Codable {
        var embedder = Embedder.modelID
        let chunks: [IndexedChunk]
    }

    // Off the main actor: decoding tens of MB of JSON would freeze the UI.
    // nil for an unreadable file or one from another embedder.
    @concurrent static func decode(_ data: Data) async -> [IndexedChunk]? {
        guard let saved = try? JSONDecoder().decode(Saved.self, from: data),
              saved.embedder == Embedder.modelID else { return nil }
        return saved.chunks
    }

    @concurrent static func encode(_ chunks: [IndexedChunk]) async -> Data? {
        try? JSONEncoder().encode(Saved(chunks: chunks))
    }

    /// Rebuild the whole index from every parsed document, embedding chunks
    /// via the Embedder. Retries failed documents too.
    func rebuild(documents: [(name: String, text: String)], embedder: any TextEmbedder) async {
        let at = snapshot
        await serialized {
            guard self.clearCount == at.clearCount else { return }
            self.chunks = []
            self.failedSources = []
            await self.build(documents, embedder, at, dirty: true)
        }
    }

    /// Embed only the documents missing from the index, skipping those whose
    /// last attempt failed unless `retryFailed`. Returns at once when there is
    /// nothing to embed, and early when the calling task is cancelled.
    func sync(
        documents: [(name: String, text: String)], embedder: any TextEmbedder,
        retryFailed: Bool = false
    ) async {
        let at = snapshot
        let have = indexedSources
        if !retryFailed, documents.allSatisfy({
            have.contains($0.name) || failedSources.contains($0.name)
        }) { return }
        await serialized {
            guard self.clearCount == at.clearCount else { return }
            if retryFailed { self.failedSources = [] }
            await self.build(documents, embedder, at, dirty: false)
        }
    }

    /// Polls until `done()`; false if the calling task is cancelled first.
    /// (Awaiting another task's value cannot be interrupted by cancellation.)
    private func wait(until done: () -> Bool) async -> Bool {
        while !done() {
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return false }
        }
        return true
    }

    /// Runs `work` after any running build. The build outlives a cancelled
    /// caller; the caller just stops waiting.
    private func serialized(_ work: @escaping @MainActor () async -> Void) async {
        guard await wait(until: { running == nil }) else { return }
        let task = Task {
            await work()
            running = nil
        }
        running = task
        _ = await wait(until: { running != task })
    }

    private func build(
        _ documents: [(name: String, text: String)], _ embedder: any TextEmbedder,
        _ at: Snapshot, dirty: Bool
    ) async {
        var dirty = dirty
        let have = indexedSources
        let todo = documents.filter {
            !have.contains($0.name) && !failedSources.contains($0.name)
                && !isRemoved($0.name, since: at)
        }
        defer { state = .idle }
        for (index, doc) in todo.enumerated() {
            state = .building(done: index, total: todo.count)
            guard !isRemoved(doc.name, since: at) else { continue }  // deleted while we worked
            let meta = Self.loadMeta(for: doc.name)
            let texts = Self.chunk(doc.text, size: chunkSize, overlap: chunkOverlap)
            let vectors: [[Double]]?
            do { vectors = try await embedder.embed(texts.map { Self.documentPrefix + $0 }) }
            catch is EmbedderUnavailable { break }  // not this document's fault: stop, mark nothing
            catch { vectors = nil }
            // Cleared or deleted while we awaited: don't bring it back.
            guard clearCount == at.clearCount else { return }
            guard !isRemoved(doc.name, since: at) else { continue }
            if let vectors, vectors.count == texts.count {
                chunks.append(contentsOf: zip(texts, vectors).enumerated().map { i, pair in
                    IndexedChunk(
                        source: doc.name, text: pair.0,
                        vector: EmbeddingService.normalized(pair.1),
                        reportDate: meta.reportDate, reportType: meta.reportType,
                        chunkIndex: i)
                })
                dirty = true
            } else {
                failedSources.insert(doc.name)
            }
        }
        guard clearCount == at.clearCount else { return }
        if dirty { await save() }
    }

    func clear() {
        chunks = []
        failedSources = []
        clearCount += 1
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Drop all chunks that came from a now-deleted document.
    func removeDocument(_ name: String) {
        removalCount += 1
        removedAt[name] = removalCount
        failedSources.remove(name)
        let before = chunks.count
        chunks.removeAll { $0.source == name }
        guard chunks.count != before else { return }
        if chunks.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
        } else {
            // shortcut: encodes on the main actor so the delete is on disk before
            // this returns; deletes are rare, move off-main if it ever shows.
            if let data = try? JSONEncoder().encode(Saved(chunks: chunks)) { SecureFile.write(data, to: fileURL) }
        }
    }

    /// Most relevant chunks for `query`, best first.
    func retrieve(query: String, embedder: any TextEmbedder) async -> [IndexedChunk] {
        guard !chunks.isEmpty,
              let q = (try? await embedder.embed([Self.queryPrefix + query]))?.first, !q.isEmpty
        else { return [] }
        let top = EmbeddingService.topK(
            topK, of: chunks.map(\.vector), for: EmbeddingService.normalized(q))
        return top.map { chunks[$0] }
    }

    /// Compression prompt for retrieved context (ported from the Python
    /// RAG_COMPRESSION_PROMPT).
    private static let compressionPrompt = """
    You compress retrieved medical context before it is sent to the answering model.

    Keep the essential facts exactly:
    - report dates
    - report types
    - test names
    - results
    - flags
    - units
    - reference ranges
    - clinically relevant findings and conclusions

    Remove only unnecessary detail, repetition, and boilerplate.
    Do not invent, rewrite, interpret, or normalize facts.
    Return only the compressed medical context.
    """

    static let separator = "\n\n---\n\n"

    /// Leading `entries` (best first) that fit `budget` tokens, separators
    /// included. The first always stays, even if over budget.
    static func pack(_ entries: [String], budget: Int, tokens: (String) -> Int) -> [String] {
        var packed: [String] = []
        var used = 0
        for entry in entries {
            let cost = tokens(entry) + (packed.isEmpty ? 0 : tokens(separator))
            if !packed.isEmpty, used + cost > budget { break }
            packed.append(entry)
            used += cost
        }
        return packed
    }

    /// A retrieval context block ready to append to the system prompt.
    /// Mirrors the Python pipeline: retrieve → pack chunks within a token
    /// budget (the RAG share of the context window, counted by the server's
    /// tokenizer) → compress the packed context with the LLM before injecting it.
    func context(
        for query: String, embedder: any TextEmbedder, baseURL: URL, contextSize: Int
    ) async -> String {
        let hits = await retrieve(query: query, embedder: embedder)
        guard !hits.isEmpty else { return "" }

        let entries = hits.map { hit in
            var header = "Source: \(hit.source)"
            if !hit.reportDate.isEmpty { header += " | Report date: \(hit.reportDate)" }
            if !hit.reportType.isEmpty { header += " | Report type: \(hit.reportType)" }
            header += " | Chunk index: \(hit.chunkIndex)"
            return "[\(header)]\n\(hit.text)"
        }
        let tokens = await TokenCounter.for(baseURL).measure(entries + [Self.separator])
        let packed = Self.pack(
            entries, budget: ChatService.ragBudget(contextSize: contextSize), tokens: tokens)
        let raw = packed.joined(separator: Self.separator)

        // Compress with the LLM (best-effort; fall back to the raw packing).
        let user = "Question:\n\(query)\n\nRetrieved context:\n\(raw)"
        if let compressed = try? await LLMStream.complete(
            system: Self.compressionPrompt, user: user, baseURL: baseURL, maxTokens: 2048),
           !compressed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Relevant excerpts from the patient's documents:\n\n" + compressed
        }
        return "Relevant excerpts from the patient's documents:\n\n" + raw
    }

    private func save() async {
        let version = chunksVersion
        let key = SecureFile.sessionKey
        guard let data = await Self.encode(chunks), version == chunksVersion,
              SecureFile.sessionKey == key  // locked or re-keyed meanwhile: never write plaintext
        else { return }
        // Encrypt + write stay on the main actor: SecureFile's session key is main-actor state.
        SecureFile.write(data, to: fileURL)
    }

    static func loadMeta(for documentName: String) -> DocMeta {
        guard let data = SecureFile.read(AppPaths.parsedMetaURL(forDocument: documentName)),
              let meta = try? JSONDecoder().decode(DocMeta.self, from: data)
        else { return DocMeta(reportDate: "", reportType: "") }
        return meta
    }

    // MARK: Chunking

    /// Split text into overlapping character windows on whitespace
    /// boundaries — a simple, language-agnostic chunker. Forward-only: each
    /// word is consumed exactly once, so it always terminates (the previous
    /// index-rewind version could loop forever on adjacent over-size tokens).
    /// Overlap is carried as a tail of the just-emitted chunk.
    private static func chunk(_ text: String, size: Int, overlap: Int) -> [String] {
        // Words over `size` are cut, so a chunk stays under size + overlap + 1 characters
        // (far below the embedder's 4096-token input limit).
        let words = text.split(whereSeparator: \.isWhitespace).flatMap { word -> [String] in
            var pieces: [String] = []
            var start = word.startIndex
            while start < word.endIndex {
                let end = word.index(start, offsetBy: size, limitedBy: word.endIndex) ?? word.endIndex
                pieces.append(String(word[start..<end]))
                start = end
            }
            return pieces
        }
        guard !words.isEmpty else { return [] }
        var chunks: [String] = []
        var current: [String] = []
        var currentLen = 0

        func length(_ ws: [String]) -> Int {
            ws.isEmpty ? 0 : ws.reduce(0) { $0 + $1.count } + (ws.count - 1)
        }

        for word in words {
            let addition = word.count + (current.isEmpty ? 0 : 1)
            if !current.isEmpty, currentLen + addition > size {
                chunks.append(current.joined(separator: " "))
                // Carry an overlap-sized tail into the next chunk.
                var tail: [String] = []
                for w in current.reversed() {
                    if length(tail) + w.count + 1 > overlap { break }
                    tail.insert(w, at: 0)
                }
                current = tail
                currentLen = length(current)
            }
            current.append(word)
            currentLen = length(current)
        }
        if !current.isEmpty { chunks.append(current.joined(separator: " ")) }
        return chunks
    }
}
