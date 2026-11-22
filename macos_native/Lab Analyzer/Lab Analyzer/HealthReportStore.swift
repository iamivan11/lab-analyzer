//
//  HealthReportStore.swift
//  Lab Analyzer
//
//  Generates a comprehensive health report from the parsed-document
//  markdown and the patient profile, streaming the model's output.
//  Mirrors the Python health_report: same system prompt and required
//  section structure. Persisted as reports/health_report.md.
//

import Foundation
import SwiftUI

@MainActor
@Observable
final class HealthReportStore {
    enum State: Equatable {
        case idle
        case generating(tokens: Int)
        case failed(String)
    }

    private(set) var markdown: String = ""
    private(set) var state: State = .idle
    private var task: Task<Void, Never>?

    var hasReport: Bool { !markdown.isEmpty }
    var isGenerating: Bool {
        if case .generating = state { return true }
        return false
    }

    /// Document names reflected in the current report.
    private(set) var usedDocuments: Set<String> = []

    private var reportsDir: URL {
        AppPaths.dataDir.appendingPathComponent("reports", isDirectory: true)
    }
    private var fileURL: URL { reportsDir.appendingPathComponent("health_report.md") }
    private var metaURL: URL { reportsDir.appendingPathComponent("health_report.meta.json") }

    init() {
        markdown = Self.sanitized(SecureFile.readString(fileURL))
        usedDocuments = loadMeta()
    }

    func reload() {
        markdown = Self.sanitized(SecureFile.readString(fileURL))
        usedDocuments = loadMeta()
    }

    /// Guard against displaying an encryption envelope as report text — a
    /// file left encrypted by another tool (e.g. the Python app sharing
    /// this data directory) reads back as JSON we can't decrypt, not
    /// markdown. Treat that as "no report".
    private static func sanitized(_ text: String?) -> String {
        guard let text else { return "" }
        let head = text.prefix(200)
        if head.contains("\"ciphertext\"") && head.contains("\"cipher\"") {
            return ""
        }
        return text
    }

    /// Parsed documents not yet reflected in the report.
    func newDocuments(
        among parsed: [(name: String, text: String)]
    ) -> [(name: String, text: String)] {
        parsed.filter { !usedDocuments.contains($0.name) }
    }

    /// Drop a deleted document from the report's used-documents tracking so
    /// Refresh logic and metadata stay consistent.
    func removeDocument(_ name: String) {
        guard usedDocuments.contains(name) else { return }
        usedDocuments.remove(name)
        if markdown.isEmpty {
            try? FileManager.default.removeItem(at: metaURL)
        } else if let data = try? JSONEncoder().encode(Array(usedDocuments).sorted()) {
            SecureFile.write(data, to: metaURL)
        }
    }

    // MARK: Generate / update

    func generate(
        documents: [(name: String, text: String)],
        profileContext: String, baseURL: URL, maxTokens: Int, gate: LLMGate
    ) {
        let system = HealthReportPrompts.systemPrompt
            + (profileContext.isEmpty ? "" : "\n\n" + profileContext)
        let user = HealthReportPrompts.userPrompt(documents: documents)
        run(system: system, user: user, baseURL: baseURL, maxTokens: maxTokens,
            used: Set(documents.map(\.name)), reset: true, gate: gate)
    }

    /// Update the existing report with only the documents added since.
    func update(
        newDocuments: [(name: String, text: String)],
        profileContext: String, baseURL: URL, maxTokens: Int, gate: LLMGate
    ) {
        guard !markdown.isEmpty, !newDocuments.isEmpty else { return }
        let system = HealthReportPrompts.systemPrompt
            + (profileContext.isEmpty ? "" : "\n\n" + profileContext)
        let user = HealthReportPrompts.updatePrompt(existing: markdown, newDocuments: newDocuments)
        let combined = usedDocuments.union(newDocuments.map(\.name))
        run(system: system, user: user, baseURL: baseURL, maxTokens: maxTokens,
            used: combined, reset: true, gate: gate)
    }

    private func run(
        system: String, user: String, baseURL: URL, maxTokens: Int,
        used: Set<String>, reset: Bool, gate: LLMGate
    ) {
        guard task == nil else { return }
        guard gate.acquire("health report") else {
            state = .failed(Messages.modelBusy); return
        }
        if reset { markdown = "" }
        state = .generating(tokens: 0)
        // The report needs room; floor at 16k like the Python version.
        let budget = max(maxTokens, 16384)

        task = Task {
            defer { task = nil; gate.release() }
            var tokens = 0
            do {
                for try await delta in LLMStream.stream(
                    system: system, user: user, baseURL: baseURL, maxTokens: budget
                ) {
                    markdown += delta
                    tokens += 1
                    if tokens % 8 == 0 { state = .generating(tokens: tokens) }
                }
                usedDocuments = used
                state = .idle
                save()
            } catch is CancellationError {
                state = .idle
                if !markdown.isEmpty { save() }
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        task?.cancel()
    }

    func delete() {
        cancel()
        markdown = ""
        usedDocuments = []
        state = .idle
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: metaURL)
    }

    private func save() {
        guard !markdown.isEmpty else { return }
        SecureFile.writeString(markdown, to: fileURL)
        if let data = try? JSONEncoder().encode(Array(usedDocuments).sorted()) {
            SecureFile.write(data, to: metaURL)
        }
    }

    private func loadMeta() -> Set<String> {
        guard let data = SecureFile.read(metaURL),
              let names = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(names)
    }
}
