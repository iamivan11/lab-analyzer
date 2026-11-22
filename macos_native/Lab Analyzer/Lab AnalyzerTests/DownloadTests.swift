//
//  DownloadTests.swift
//  Lab AnalyzerTests
//
//  GGUF download validation, installed-check, and Embedder single-flight.
//  No network: downloads go through a URLProtocol stub.
//

import Foundation
import Testing
@testable import Lab_Analyzer

/// Serves one canned response; set `response` before each download.
private final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var response: (status: Int, headers: [String: String], body: Data) =
        (200, [:], Data())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let r = Self.response
        let http = HTTPURLResponse(
            url: request.url!, statusCode: r.status, httpVersion: "HTTP/1.1", headerFields: r.headers)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: r.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private func gguf(_ bytes: Int) -> Data {
    Data("GGUF".utf8) + Data(count: bytes - 4)
}

@Suite(.serialized)
struct DownloadTests {
    private let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("la-download-\(UUID().uuidString)", isDirectory: true)

    private func dest() throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("m.gguf")
    }

    /// Runs the helper against the stub; returns its error (nil = success).
    private func download(
        status: Int = 200, headers: [String: String]? = nil, body: Data
    ) async throws -> Error? {
        let d = try dest()
        StubProtocol.response = (status, headers ?? ["Content-Length": "\(body.count)"], body)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: cfg)
        return await withCheckedContinuation { cont in
            GGUFFile.download(
                from: URL(string: "https://example.invalid/m.gguf")!, to: d, session: session
            ) { cont.resume(returning: $0) }.resume()
        }
    }

    private func expectNothingLeft() throws {
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(left.isEmpty, "left behind: \(left)")
    }

    @Test func rejectsNon200() async throws {
        let err = try await download(status: 404, body: gguf(2_000))
        #expect(err != nil)
        try expectNothingLeft()
    }

    @Test func rejectsSizeMismatch() async throws {
        let body = gguf(2_000)
        let err = try await download(headers: ["Content-Length": "5000"], body: body)
        #expect(err != nil)
        try expectNothingLeft()
    }

    @Test func rejectsNonGGUF() async throws {
        let err = try await download(body: Data("<html>Not found</html>".utf8))
        #expect(err != nil)
        try expectNothingLeft()
    }

    @Test func acceptsValidGGUF() async throws {
        let body = gguf(2_000)
        let err = try await download(body: body)
        #expect(err == nil)
        #expect(try Data(contentsOf: dir.appendingPathComponent("m.gguf")) == body)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["m.gguf"])
    }

    @Test func isValidNeedsMagicAndSize() throws {
        let d = try dest()
        try Data("<html>error</html>".utf8).write(to: d)
        #expect(!GGUFFile.isValid(d))
        try gguf(GGUFFile.minBytes - 1).write(to: d)
        #expect(!GGUFFile.isValid(d))
        try gguf(GGUFFile.minBytes).write(to: d)
        #expect(GGUFFile.isValid(d))
        try Data(count: GGUFFile.minBytes).write(to: d)
        #expect(!GGUFFile.isValid(d))
    }

    // Corrupt default model: not "installed", yet deletable so it can be replaced.
    @Test func corruptDefaultModelIsNotInstalledButDeletable() throws {
        try #require(!AppPaths.dataDir.path.contains("Application Support"))
        let store = ModelStore()
        let model = try #require(ModelCatalog.model(id: store.defaultID))
        let file = AppPaths.modelFileURL(for: model)
        try #require(!FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: AppPaths.modelDir(for: model)) }
        try Data("<html>error</html>".utf8).write(to: file)

        store.refresh()
        #expect(!store.isInstalled(model))
        #expect(store.canDelete(model))
        try gguf(GGUFFile.minBytes).write(to: file)
        store.refresh()
        #expect(store.isInstalled(model))
        #expect(!store.canDelete(model))
    }

    @Test @MainActor func concurrentEnsureReadyShareOneStartUp() async throws {
        var calls = 0
        let embedder = Embedder(startUp: {
            calls += 1
            try await Task.sleep(nanoseconds: 50_000_000)
            return URL(string: "http://127.0.0.1:1")!
        })
        async let a = embedder.ensureReady()
        async let b = embedder.ensureReady()
        let (x, y) = try await (a, b)
        #expect(calls == 1)
        #expect(x == y)
    }
}
