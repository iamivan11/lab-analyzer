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
/// `hang` never answers (until cancelled); `delay` answers late.
private final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var response: (status: Int, headers: [String: String], body: Data) =
        (200, [:], Data())
    nonisolated(unsafe) static var hang = false
    nonisolated(unsafe) static var delay = 0.0
    nonisolated(unsafe) static var requests = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.requests += 1
        if Self.hang { return }
        let r = Self.response
        let http = HTTPURLResponse(
            url: request.url!, statusCode: r.status, httpVersion: "HTTP/1.1", headerFields: r.headers)!
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.delay) {
            self.client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: r.body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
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

    private var stubSession: URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: cfg)
    }

    /// Runs the helper against the stub; returns its error (nil = success).
    private func download(
        status: Int = 200, headers: [String: String]? = nil, body: Data
    ) async throws -> Error? {
        let d = try dest()
        StubProtocol.hang = false
        StubProtocol.delay = 0
        StubProtocol.response = (status, headers ?? ["Content-Length": "\(body.count)"], body)
        let session = stubSession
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

    // Compressed responses: the header length is the encoded size, not the file's.
    @Test func skipsSizeCheckWhenContentEncoded() async throws {
        let err = try await download(
            headers: ["Content-Length": "5000", "Content-Encoding": "gzip"], body: gguf(2_000))
        #expect(err == nil)
    }

    // Resumed downloads answer 206: the file size must match the Content-Range total.
    @Test func resumedResponseIsCheckedAgainstContentRangeTotal() async throws {
        let body = gguf(2_000)
        let bad = try await download(
            status: 206, headers: ["Content-Length": "1000", "Content-Range": "bytes 1000-1999/3000"],
            body: body)
        #expect(bad != nil)
        let good = try await download(
            status: 206, headers: ["Content-Length": "1000", "Content-Range": "bytes 1000-1999/2000"],
            body: body)
        #expect(good == nil)
    }

    @Test func keepsResumeDataOnNetworkErrorButNotOnCancel() throws {
        let d = try dest()
        let key = NSURLSessionDownloadTaskResumeData
        let lost = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost,
                           userInfo: [key: Data("r".utf8)])
        let cancelled = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled,
                                userInfo: [key: Data("r".utf8)])
        #expect(GGUFFile.finish(tmp: nil, response: nil, error: cancelled, dest: d) != nil)
        #expect(GGUFFile.takeResumeData(for: d) == nil)
        #expect(GGUFFile.finish(tmp: nil, response: nil, error: lost, dest: d) != nil)
        #expect(GGUFFile.takeResumeData(for: d) == Data("r".utf8))
        #expect(GGUFFile.takeResumeData(for: d) == nil)  // used once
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
        if let mmproj = model.mmprojLocal {  // multimodal models need both files
            try gguf(GGUFFile.minBytes).write(
                to: AppPaths.modelFileURL(for: model, localName: mmproj))
        }
        store.refresh()
        #expect(store.isInstalled(model))
        #expect(!store.canDelete(model))
    }

    // Multimodal: a corrupt projector keeps the model "not installed".
    @Test func multimodalNeedsBothFilesValid() throws {
        try #require(!AppPaths.dataDir.path.contains("Application Support"))
        let store = ModelStore()
        let model = try #require(ModelCatalog.model(id: "medgemma_4b_it"))
        let primary = AppPaths.modelFileURL(for: model)
        let mmproj = AppPaths.modelFileURL(for: model, localName: model.mmprojLocal!)
        try #require(!FileManager.default.fileExists(atPath: primary.path))
        try FileManager.default.createDirectory(
            at: AppPaths.modelDir(for: model), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: AppPaths.modelDir(for: model)) }

        try gguf(GGUFFile.minBytes).write(to: primary)
        try Data("<html>error</html>".utf8).write(to: mmproj)
        store.refresh()
        #expect(!store.isInstalled(model))
        try gguf(GGUFFile.minBytes).write(to: mmproj)
        store.refresh()
        #expect(store.isInstalled(model))
        try FileManager.default.removeItem(at: primary)
        store.refresh()
        #expect(!store.isInstalled(model))
    }

    // Cancel, then restart: the old task's late "cancelled" callback must not
    // abort the new download.
    @Test @MainActor func staleCancelCallbackDoesNotAbortNewDownload() async throws {
        try #require(!AppPaths.dataDir.path.contains("Application Support"))
        let model = try #require(ModelCatalog.model(id: "gpt_oss_20b"))  // text-only: one file
        try #require(!FileManager.default.fileExists(atPath: AppPaths.modelFileURL(for: model).path))
        defer { try? FileManager.default.removeItem(at: AppPaths.modelDir(for: model)) }
        let store = ModelStore()
        let downloader = ModelDownloader(session: stubSession)
        let body = gguf(GGUFFile.minBytes)

        StubProtocol.requests = 0
        StubProtocol.hang = true
        downloader.start(model, store: store)
        for _ in 0..<100 where StubProtocol.requests == 0 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(StubProtocol.requests == 1)
        downloader.cancel(model)

        StubProtocol.response = (200, ["Content-Length": "\(body.count)"], body)
        StubProtocol.hang = false
        StubProtocol.delay = 0.4  // outlasts the stale callback
        downloader.start(model, store: store)
        for _ in 0..<250 where downloader.isDownloading(model) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(!downloader.isDownloading(model))
        #expect(store.isInstalled(model))
        #expect(downloader.errorByID[model.id] == nil)
    }

    @Test @MainActor func ensureReadyRetriesAfterAFailedStartUp() async throws {
        var calls = 0
        let url = URL(string: "http://127.0.0.1:1")!
        let embedder = Embedder(startUp: {
            calls += 1
            if calls == 1 { throw LlamaError.message("boom") }
            return url
        })
        do {
            _ = try await embedder.ensureReady()
            Issue.record("first call should fail")
        } catch {}
        #expect(try await embedder.ensureReady() == url)
        #expect(calls == 2)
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
