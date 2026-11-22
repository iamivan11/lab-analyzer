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

struct IndexedChunk: Codable {
    let source: String
    let text: String
    let vector: [Double]
    var reportDate: String = ""
    var reportType: String = ""
    var chunkIndex: Int = 0

    init(source: String, text: String, vector: [Double],
         reportDate: String = "", reportType: String = "", chunkIndex: Int = 0) {
        self.source = source
        self.text = text
        self.vector = vector
        self.reportDate = reportDate
        self.reportType = reportType
        self.chunkIndex = chunkIndex
    }

    // Custom decoder so an older doc_index.json (without the metadata fields)
    // still decodes — the synthesized one would throw keyNotFound.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(String.self, forKey: .source)
        text = try c.decode(String.self, forKey: .text)
        vector = try c.decode([Double].self, forKey: .vector)
        reportDate = try c.decodeIfPresent(String.self, forKey: .reportDate) ?? ""
        reportType = try c.decodeIfPresent(String.self, forKey: .reportType) ?? ""
        chunkIndex = try c.decodeIfPresent(Int.self, forKey: .chunkIndex) ?? 0
    }
}

@MainActor
@Observable
final class DocumentIndex {
    enum State: Equatable {
        case idle
        case building(done: Int, total: Int)
    }

    private(set) var chunks: [IndexedChunk] = []
    private(set) var state: State = .idle

    /// Source document names currently represented in the index.
    var indexedSources: Set<String> { Set(chunks.map(\.source)) }
    var isEmpty: Bool { chunks.isEmpty }

    private let chunkSize = 500
    private let chunkOverlap = 100
    private let topK = 15

    private var fileURL: URL {
        AppPaths.dataDir.appendingPathComponent("doc_index.json")
    }

    init() {
        if let data = SecureFile.read(fileURL),
           let decoded = try? JSONDecoder().decode([IndexedChunk].self, from: data) {
            chunks = decoded
        }
    }

    func reload() {
        if let data = SecureFile.read(fileURL),
           let decoded = try? JSONDecoder().decode([IndexedChunk].self, from: data) {
            chunks = decoded
        }
    }

    /// Rebuild the whole index from every parsed document on disk, embedding
    /// chunks with the jina model via the Embedder.
    func rebuild(documents: [(name: String, text: String)], embedder: Embedder) async {
        state = .building(done: 0, total: documents.count)
        var built: [IndexedChunk] = []
        for (index, doc) in documents.enumerated() {
            let meta = Self.loadMeta(for: doc.name)
            let texts = Self.chunk(doc.text, size: chunkSize, overlap: chunkOverlap)
            if let vectors = try? await embedder.embed(texts), vectors.count == texts.count {
                for (chunkIndex, pair) in zip(texts, vectors).enumerated() {
                    built.append(IndexedChunk(
                        source: doc.name, text: pair.0, vector: pair.1,
                        reportDate: meta.reportDate, reportType: meta.reportType,
                        chunkIndex: chunkIndex))
                }
            }
            state = .building(done: index + 1, total: documents.count)
        }
        chunks = built
        save()
        state = .idle
    }

    func clear() {
        chunks = []
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Drop all chunks that came from a now-deleted document.
    func removeDocument(_ name: String) {
        let before = chunks.count
        chunks.removeAll { $0.source == name }
        guard chunks.count != before else { return }
        if chunks.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
        } else {
            save()
        }
    }

    /// Most relevant chunks for `query`, best first.
    func retrieve(query: String, embedder: Embedder) async -> [IndexedChunk] {
        guard !chunks.isEmpty, let q = try? await embedder.embed(query), !q.isEmpty else {
            return []
        }
        return chunks
            .map { ($0, EmbeddingService.cosineSimilarity(q, $0.vector)) }
            .sorted { $0.1 > $1.1 }
            .prefix(topK)
            .map(\.0)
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
        for query: String, embedder: Embedder, baseURL: URL, contextSize: Int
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

    private func save() {
        if let data = try? JSONEncoder().encode(chunks) {
            SecureFile.write(data, to: fileURL)
        }
    }

    private static func loadMeta(for documentName: String) -> DocMeta {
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
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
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
