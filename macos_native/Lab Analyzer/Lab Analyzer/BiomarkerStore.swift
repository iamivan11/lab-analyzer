//
//  BiomarkerStore.swift
//  Lab Analyzer
//
//  Extracts biomarker measurements from parsed documents and aggregates
//  them into per-marker time series for the Trends charts. Cache persisted
//  as biomarkers.json (keyed by source document), mirroring the Python
//  biomarkers store.
//

import CryptoKit
import Foundation
import SwiftUI

/// One document's extracted measurements, keyed by content hash so that
/// re-uploading a same-named file with different content re-extracts.
struct DocEntry: Codable {
    var sourceDoc: String
    var measurements: [Measurement]
}

@MainActor
@Observable
final class BiomarkerStore {
    enum State: Equatable {
        case idle
        case extracting(done: Int, total: Int)
        case failed(String)
    }

    private(set) var state: State = .idle
    /// Non-fatal problem from the last run; the charts stay visible.
    private(set) var warning: String?
    /// Entries keyed by a hash of the parsed document text (not its name).
    private(set) var byDocHash: [String: DocEntry] = [:]
    /// Biomarker names the user hid from the dashboard (persisted).
    private(set) var hidden: Set<String> = []
    private var task: Task<Void, Never>?

    private let hiddenKey = "hidden_biomarkers"

    var isBusy: Bool { task != nil }
    var hasData: Bool { byDocHash.values.contains { !$0.measurements.isEmpty } }

    private var fileURL: URL {
        AppPaths.dataDir.appendingPathComponent("biomarkers.json")
    }

    /// First 16 hex chars of the parsed text's SHA-256 — the cache key.
    static func docHash(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    init() {
        hidden = Set(UserDefaults.standard.stringArray(forKey: hiddenKey) ?? [])
        load()
    }
    func reload() { load() }

    func hide(_ name: String) {
        hidden.insert(name)
        UserDefaults.standard.set(Array(hidden), forKey: hiddenKey)
    }

    func showAll() {
        hidden = []
        UserDefaults.standard.removeObject(forKey: hiddenKey)
    }

    private func load() {
        if let data = SecureFile.read(fileURL),
           let decoded = try? JSONDecoder().decode([String: DocEntry].self, from: data) {
            byDocHash = decoded
        } else {
            byDocHash = [:]
        }
        warning = nil
    }

    // MARK: Extraction

    /// Re-extract all given parsed documents from scratch.
    func generate(documents: [(name: String, text: String)], baseURL: URL, gate: LLMGate) {
        guard !documents.isEmpty else { return }
        run(documents, keeping: [:], baseURL: baseURL, gate: gate)
    }

    /// Extract only documents new since the last run, prune entries for
    /// documents that no longer exist, and merge into the cache.
    func refresh(documents: [(name: String, text: String)], baseURL: URL, gate: LLMGate) {
        let currentHashes = Set(documents.map { Self.docHash($0.text) })
        let newDocs = documents.filter { byDocHash[Self.docHash($0.text)] == nil }
        let removed = byDocHash.keys.filter { !currentHashes.contains($0) }
        guard !newDocs.isEmpty || !removed.isEmpty else { return }
        run(newDocs, keeping: byDocHash.filter { currentHashes.contains($0.key) },
            baseURL: baseURL, gate: gate)
    }

    /// Extract `docs` on top of `keeping`, canonicalize names, then commit and
    /// save. Works on a copy: a cancelled run changes and saves nothing.
    private func run(
        _ docs: [(name: String, text: String)], keeping: [String: DocEntry],
        baseURL: URL, gate: LLMGate
    ) {
        guard task == nil else { return }
        guard gate.acquire("trends extraction") else { state = .failed(Messages.modelBusy); return }
        warning = nil
        state = .extracting(done: 0, total: docs.count)
        task = Task {
            defer { task = nil; gate.release() }
            var result = keeping
            var skipped: [String] = []
            do {
                for (index, doc) in docs.enumerated() {
                    try Task.checkCancellation()
                    let hash = Self.docHash(doc.text)
                    if let entry = try await extractEntry(doc, baseURL: baseURL) {
                        result[hash] = entry
                    } else {
                        skipped.append(hash)
                    }
                    state = .extracting(done: index + 1, total: docs.count)
                }
                result = Self.merge(result, skipped: skipped, previous: byDocHash)
                let canonical = try await canonicalize(result, baseURL: baseURL)
                try Task.checkCancellation()  // a delete/cancel during canonicalize must not commit
                byDocHash = canonical
                save()
                (state, warning) = Self.outcome(
                    failed: skipped.count, total: docs.count, hasData: hasData)
            } catch is CancellationError {
                state = .idle
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    /// A run's entries: the fresh ones plus, for each skipped document, its
    /// previous entry (last good data). Skipped documents are never cached
    /// as empty, so a retry re-extracts them.
    static func merge(
        _ fresh: [String: DocEntry], skipped: [String], previous: [String: DocEntry]
    ) -> [String: DocEntry] {
        var out = fresh
        for hash in skipped { out[hash] = previous[hash] }
        return out
    }

    /// Final state and non-fatal warning of a run. `.failed` only when nothing
    /// is left to show; otherwise the charts stay and a warning explains.
    static func outcome(failed: Int, total: Int, hasData: Bool) -> (state: State, warning: String?) {
        guard failed > 0 else { return (.idle, nil) }
        if failed < total {
            return (.idle, "\(failed) of \(total) documents not extracted: "
                + "output cut off or unreadable.")
        }
        if hasData { return (.idle, "No document extracted. Showing previous results.") }
        return (.failed("No document extracted: output cut off or unreadable."), nil)
    }

    /// True when some current document isn't in the cache, or a cached
    /// document was removed — i.e. a Refresh would change something.
    func hasPendingRefresh(documents: [(name: String, text: String)]) -> Bool {
        let currentHashes = Set(documents.map { Self.docHash($0.text) })
        if documents.contains(where: { byDocHash[Self.docHash($0.text)] == nil }) { return true }
        return byDocHash.keys.contains { !currentHashes.contains($0) }
    }

    func cancel() { task?.cancel() }

    func deleteAll() {
        cancel()
        byDocHash = [:]
        state = .idle
        warning = nil
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Drop cache entries that came from a now-deleted document.
    func removeDocument(_ name: String) {
        cancel()  // a running extraction would write the entry back from its snapshot
        warning = nil
        let kept = byDocHash.filter { $0.value.sourceDoc != name }
        guard kept.count != byDocHash.count else { return }
        byDocHash = kept
        if byDocHash.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
        } else {
            save()
        }
    }

    /// Identity of a measurement for canonicalization: (name, panel, unit).
    private struct Identity: Hashable { let name: String; let panel: String; let unit: String }

    /// Second LLM pass: merge synonym/variant/translation names of the same
    /// measurement into one canonical name + panel across all documents.
    /// Mirrors the Python `_canonicalize_measurement_names`.
    /// Best-effort: any failure returns `entries` unchanged; only cancellation
    /// propagates, so a cancelled run saves nothing.
    private func canonicalize(
        _ entries: [String: DocEntry], baseURL: URL
    ) async throws -> [String: DocEntry] {
        // Collect unique identities, assigning stable ids.
        var idToIdentity: [String: Identity] = [:]
        var seen = Set<Identity>()
        var identities: [[String: String]] = []
        for entry in entries.values {
            for m in entry.measurements {
                let name = m.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let panel = m.panel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Other" : m.panel.trimmingCharacters(in: .whitespacesAndNewlines)
                let identity = Identity(name: name, panel: panel,
                                        unit: m.unit.trimmingCharacters(in: .whitespacesAndNewlines))
                guard !seen.contains(identity) else { continue }
                seen.insert(identity)
                let id = "m\(identities.count + 1)"
                idToIdentity[id] = identity
                identities.append(["id": id, "name": identity.name,
                                   "panel": identity.panel, "unit": identity.unit])
            }
        }
        guard identities.count >= 2 else { return entries }

        guard let payload = try? JSONSerialization.data(withJSONObject: identities),
              let userJSON = String(data: payload, encoding: .utf8)
        else { return entries }
        let content: String
        do {
            content = try await LLMStream.complete(
                system: Biomarkers.canonicalizePrompt, user: userJSON,
                baseURL: baseURL, maxTokens: Self.extractionMaxTokens)
        } catch let cancel as CancellationError {
            throw cancel
        } catch {
            return entries
        }

        guard let obj = Self.parseJSONObject(content) else { return entries }

        // Build identity -> (canonicalName, canonicalPanel).
        var mapping: [Identity: (name: String, panel: String)] = [:]
        for (id, identity) in idToIdentity {
            guard let item = obj[id] as? [String: Any] else { continue }
            let cName = (item["canonical_name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cPanel = (item["canonical_panel"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !cName.isEmpty { mapping[identity] = (cName, cPanel) }
        }
        guard !mapping.isEmpty else { return entries }

        // Apply the mapping to a copy.
        var out = entries
        for (hash, entry) in entries {
            var updated = entry.measurements
            for i in updated.indices {
                let m = updated[i]
                let panel = m.panel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Other" : m.panel.trimmingCharacters(in: .whitespacesAndNewlines)
                let identity = Identity(
                    name: m.name.trimmingCharacters(in: .whitespacesAndNewlines),
                    panel: panel,
                    unit: m.unit.trimmingCharacters(in: .whitespacesAndNewlines))
                if let canonical = mapping[identity] {
                    updated[i].name = canonical.name
                    if !canonical.panel.isEmpty { updated[i].panel = canonical.panel }
                }
            }
            out[hash]?.measurements = updated
        }
        return out
    }

    /// Extract the first JSON object from possibly-fenced model output.
    private static func parseJSONObject(_ text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        var depth = 0, inString = false, escape = false
        var end: String.Index?
        var i = start
        while i < text.endIndex {
            let ch = text[i]
            if escape { escape = false }
            else if ch == "\\" { escape = true }
            else if ch == "\"" { inString.toggle() }
            else if !inString {
                if ch == "{" { depth += 1 }
                else if ch == "}" { depth -= 1; if depth == 0 { end = i; break } }
            }
            i = text.index(after: i)
        }
        guard let end else { return nil }
        let slice = String(text[start...end])
        return (try? JSONSerialization.jsonObject(with: Data(slice.utf8))) as? [String: Any]
    }

    /// Output budget for one document's strict-JSON extraction. Long panels
    /// need far more than the chat answer-detail limit; not a user setting.
    static let extractionMaxTokens = 8192

    /// The model's output for a document was truncated or undecodable.
    private struct UnusableOutput: Error {}

    /// nil when the document's output was unusable: skip it, don't cache it.
    /// Other errors (server down, HTTP) still abort the run.
    private func extractEntry(
        _ doc: (name: String, text: String), baseURL: URL
    ) async throws -> DocEntry? {
        do {
            let measurements = try await extract(text: doc.text, baseURL: baseURL)
            return DocEntry(sourceDoc: doc.name, measurements: measurements)
        } catch is UnusableOutput {
            return nil
        }
    }

    private func extract(text: String, baseURL: URL) async throws -> [Measurement] {
        let (content, finishReason) = try await LLMStream.completion(
            system: Biomarkers.extractionPrompt, user: text,
            baseURL: baseURL, maxTokens: Self.extractionMaxTokens, jsonSchema: Biomarkers.schema
        )
        // Throw (rather than return []) on a truncated or unparseable response
        // so a FAILED extraction isn't cached as a successful empty result and
        // permanently suppressed from retry. A genuine `{"measurements": []}`
        // still returns [] and caches correctly.
        guard finishReason == "stop",
              let data = content.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["measurements"],
              JSONSerialization.isValidJSONObject(raw),
              let measurementsData = try? JSONSerialization.data(withJSONObject: raw),
              let measurements = try? JSONDecoder().decode([Measurement].self, from: measurementsData)
        else { throw UnusableOutput() }
        return measurements
    }

    private func save() {
        if let data = try? JSONEncoder().encode(byDocHash) {
            SecureFile.write(data, to: fileURL)
        }
    }

    // MARK: Aggregation

    /// Collapse all cached measurements into per-marker time series,
    /// keeping only markers with at least two distinct dates (a trend).
    func series() -> [BiomarkerSeries] {
        var grouped: [String: [Measurement]] = [:]
        for entry in byDocHash.values {
            for m in entry.measurements { grouped[m.name, default: []].append(m) }
        }

        let out = grouped.compactMap { Self.buildSeries(name: $0.key, measurements: $0.value) }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// One marker's series, or nil without at least two distinct dates.
    static func buildSeries(name: String, measurements: [Measurement]) -> BiomarkerSeries? {
        var points: [SeriesPoint] = []
        var dates = Set<Date>()
        var hidden = 0
        // The unit for this series — the most common one among dated points
        // (deterministic); points in another unit (or with none) are dropped
        // so we never mix scales on one chart.
        let seriesUnit = BiomarkerUnits.seriesUnit(
            name: name,
            reported: measurements.filter { $0.date.flatMap(parseDate) != nil }.map(\.unit))
        let seriesKey = BiomarkerUnits.unitKey(name: name, unit: seriesUnit)
        for m in measurements {
            guard let iso = m.date, let date = parseDate(iso) else { continue }
            // Convert value + reference bounds into the canonical unit.
            let (value, _) = BiomarkerUnits.convert(name: name, value: m.value, unit: m.unit)
            let (refLow, _) = BiomarkerUnits.convert(name: name, value: m.refLow, unit: m.unit)
            let (refHigh, _) = BiomarkerUnits.convert(name: name, value: m.refHigh, unit: m.unit)
            guard let value else { continue }
            guard BiomarkerUnits.unitKey(name: name, unit: m.unit) == seriesKey else { hidden += 1; continue }
            dates.insert(date)
            points.append(SeriesPoint(
                date: date, value: value,
                refLow: refLow, refHigh: refHigh,
                inRange: inRange(value, low: refLow, high: refHigh)
            ))
        }
        guard dates.count >= 2 else { return nil }
        points.sort { $0.date < $1.date }
        // Pick the most common panel deterministically (byDocHash is an
        // unordered dictionary, so `.first` would vary across runs).
        let panelCounts = Dictionary(
            grouping: measurements.map { $0.panel.isEmpty ? "Other" : $0.panel },
            by: { $0 }
        ).mapValues(\.count)
        let panel = panelCounts
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .first?.key ?? "Other"
        return BiomarkerSeries(name: name, panel: panel, unit: seriesUnit, points: points, hiddenPoints: hidden)
    }

    /// One- and two-sided reference-range membership.
    private static func inRange(_ value: Double, low: Double?, high: Double?) -> Bool? {
        switch (low, high) {
        case let (l?, h?): return value >= l && value <= h
        case (nil, let h?): return value <= h
        case (let l?, nil): return value >= l
        default: return nil
        }
    }

    /// Accept ISO plus the common day-first formats the model sometimes
    /// emits (mirrors the Python flexible date parsing).
    private static let dateFormatters: [DateFormatter] = ["yyyy-MM-dd", "dd/MM/yyyy", "dd.MM.yyyy"]
        .map { format in
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = format
            return f
        }

    private static func parseDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for formatter in dateFormatters {
            if let date = formatter.date(from: trimmed) { return date }
        }
        // ISO with a trailing time component, etc.
        return dateFormatters[0].date(from: String(trimmed.prefix(10)))
    }
}
