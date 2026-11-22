//
//  ParseController.swift
//  Lab Analyzer
//
//  Drives document parsing: runs DocumentParser against the loaded vision
//  model, tracks per-document progress, and writes the resulting markdown
//  to parsing_output/<file name>.md. One parse at a time — llama-server holds a
//  single slot.
//

import Foundation
import SwiftUI

@MainActor
@Observable
final class ParseController {
    enum State: Equatable {
        case idle
        case parsing(done: Int, total: Int)
        case failed(String)
    }

    /// Per-document parse state, keyed by file name.
    private(set) var states: [String: State] = [:]
    /// Batch progress while a queue of uploads is being parsed.
    private(set) var batchTotal = 0
    private(set) var batchDone = 0
    private(set) var currentName: String?

    private var queue: [DocumentFile] = []
    private var task: Task<Void, Never>?
    /// Runs once when a batch ends with at least one newly parsed document.
    /// The vision model is still loaded then, so indexing overlaps it on GPU
    /// and memory: accepted, so chat finds the documents already indexed.
    private var onFinished: (@MainActor () -> Void)?
    /// Test seam: replaces the vision-model parse + metadata extraction.
    var parseOverride: ((DocumentFile, URL) async throws
        -> (markdown: String, meta: (reportDate: String, reportType: String)))?

    /// Owner of the parsed-document cache; told when a parsed file is written.
    private let documents: DocumentStore

    init(documents: DocumentStore) { self.documents = documents }

    var isBusy: Bool { task != nil }

    func state(for file: DocumentFile) -> State {
        states[file.name] ?? .idle
    }

    /// True once parsing_output/<file name>.md exists.
    func isParsed(_ file: DocumentFile) -> Bool {
        FileManager.default.fileExists(atPath: AppPaths.parsedMarkdownURL(forDocument: file.name).path)
    }

    func isFailed(_ file: DocumentFile) -> Bool {
        if case .failed = state(for: file) { return true }
        return false
    }

    /// Queue documents for sequential parsing and start the batch if idle.
    /// Mirrors the Python flow where an upload auto-parses each file and the
    /// document appears in the list once its parse completes.
    func enqueue(
        _ files: [DocumentFile], baseURL: URL, gate: LLMGate, retryFailed: Bool = false,
        onFinished: (@MainActor () -> Void)? = nil
    ) {
        // When retrying (e.g. a model just loaded after earlier parses failed
        // against a dead server), clear the failed state so they re-queue.
        if retryFailed {
            for f in files where isFailed(f) { states[f.name] = .idle }
        }
        let toAdd = files.filter { f in
            !isParsed(f) && !isFailed(f)
                && !queue.contains(where: { $0.name == f.name }) && currentName != f.name
        }
        guard !toAdd.isEmpty else { return }
        queue.append(contentsOf: toAdd)
        if let onFinished { self.onFinished = onFinished }
        for f in toAdd { states[f.name] = .parsing(done: 0, total: 0) }
        startIfIdle(baseURL: baseURL, gate: gate)
    }

    private func startIfIdle(baseURL: URL, gate: LLMGate) {
        guard task == nil, !queue.isEmpty else { return }
        guard gate.acquire("indexing") else {
            // The single slot is busy elsewhere; mark queued docs and bail.
            for f in queue { states[f.name] = .failed(Messages.modelBusy) }
            queue.removeAll()
            return
        }
        batchTotal = queue.count
        batchDone = 0
        AppLog.log("PARSE", "batch start: \(queue.count) doc(s) at \(baseURL.absoluteString)")
        task = Task {
            var parsed = 0
            defer {
                task = nil; gate.release()
                batchTotal = 0; batchDone = 0; currentName = nil
                let finished = onFinished
                onFinished = nil
                if parsed > 0 { finished?() }
            }
            while !queue.isEmpty {
                let file = queue.removeFirst()
                currentName = file.name
                states[file.name] = .parsing(done: 0, total: 0)
                do {
                    try Task.checkCancellation()
                    let (markdown, meta): (String, (reportDate: String, reportType: String))
                    if let parseOverride {
                        (markdown, meta) = try await parseOverride(file, baseURL)
                    } else {
                        markdown = try await DocumentParser.parse(
                            fileURL: file.url, baseURL: baseURL
                        ) { done, total in
                            self.states[file.name] = .parsing(done: done, total: total)
                        }
                        meta = try await DocumentParser.extractMetadata(
                            text: markdown, baseURL: baseURL)
                    }
                    try Task.checkCancellation()
                    try save(markdown, meta: meta, for: file)
                    parsed += 1
                    states[file.name] = .idle
                    AppLog.log("PARSE", "\(file.name): ok")
                } catch is CancellationError {
                    states[file.name] = .idle
                    // Drop the rest of the queue on cancel.
                    for f in queue { states[f.name] = .idle }
                    queue.removeAll()
                    break
                } catch {
                    states[file.name] = .failed(error.localizedDescription)
                    AppLog.log("PARSE", "\(file.name): FAILED — \(error.localizedDescription) "
                               + "(server.baseURL still=\(baseURL.absoluteString))")
                }
                batchDone += 1
            }
        }
    }

    func cancel() {
        task?.cancel()
    }

    /// Writes the metadata sidecar, then the markdown — the markdown's
    /// existence is what marks the document parsed, so a failed write leaves
    /// it unparsed rather than half-saved.
    private func save(
        _ markdown: String, meta: (reportDate: String, reportType: String), for file: DocumentFile
    ) throws {
        // Deleted while parsing: write nothing, so no orphan output is left.
        guard FileManager.default.fileExists(atPath: file.url.path) else { return }
        let metaURL = AppPaths.parsedMetaURL(forDocument: file.name)
        let doc = DocMeta(reportDate: meta.reportDate, reportType: meta.reportType)
        guard let data = try? JSONEncoder().encode(doc),
              SecureFile.write(data, to: metaURL),
              SecureFile.writeString(markdown, to: AppPaths.parsedMarkdownURL(forDocument: file.name))
        else {
            try? FileManager.default.removeItem(at: metaURL)
            throw LlamaError.message(
                "Could not save the parsed document. Check free disk space and try again.")
        }
        documents.reloadParsed(file)
    }
}

/// Report metadata sidecar persisted next to the parsed markdown.
struct DocMeta: Codable {
    var reportDate: String
    var reportType: String
}
