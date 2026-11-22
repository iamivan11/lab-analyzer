//
//  ParsedDocsTests.swift
//  Lab AnalyzerTests
//
//  DocumentStore's parsed-document cache: filled when a parse saves, emptied
//  on delete / Clear Everything, and read without touching disk.
//

import Foundation
import Testing
@testable import Lab_Analyzer

// Serialized: deleteAll() wipes the shared documents folder.
@Suite(.serialized) @MainActor
struct ParsedDocsTests {
    private let markdown = "# Report\nHemoglobin 14 g/dL"

    private func importDoc(into store: DocumentStore) throws -> DocumentFile {
        let src = FileManager.default.temporaryDirectory
            .appendingPathComponent("pd-\(UUID().uuidString).pdf")
        try Data("x".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        return try #require(store.importFiles([src]).first)
    }

    private func parse(_ file: DocumentFile, into store: DocumentStore) async throws {
        let parser = ParseController(documents: store)
        let text = markdown
        parser.parseOverride = { _, _ in (text, ("2024-01-01", "Blood")) }
        parser.enqueue([file], baseURL: URL(string: "http://127.0.0.1:1")!, gate: LLMGate())
        for _ in 0..<250 where parser.isBusy { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    @Test func savedParsedDocAppearsInCache() async throws {
        let store = DocumentStore()
        defer { store.deleteAll() }
        let file = try importDoc(into: store)
        #expect(store.parsedDocuments.isEmpty)

        try await parse(file, into: store)

        #expect(store.parsedDocuments.map(\.name) == [file.name])
        #expect(store.parsedDocuments.first?.text == markdown)
        #expect(store.parsedHashes == [BiomarkerStore.docHash(markdown)])
    }

    @Test func deletedDocLeavesCache() async throws {
        let store = DocumentStore()
        defer { store.deleteAll() }
        let file = try importDoc(into: store)
        try await parse(file, into: store)
        #expect(store.parsedDocuments.count == 1)

        store.delete(file)

        #expect(store.parsedDocuments.isEmpty)
        #expect(store.parsedHashes.isEmpty)
    }

    @Test func clearEverythingEmptiesCache() async throws {
        let store = DocumentStore()
        defer { store.deleteAll() }
        try await parse(importDoc(into: store), into: store)
        try await parse(importDoc(into: store), into: store)
        #expect(store.parsedDocuments.count == 2)

        store.deleteAll()  // what Settings > Clear Everything calls

        #expect(store.parsedDocuments.isEmpty)
        #expect(store.parsedHashes.isEmpty)
    }

    @Test func readingCacheDoesNotTouchDisk() async throws {
        var reads = 0
        let store = DocumentStore(readText: { reads += 1; return SecureFile.readString($0) })
        defer { store.deleteAll() }
        try await parse(importDoc(into: store), into: store)
        let afterLoad = reads
        #expect(afterLoad > 0)

        for _ in 0..<100 { _ = store.parsedDocuments; _ = store.parsedHashes }

        #expect(reads == afterLoad)
    }

    @Test func savingOneDocReadsExactlyOneFile() async throws {
        var reads = 0
        let store = DocumentStore(readText: { reads += 1; return SecureFile.readString($0) })
        defer { store.deleteAll() }
        let first = try importDoc(into: store)
        let second = try importDoc(into: store)
        try await parse(first, into: store)
        let before = reads

        try await parse(second, into: store)

        #expect(reads - before == 1)
        #expect(Set(store.parsedDocuments.map(\.name)) == [first.name, second.name])
    }

    @Test func deletingOneDocKeepsTheOthersWithoutReading() async throws {
        var reads = 0
        let store = DocumentStore(readText: { reads += 1; return SecureFile.readString($0) })
        defer { store.deleteAll() }
        let first = try importDoc(into: store)
        let second = try importDoc(into: store)
        try await parse(first, into: store)
        try await parse(second, into: store)
        let before = reads

        store.delete(first)

        #expect(store.parsedDocuments.map(\.name) == [second.name])
        #expect(reads == before)
    }
}
