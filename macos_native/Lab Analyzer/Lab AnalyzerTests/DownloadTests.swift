//
//  DownloadTests.swift
//  Lab AnalyzerTests
//
//  GGUF download validation, installed-check, model catalog, chat request
//  body, and Embedder single-flight.
//  No network: downloads go through a URLProtocol stub.
//

import Foundation
import Testing
@testable import Lab_Analyzer

/// Serves one canned response; set `response` before each download.
/// `hang` never answers (until cancelled); `delay` answers late.
/// `route`, when set, decides per request instead (and `requestLog` records them).
private final class StubProtocol: URLProtocol, @unchecked Sendable {
    enum Step {
        case reply(Int, [String: String], Data)
        /// Headers and a first part of the body arrive, then nothing more.
        case partialThenHang([String: String], Data)
    }
    nonisolated(unsafe) static var route: ((URLRequest) -> Step)?
    private static let logLock = NSLock()
    nonisolated(unsafe) private static var log: [URLRequest] = []
    static var requestLog: [URLRequest] { logLock.lock(); defer { logLock.unlock() }; return log }
    static func resetLog() { logLock.lock(); log = []; logLock.unlock() }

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
        Self.logLock.lock(); Self.log.append(request); Self.logLock.unlock()
        if let route = Self.route {
            let step = route(request)
            let (status, headers, body, finishes): (Int, [String: String], Data, Bool)
            switch step {
            case let .reply(s, h, b): (status, headers, body, finishes) = (s, h, b, true)
            case let .partialThenHang(h, b): (status, headers, body, finishes) = (200, h, b, false)
            }
            let http = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            DispatchQueue.global().asyncAfter(deadline: .now() + (finishes ? Self.delay : 0)) {
                self.client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: body)
                if finishes { self.client?.urlProtocolDidFinishLoading(self) }
            }
            return
        }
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

    /// Counts calls from a @Sendable callback.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    /// Headers of a 4 MB file the server can resume (validator + ranges).
    private let resumableHeaders = [
        "Content-Length": "4000000", "ETag": "\"e1\"", "Accept-Ranges": "bytes",
    ]

    /// Starts a download that stalls after 100 KB and returns its resume data.
    private func stalledResumeData(
        for dest: URL, session: URLSession, url: URL
    ) async throws -> Data {
        let task = GGUFFile.download(from: url, to: dest, session: session) { _ in }
        task.resume()
        for _ in 0..<100 where task.countOfBytesReceived == 0 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try #require(task.countOfBytesReceived > 0)
        let data = await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            task.cancel(byProducingResumeData: { cont.resume(returning: $0) })
        }
        return try #require(data, "URLSession gave no resume data for the stalled download")
    }

    // An expired signed URL or bad range answers a resumed request with 403:
    // exactly one fresh request follows and finishes the file.
    @Test func refusedResumeStartsOneFreshRequest() async throws {
        let d = try dest()
        let url = URL(string: "https://example.invalid/m.gguf")!
        let session = stubSession
        let body = gguf(2_000)
        StubProtocol.delay = 0
        StubProtocol.resetLog()
        StubProtocol.route = { req in
            if req.value(forHTTPHeaderField: "Range") != nil {
                return .reply(403, [:], Data("expired".utf8))
            }
            return StubProtocol.requestLog.count == 1
                ? .partialThenHang(resumableHeaders, gguf(100_000))
                : .reply(200, ["Content-Length": "\(body.count)"], body)
        }
        defer { StubProtocol.route = nil }
        GGUFFile.keepResumeData(try await stalledResumeData(for: d, session: session, url: url), for: d)

        let restarts = Counter()
        let err = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            GGUFFile.download(from: url, to: d, session: session, onRestart: { _ in restarts.bump() }) {
                cont.resume(returning: $0)
            }.resume()
        }
        #expect(err == nil)
        #expect(try Data(contentsOf: d) == body)
        let log = StubProtocol.requestLog
        #expect(log.count == 3)  // stalled first try, refused resume, one fresh request
        #expect(log[1].value(forHTTPHeaderField: "Range") != nil)
        #expect(log[2].value(forHTTPHeaderField: "Range") == nil)
        #expect(restarts.value == 1)
    }

    // Only a clean 401/403/410/416 restarts: a cancelled (or failed) task never does.
    @Test func restartNeedsARefusalWithoutAnError() {
        func reply(_ status: Int) -> URLResponse {
            HTTPURLResponse(url: URL(string: "https://example.invalid")!, statusCode: status,
                            httpVersion: nil, headerFields: nil)!
        }
        let cancelled = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        for status in [401, 403, 410, 416] {
            #expect(GGUFFile.shouldRestart(response: reply(status), error: nil))
            #expect(!GGUFFile.shouldRestart(response: reply(status), error: cancelled))
        }
        for status in [200, 206, 404, 500] {
            #expect(!GGUFFile.shouldRestart(response: reply(status), error: nil))
        }
        #expect(!GGUFFile.shouldRestart(response: nil, error: nil))
    }

    // A refused fresh request is final: no second restart.
    @Test func refusedFreshRequestIsNotRetried() async throws {
        let d = try dest()
        StubProtocol.resetLog()
        StubProtocol.delay = 0
        StubProtocol.route = { _ in .reply(403, [:], Data("denied".utf8)) }
        defer { StubProtocol.route = nil }
        let err = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            GGUFFile.download(
                from: URL(string: "https://example.invalid/m.gguf")!, to: d, session: stubSession
            ) { cont.resume(returning: $0) }.resume()
        }
        #expect(err != nil)
        #expect(StubProtocol.requestLog.count == 1)
    }

    // One file of a multi-file model fails: the sibling stops but keeps its partial download.
    @Test @MainActor func siblingFailureKeepsTheOtherFilesResumeData() async throws {
        try #require(!AppPaths.dataDir.path.contains("Application Support"))
        let model = try #require(ModelCatalog.model(id: "medgemma_15_4b_it"))
        try #require(!FileManager.default.fileExists(atPath: AppPaths.modelDir(for: model).path))
        let primary = AppPaths.modelFileURL(for: model)
        defer {
            model.fileURLs.forEach(GGUFFile.discardResumeData(for:))
            try? FileManager.default.removeItem(at: AppPaths.modelDir(for: model))
        }
        StubProtocol.delay = 0.6  // the projector's 404 arrives after the primary's first bytes
        StubProtocol.route = { req in
            req.url!.absoluteString.contains("mmproj")
                ? .reply(404, [:], Data("missing".utf8))
                : .partialThenHang(resumableHeaders, gguf(100_000))
        }
        defer { StubProtocol.route = nil }
        let downloader = ModelDownloader(session: stubSession)
        downloader.start(model, store: ModelStore())
        for _ in 0..<250 where downloader.isDownloading(model) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(downloader.errorByID[model.id] != nil)
        var kept: Data?
        for _ in 0..<100 where kept == nil {  // the callback lands a moment after the cancel
            kept = GGUFFile.takeResumeData(for: primary)
            if kept == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        #expect(kept != nil)
    }

    @Test @MainActor func cancelAndDeleteClearResumeData() throws {
        try #require(!AppPaths.dataDir.path.contains("Application Support"))
        let model = try #require(ModelCatalog.model(id: "medgemma_15_4b_it"))  // not the default
        let file = AppPaths.modelFileURL(for: model)
        try #require(!FileManager.default.fileExists(atPath: AppPaths.modelDir(for: model).path))
        defer { try? FileManager.default.removeItem(at: AppPaths.modelDir(for: model)) }

        GGUFFile.keepResumeData(Data("r".utf8), for: file)
        ModelDownloader(session: stubSession).cancel(model)
        #expect(GGUFFile.takeResumeData(for: file) == nil)

        try FileManager.default.createDirectory(
            at: AppPaths.modelDir(for: model), withIntermediateDirectories: true)
        try gguf(GGUFFile.minBytes).write(to: file)
        let store = ModelStore()
        GGUFFile.keepResumeData(Data("r".utf8), for: file)
        store.delete(model)
        #expect(GGUFFile.takeResumeData(for: file) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// Resume data naming `name` as URLSession's partial file.
    private func resumeData(naming name: String) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: false)
        archiver.encode(["NSURLSessionResumeInfoTempFileName": name], forKey: "NSKeyedArchiveRootObjectKey")
        archiver.finishEncoding()
        return archiver.encodedData
    }

    // The name comes from a stored blob: anything but a plain CFNetworkDownload_* file in tmp is refused.
    @Test func partialFileNameFailsClosed() {
        for name in ["", ".", "..", "../..", "CFNetworkDownload_/../x", "sub/CFNetworkDownload_a", "/etc/hosts", "other.tmp"] {
            #expect(GGUFFile.partialFile(in: resumeData(naming: name)) == nil, "accepted \"\(name)\"")
        }
        #expect(GGUFFile.partialFile(in: Data("junk".utf8)) == nil)
        let ok = GGUFFile.partialFile(in: resumeData(naming: "CFNetworkDownload_abc.tmp"))
        #expect(ok?.lastPathComponent == "CFNetworkDownload_abc.tmp")
    }

    // Symlinks and directories are left alone; only a plain file is removed.
    @Test func discardRemovesOnlyAPlainPartialFile() throws {
        let d = try dest()
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        let target = dir.appendingPathComponent("precious.txt")
        try Data("keep".utf8).write(to: target)
        let link = tmp.appendingPathComponent("CFNetworkDownload_link-\(UUID().uuidString).tmp")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let folder = tmp.appendingPathComponent("CFNetworkDownload_dir-\(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let inner = folder.appendingPathComponent("inner.txt")
        try Data("keep".utf8).write(to: inner)
        let plain = tmp.appendingPathComponent("CFNetworkDownload_plain-\(UUID().uuidString).tmp")
        try Data("x".utf8).write(to: plain)
        defer { [link, folder, plain].forEach { try? fm.removeItem(at: $0) } }

        for victim in [link, folder] {
            GGUFFile.keepResumeData(resumeData(naming: victim.lastPathComponent), for: d)
            GGUFFile.discardResumeData(for: d)
        }
        #expect((try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil)  // link still there
        #expect(fm.fileExists(atPath: target.path))
        #expect(fm.fileExists(atPath: inner.path))
        GGUFFile.keepResumeData(resumeData(naming: plain.lastPathComponent), for: d)
        GGUFFile.discardResumeData(for: d)
        #expect(!fm.fileExists(atPath: plain.path))
    }

    // Dropping resume data also removes the partial file URLSession left in tmp.
    @Test func discardingResumeDataRemovesThePartialFile() async throws {
        let d = try dest()
        let url = URL(string: "https://example.invalid/m.gguf")!
        StubProtocol.delay = 0
        StubProtocol.resetLog()
        StubProtocol.route = { _ in .partialThenHang(resumableHeaders, gguf(100_000)) }
        defer { StubProtocol.route = nil }
        let data = try await stalledResumeData(for: d, session: stubSession, url: url)
        let partial = try #require(GGUFFile.partialFile(in: data))
        #expect(FileManager.default.fileExists(atPath: partial.path))
        GGUFFile.keepResumeData(data, for: d)
        GGUFFile.discardResumeData(for: d)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(GGUFFile.takeResumeData(for: d) == nil)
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
        let model = try #require(ModelCatalog.model(id: "medgemma_15_4b_it"))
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
        let model = try #require(ModelCatalog.model(id: "medgemma_15_4b_it"))
        try #require(!FileManager.default.fileExists(atPath: AppPaths.modelFileURL(for: model).path))
        defer { try? FileManager.default.removeItem(at: AppPaths.modelDir(for: model)) }
        let store = ModelStore()
        let downloader = ModelDownloader(session: stubSession)
        let body = gguf(GGUFFile.minBytes)

        StubProtocol.requests = 0
        StubProtocol.hang = true
        downloader.start(model, store: store)
        for _ in 0..<100 where StubProtocol.requests < model.fileURLs.count {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(StubProtocol.requests == model.fileURLs.count)  // model + projector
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

    // The 35B projector lives in ggml-org's repo, not the model's.
    @Test @MainActor func projectorDownloadsFromItsOwnRepo() async throws {
        try #require(!AppPaths.dataDir.path.contains("Application Support"))
        let model = try #require(ModelCatalog.model(id: "qwen36_35b_a3b_vision"))
        try #require(!FileManager.default.fileExists(atPath: AppPaths.modelDir(for: model).path))
        defer { try? FileManager.default.removeItem(at: AppPaths.modelDir(for: model)) }
        let body = gguf(GGUFFile.minBytes)
        StubProtocol.resetLog()
        StubProtocol.delay = 0
        StubProtocol.route = { _ in .reply(200, ["Content-Length": "\(body.count)"], body) }
        defer { StubProtocol.route = nil }
        let store = ModelStore()
        let downloader = ModelDownloader(session: stubSession)
        downloader.start(model, store: store)
        for _ in 0..<250 where downloader.isDownloading(model) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let urls = StubProtocol.requestLog.compactMap { $0.url?.absoluteString }
        #expect(urls.contains {
            $0.contains("/unsloth/Qwen3.6-35B-A3B-GGUF/resolve/main/Qwen3.6-35B-A3B-UD-IQ4_XS.gguf")
        })
        #expect(urls.contains {
            $0.contains("/ggml-org/Qwen3.6-35B-A3B-GGUF/resolve/main/mmproj-Qwen3.6-35B-A3B-Q8_0.gguf")
        })
        #expect(store.isInstalled(model))
    }

    @Test func catalogInvariants() {
        let all = ModelCatalog.all
        #expect(Set(all.map(\.id)).count == all.count)
        #expect(Set(all.map(\.displayName)).count == all.count)  // the folder name on disk
        #expect(all.filter { $0.id == ModelCatalog.systemModelID }.count == 1)  // the one default
        #expect(ModelCatalog.defaultChoiceIDs.allSatisfy { ModelCatalog.model(id: $0) != nil })
        for m in all {
            #expect(m.downloadSizeBytes > 0 && m.contextLength > 0, "\(m.id)")
            // Projector name and local name go together; a foreign repo needs a projector.
            #expect((m.mmprojFile == nil) == (m.mmprojLocal == nil), "\(m.id)")
            #expect(m.mmprojRepoId == nil || m.isMultimodal, "\(m.id)")
        }
    }

    @Test func chatRequestBodiesTurnThinkingOff() {
        let messages: [[String: Any]] = [["role": "user", "content": "hi"]]
        for stream in [true, false] {
            let body = LLMStream.requestBody(messages: messages, maxTokens: 8, stream: stream)
            #expect((body["chat_template_kwargs"] as? [String: Bool]) == ["enable_thinking": false])
            #expect(body["stream"] as? Bool == stream)
            #expect(body["presence_penalty"] == nil && body["response_format"] == nil)
        }
        let json = LLMStream.requestBody(
            messages: messages, maxTokens: 8, stream: false, jsonSchema: ["type": "object"])
        #expect((json["chat_template_kwargs"] as? [String: Bool]) == ["enable_thinking": false])
        #expect(json["presence_penalty"] as? Int == 0)
        #expect(json["response_format"] != nil)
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
