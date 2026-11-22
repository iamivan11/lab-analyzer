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
    /// Report shown before the running generation cleared it; restored when
    /// the run is cancelled or truncated, so the saved report stays intact.
    private var previousMarkdown = ""
    private var previousLeftOut = 0

    var hasReport: Bool { !markdown.isEmpty }
    var isGenerating: Bool {
        if case .generating = state { return true }
        return false
    }

    /// Document names reflected in the current report.
    private(set) var usedDocuments: Set<String> = []
    /// Documents the last finished run could not fit into the context window.
    private(set) var leftOut = 0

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

    typealias Doc = (name: String, text: String)
    /// The user message for `existing` report text and the documents to cover.
    typealias Prompt = (_ existing: String, _ documents: [Doc]) -> String

    func generate(
        documents: [Doc], profileContext: String, baseURL: URL, contextSize: Int,
        maxTokens: Int, gate: LLMGate
    ) {
        run(system: HealthReportPrompts.systemPrompt
                + (profileContext.isEmpty ? "" : "\n\n" + profileContext),
            documents: documents, existing: "", previouslyUsed: [],
            prompt: { HealthReportPrompts.userPrompt(documents: $1) },
            baseURL: baseURL, contextSize: contextSize, maxTokens: maxTokens, gate: gate)
    }

    /// Update the existing report with only the documents added since.
    func update(
        newDocuments: [Doc], profileContext: String, baseURL: URL, contextSize: Int,
        maxTokens: Int, gate: LLMGate
    ) {
        guard !markdown.isEmpty, !newDocuments.isEmpty else { return }
        run(system: HealthReportPrompts.systemPrompt
                + (profileContext.isEmpty ? "" : "\n\n" + profileContext),
            documents: newDocuments, existing: markdown, previouslyUsed: usedDocuments,
            prompt: { HealthReportPrompts.updatePrompt(existing: $0, newDocuments: $1) },
            baseURL: baseURL, contextSize: contextSize, maxTokens: maxTokens, gate: gate)
    }

    // MARK: Context budget

    /// What one request sends: the documents that fit, and the output budget.
    struct Plan {
        let user: String
        let output: Int
        let kept: [Doc]
        let leftOut: Int
    }

    /// Sort key YYYYMMDD from a stored "DD/MM/YYYY" report date; nil if unparsable.
    static func dateKey(_ date: String) -> Int? {
        let p = date.split(separator: "/", omittingEmptySubsequences: false)
        guard p.count == 3, p[2].count == 4,
              let d = Int(p[0]), let m = Int(p[1]), let y = Int(p[2]),
              (1...31).contains(d), (1...12).contains(m)
        else { return nil }
        return y * 10_000 + m * 100 + d
    }

    /// Fit the request into the context window: output (16k floor, at most
    /// half the window), then system + prompt (incl. `existing`) + margin;
    /// documents take the rest, newest report date first (undated ones after,
    /// in file order). A document that does not fit is skipped, so older ones
    /// still fill the room. The final prompt is counted once and the oldest
    /// kept document dropped until it fits. nil if not even one document fits.
    /// `dates` hold "DD/MM/YYYY".
    static func plan(
        documents: [Doc], dates: [String: String], existing: String, system: String,
        contextSize: Int, maxTokens: Int, counter: TokenCounter, prompt: Prompt
    ) async -> Plan? {
        let output = min(max(maxTokens, 16384), contextSize / 2)
        let bare = prompt("", [])
        let alone = documents.map { prompt("", [$0]) }
        let full = prompt(existing, [])
        let tokens = await counter.measure([system, bare, full] + alone)
        let limit = contextSize - output - tokens(system) - ChatService.safetyTokens
            - ChatService.templateTokens
        let room = limit - tokens(full)
        let keys = documents.map { dates[$0.name].flatMap(dateKey) }
        let order = documents.indices.sorted { i, j in
            switch (keys[i], keys[j]) {
            case let (a?, b?): return a != b ? a > b : i < j
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return i < j
            }
        }
        var chosen: [Int] = []  // priority order, newest first
        var used = 0
        for i in order {
            let cost = max(1, tokens(alone[i]) - tokens(bare))
            if used + cost > room { continue }
            chosen.append(i)
            used += cost
        }
        while !chosen.isEmpty {
            let kept = chosen.sorted().map { documents[$0] }
            let user = prompt(existing, kept)
            if await counter.measure([user])(user) <= limit {
                return Plan(user: user, output: output, kept: kept,
                            leftOut: documents.count - kept.count)
            }
            chosen.removeLast()
        }
        return nil
    }

    private func run(
        system: String, documents: [Doc], existing: String, previouslyUsed: Set<String>,
        prompt: @escaping Prompt, baseURL: URL, contextSize: Int, maxTokens: Int, gate: LLMGate
    ) {
        guard task == nil else { return }
        guard contextSize > 0 else { state = .failed(Messages.modelNotLoaded); return }
        guard gate.acquire("health report") else {
            state = .failed(Messages.modelBusy); return
        }
        previousMarkdown = markdown
        previousLeftOut = leftOut
        markdown = ""
        leftOut = 0
        state = .generating(tokens: 0)

        task = Task {
            defer { task = nil; gate.release() }
            var tokens = 0
            do {
                let dates = Dictionary(documents.map {
                    ($0.name, DocumentIndex.loadMeta(for: $0.name).reportDate)
                }, uniquingKeysWith: { first, _ in first })
                guard let plan = await Self.plan(
                    documents: documents, dates: dates, existing: existing, system: system,
                    contextSize: contextSize, maxTokens: maxTokens,
                    counter: TokenCounter.for(baseURL), prompt: prompt)
                else {
                    restorePrevious()
                    state = .failed(Messages.healthReportNoRoom)
                    return
                }
                try Task.checkCancellation()
                let reason = try await LLMStream.stream(
                    system: system, user: plan.user, baseURL: baseURL, maxTokens: plan.output,
                    onReset: { markdown = ""; tokens = 0 }
                ) { delta in
                    markdown += delta
                    tokens += 1
                    if tokens % 8 == 0 { state = .generating(tokens: tokens) }
                }
                // Anything but a clean stop (cut off, dropped connection)
                // would replace a complete report with a fragment.
                guard reason == "stop" else {
                    restorePrevious()
                    state = .failed(reason == "length"
                        ? Messages.healthReportTruncated : Messages.healthReportIncomplete)
                    return
                }
                usedDocuments = previouslyUsed.union(plan.kept.map(\.name))
                leftOut = plan.leftOut
                state = .idle
                save()
            } catch is CancellationError {
                restorePrevious()
                state = .idle
            } catch is FriendlyError {
                // Zero-content "length": the model spent its budget on reasoning.
                restorePrevious()
                state = .failed(Messages.healthReportTruncated)
            } catch {
                restorePrevious()
                state = .failed(error.localizedDescription)
            }
        }
    }

    /// Put back the report (and its left-out note) the finished run replaced.
    private func restorePrevious() {
        markdown = previousMarkdown
        leftOut = previousLeftOut
    }

    func cancel() {
        task?.cancel()
    }

    func delete() {
        cancel()
        markdown = ""
        previousMarkdown = ""  // the cancelled run must not restore it
        previousLeftOut = 0
        usedDocuments = []
        leftOut = 0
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
