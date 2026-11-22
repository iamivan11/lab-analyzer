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

    private func importDoc(
        into store: DocumentStore, named name: String = "pd-\(UUID().uuidString).pdf"
    ) throws -> DocumentFile {
        let src = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try Data("x".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        return try #require(store.importFiles([src]).first)
    }

    private func parse(
        _ file: DocumentFile, into store: DocumentStore, text: String? = nil
    ) async throws {
        let parser = ParseController(documents: store)
        let text = text ?? markdown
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

    @Test func sameStemDocsParseAndDeleteIndependently() async throws {
        let store = DocumentStore()
        defer { store.deleteAll() }
        let stem = "pd-\(UUID().uuidString)"
        let pdf = try importDoc(into: store, named: "\(stem).pdf")
        let png = try importDoc(into: store, named: "\(stem).png")

        try await parse(pdf, into: store, text: "pdf text")
        try await parse(png, into: store, text: "png text")

        #expect(Dictionary(uniqueKeysWithValues: store.parsedDocuments.map { ($0.name, $0.text) })
                == [pdf.name: "pdf text", png.name: "png text"])

        store.delete(pdf)

        #expect(store.parsedDocuments.map(\.name) == [png.name])
        #expect(!FileManager.default.fileExists(atPath: AppPaths.parsedMarkdownURL(forDocument: pdf.name).path))
        #expect(FileManager.default.fileExists(atPath: AppPaths.parsedMarkdownURL(forDocument: png.name).path))
    }

    @Test func deleteDuringParseLeavesNoEntryAndNoOrphan() async throws {
        let store = DocumentStore()
        defer { store.deleteAll() }
        let file = try importDoc(into: store)
        let parser = ParseController(documents: store)
        let text = markdown
        parser.parseOverride = { file, _ in
            store.delete(file)  // the user deletes the document while it is parsing
            return (text, ("2024-01-01", "Blood"))
        }
        parser.enqueue([file], baseURL: URL(string: "http://127.0.0.1:1")!, gate: LLMGate())
        for _ in 0..<250 where parser.isBusy { try await Task.sleep(nanoseconds: 20_000_000) }

        #expect(store.parsedDocuments.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: AppPaths.parsedMarkdownURL(forDocument: file.name).path))
        #expect(!FileManager.default.fileExists(atPath: AppPaths.parsedMetaURL(forDocument: file.name).path))
    }
}
