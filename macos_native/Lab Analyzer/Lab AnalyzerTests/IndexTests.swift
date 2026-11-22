//
//  IndexTests.swift
//  Lab AnalyzerTests
//
//  DocumentIndex build behaviour (delete/clear mid-build, failed documents,
//  prompt prefixes, embedder id on disk) and parse-time indexing, with a fake embedder.
//

import Foundation
import Testing
@testable import Lab_Analyzer

@MainActor
private final class FakeEmbedder: TextEmbedder {
    var calls: [[String]] = []
    var failWhenContaining: String?
    var unavailableWhenContaining: String?
    var delayNanos: UInt64 = 0

    func embed(_ texts: [String]) async throws -> [[Double]] {
        calls.append(texts)
        if delayNanos > 0 { try await Task.sleep(nanoseconds: delayNanos) }
        if let marker = unavailableWhenContaining, texts.contains(where: { $0.contains(marker) }) {
            throw EmbedderUnavailable(reason: "server down")
        }
        if let marker = failWhenContaining, texts.contains(where: { $0.contains(marker) }) {
            throw LlamaError.message("embed failed")
        }
        return texts.map { [Double($0.count), 1] }
    }
}

/// Returns a fixed vector per text (prefix stripped).
@MainActor
private final class TableEmbedder: TextEmbedder {
    var table: [String: [Double]] = [:]
    func embed(_ texts: [String]) async throws -> [[Double]] {
        texts.map { table[String($0.drop { $0 != " " }.dropFirst())] ?? [0] }
    }
}

private typealias Doc = (name: String, text: String)

@Suite(.serialized) @MainActor
struct IndexTests {
    private func freshIndex() throws -> DocumentIndex {
        // doc_index.json lives in the data dir: never touch the real one.
        try #require(!AppPaths.dataDir.path.contains("Application Support"))
        let index = DocumentIndex()
        index.clear()
        return index
    }

    private let a: Doc = ("a.pdf", "alpha text")
    private let b: Doc = ("b.pdf", "beta text")

    private var indexFile: URL { AppPaths.dataDir.appendingPathComponent("doc_index.json") }

    private func waitForFirstCall(_ fake: FakeEmbedder) async throws {
        while fake.calls.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    @Test func deleteDuringRebuildDoesNotResurrectTheDocument() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        fake.delayNanos = 150_000_000
        let build = Task { await index.rebuild(documents: [a, b], embedder: fake) }
        try await waitForFirstCall(fake)  // a is embedding
        index.removeDocument(a.name)
        await build.value
        #expect(index.indexedSources == [b.name])

        // Added again afterwards (same name): the next sync indexes it.
        await index.sync(documents: [a, b], embedder: fake)
        #expect(index.indexedSources == [a.name, b.name])
    }

    @Test func deleteWhileQueuedIsNotEmbedded() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        fake.delayNanos = 150_000_000
        let first = Task { await index.sync(documents: [a], embedder: fake) }
        try await waitForFirstCall(fake)
        let queued = Task { await index.sync(documents: [b], embedder: fake) }
        try await Task.sleep(nanoseconds: 30_000_000)  // queued behind `first`
        index.removeDocument(b.name)
        await first.value
        await queued.value
        #expect(index.indexedSources == [a.name])
        #expect(fake.calls.count == 1)  // beta was never embedded
    }

    @Test func queuedBuildAfterClearSavesNothing() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        fake.delayNanos = 150_000_000
        let first = Task { await index.sync(documents: [a], embedder: fake) }
        try await waitForFirstCall(fake)
        let queued = Task { await index.sync(documents: [b], embedder: fake) }
        try await Task.sleep(nanoseconds: 30_000_000)
        index.clear()
        await first.value
        await queued.value
        #expect(index.isEmpty)
        #expect(fake.calls.count == 1)
        #expect(SecureFile.read(indexFile) == nil)
    }

    @Test func embedderDownStopsTheBuildAndMarksNothingFailed() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        let down: Doc = ("down.pdf", "DOWN text")
        fake.unavailableWhenContaining = "DOWN"
        await index.sync(documents: [a, down, b], embedder: fake)
        #expect(index.indexedSources == [a.name])  // stopped at `down`, b not tried
        #expect(index.failedSources.isEmpty)

        fake.unavailableWhenContaining = nil  // server is back: the next send finishes the job
        await index.sync(documents: [a, down, b], embedder: fake)
        #expect(index.indexedSources == [a.name, down.name, b.name])
    }

    @Test func cancelledWaiterReturnsWhileTheBuildContinues() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        fake.delayNanos = 400_000_000
        let build = Task { await index.sync(documents: [a], embedder: fake) }
        try await waitForFirstCall(fake)
        let waiter = Task { await index.sync(documents: [b], embedder: fake) }
        try await Task.sleep(nanoseconds: 30_000_000)
        waiter.cancel()
        let start = ContinuousClock.now
        await waiter.value
        #expect(ContinuousClock.now - start < .milliseconds(200))
        await build.value
        #expect(index.indexedSources == [a.name])  // the build was not cancelled
        #expect(fake.calls.count == 1)  // the waiter never embedded
    }

    @Test func nothingMissingDoesNotWaitForARunningBuild() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        await index.sync(documents: [a], embedder: fake)
        fake.delayNanos = 400_000_000
        let build = Task { await index.sync(documents: [a, b], embedder: fake) }
        while fake.calls.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        let start = ContinuousClock.now
        await index.sync(documents: [a], embedder: fake)  // a chat send: a is indexed
        #expect(ContinuousClock.now - start < .milliseconds(100))
        await build.value
    }

    @Test func rebuildWithNothingToEmbedSavesAnEmptyIndex() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        await index.sync(documents: [a], embedder: fake)
        #expect(SecureFile.read(indexFile) != nil)
        await index.rebuild(documents: [], embedder: fake)
        let data = try #require(SecureFile.read(indexFile))
        #expect(try JSONDecoder().decode(DocumentIndex.Saved.self, from: data).chunks.isEmpty)
    }

    @Test func clearDuringRebuildLeavesTheIndexEmpty() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        fake.delayNanos = 150_000_000
        let build = Task { await index.rebuild(documents: [a, b], embedder: fake) }
        try await waitForFirstCall(fake)
        index.clear()
        await build.value
        #expect(index.isEmpty)
        #expect(index.state == .idle)
    }

    @Test func failedDocumentIsNotReembeddedOnEverySend() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        let bad: Doc = ("bad.pdf", "BAD text")
        fake.failWhenContaining = "BAD"

        await index.sync(documents: [a, bad], embedder: fake)
        #expect(index.indexedSources == [a.name])
        #expect(index.failedSources == [bad.name])
        let afterFirst = fake.calls.count

        await index.sync(documents: [a, bad], embedder: fake)  // two more chat sends
        await index.sync(documents: [a, bad], embedder: fake)
        #expect(fake.calls.count == afterFirst)

        await index.sync(documents: [a, bad], embedder: fake, retryFailed: true)  // new parse
        #expect(fake.calls.count == afterFirst + 1)
        await index.rebuild(documents: [a, bad], embedder: fake)  // explicit reindex
        #expect(fake.calls.count == afterFirst + 3)  // a and bad again
    }

    @Test func syncEmbedsOnlyWhatIsMissing() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        await index.sync(documents: [a], embedder: fake)
        await index.sync(documents: [a, b], embedder: fake)
        #expect(fake.calls.count == 2)
        #expect(fake.calls[1].allSatisfy { $0.contains("beta") })
        #expect(index.indexedSources == [a.name, b.name])
    }

    @Test func documentAndQueryCarryThePromptPrefixButStoredTextDoesNot() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        await index.sync(documents: [a], embedder: fake)
        #expect(fake.calls[0] == ["passage: alpha text"])
        #expect(index.chunks.map(\.text) == ["alpha text"])
        _ = await index.retrieve(query: "question", embedder: fake)
        #expect(fake.calls.last == ["query: question"])
    }

    @Test func indexSavedByAnotherEmbedderIsDiscardedAtLoad() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        await index.sync(documents: [a], embedder: FakeEmbedder())
        let other = DocumentIndex.Saved(embedder: "other-embedder", chunks: index.chunks)
        SecureFile.write(try JSONEncoder().encode(other), to: indexFile)

        let reopened = DocumentIndex()
        for _ in 0..<50 where SecureFile.read(indexFile) != nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(reopened.isEmpty)
        #expect(SecureFile.read(indexFile) == nil)
    }

    @Test func lockedIndexFileIsNeverDeletedAtLoad() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let saved = DocumentIndex.Saved(chunks: [IndexedChunk(source: "a.pdf", text: "alpha", vector: [1, 0])])
        SecureFile.sessionKey = Data(repeating: 7, count: 32)  // no await while set: other suites share it
        SecureFile.write(try JSONEncoder().encode(saved), to: indexFile)
        SecureFile.sessionKey = nil
        #expect(SecureFile.read(indexFile) == nil)  // locked: unreadable

        let reopened = DocumentIndex()
        try await Task.sleep(nanoseconds: 300_000_000)  // let its load run
        #expect(FileManager.default.fileExists(atPath: indexFile.path))
        #expect(reopened.isEmpty)
    }

    @Test func embeddingServerGetsPoolingAndMatchingContextFlags() {
        let args = Embedder.serverArguments(model: "m.gguf", port: 1234)
        #expect(args.contains("--embeddings"))
        for pair in [["--pooling", "mean"], ["--ctx-size", "4096"],
                     ["--batch-size", "4096"], ["--ubatch-size", "4096"]] {
            let i = args.firstIndex(of: pair[0])
            #expect(i != nil && args[i! + 1] == pair[1])
        }
    }

    @Test func aWordLongerThanTheChunkSizeIsCut() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        await index.sync(documents: [("long.pdf", String(repeating: "x", count: 2000))], embedder: FakeEmbedder())
        #expect(index.chunks.count == 4)
        #expect(index.chunks.allSatisfy { $0.text.count <= 500 })
    }

    private func savedSources() throws -> [String] {
        let data = try #require(SecureFile.read(indexFile))
        return try JSONDecoder().decode(DocumentIndex.Saved.self, from: data).chunks.map(\.source)
    }

    @Test func deleteIsOnDiskBeforeRemoveDocumentReturns() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        await index.sync(documents: [a, b], embedder: fake)
        index.removeDocument(a.name)
        #expect(try savedSources() == [b.name])  // no waiting: it is already written
    }

    @Test func deleteDuringTheStartupLoadReachesTheDisk() async throws {
        let first = try freshIndex()
        let fake = FakeEmbedder()
        await first.sync(documents: [a, b], embedder: fake)
        defer { first.clear() }

        let reopened = DocumentIndex()  // its load starts after this synchronous test code yields
        reopened.removeDocument(a.name)  // finds no chunks yet: nothing to drop or save
        for _ in 0..<100 where reopened.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(reopened.indexedSources == [b.name])
        for _ in 0..<100 where try savedSources() != [b.name] {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(try savedSources() == [b.name])
    }

    @Test func retrievalMatchesBruteForceCosine() async throws {
        let index = try freshIndex()
        defer { index.clear() }

        var rng = SplitMix64(state: 7)
        func random() -> [Double] { (0..<32).map { _ in Double.random(in: -1...1, using: &rng) } }
        let embedder = TableEmbedder()
        let docs = (0..<200).map { i -> Doc in
            embedder.table["doc \(i)"] = random()
            return ("d\(i).pdf", "doc \(i)")
        }
        let query = random()
        embedder.table["question"] = query
        await index.sync(documents: docs, embedder: embedder)

        func cosine(_ a: [Double], _ b: [Double]) -> Double {
            zip(a, b).map(*).reduce(0, +)
                / (zip(a, a).map(*).reduce(0, +).squareRoot() * zip(b, b).map(*).reduce(0, +).squareRoot())
        }
        let expected = docs
            .sorted { cosine(query, embedder.table[$0.text]!) > cosine(query, embedder.table[$1.text]!) }
            .prefix(15).map(\.name)
        let hits = await index.retrieve(query: "question", embedder: embedder)
        #expect(hits.map(\.source) == Array(expected))
    }

    private func parsedFile() -> DocumentFile {
        let url = URL(fileURLWithPath: "/tmp/idxtest-\(UUID().uuidString).pdf")
        try? Data("x".utf8).write(to: url)  // the parser skips documents deleted mid-parse
        return DocumentFile(url: url, sizeBytes: 0)
    }

    private func waitUntilIdle(_ parser: ParseController) async throws {
        for _ in 0..<250 where parser.isBusy { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    private func removeParsed(_ file: DocumentFile) {
        try? FileManager.default.removeItem(at: file.url)
        try? FileManager.default.removeItem(at: AppPaths.parsedMarkdownURL(forDocument: file.name))
        try? FileManager.default.removeItem(at: AppPaths.parsedMetaURL(forDocument: file.name))
    }

    @Test func finishedParseBatchTriggersIndexing() async throws {
        let index = try freshIndex()
        defer { index.clear() }
        let fake = FakeEmbedder()
        let file = parsedFile()
        defer { removeParsed(file) }
        let parser = ParseController(documents: DocumentStore())
        let markdown = "# Report\nHemoglobin 14 g/dL"
        parser.parseOverride = { _, _ in (markdown, ("2024-01-01", "Blood")) }

        // Same wiring as DocumentsView.indexAfterParse (minus the DocumentStore cache).
        parser.enqueue([file], baseURL: URL(string: "http://127.0.0.1:1")!, gate: LLMGate()) {
            let docs = [(name: file.name, text: markdown)]
            Task { await index.sync(documents: docs, embedder: fake, retryFailed: true) }
        }
        try await waitUntilIdle(parser)
        for _ in 0..<100 where index.indexedSources.isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(index.indexedSources == [file.name])
        #expect(index.chunks.first?.reportType == "Blood")
    }

    @Test func failedParseDoesNotTriggerIndexing() async throws {
        let file = parsedFile()
        defer { removeParsed(file) }
        let parser = ParseController(documents: DocumentStore())
        parser.parseOverride = { _, _ in throw LlamaError.message("parse failed") }
        var fired = 0
        parser.enqueue([file], baseURL: URL(string: "http://127.0.0.1:1")!, gate: LLMGate()) {
            fired += 1
        }
        try await waitUntilIdle(parser)
        #expect(fired == 0)
    }
}
