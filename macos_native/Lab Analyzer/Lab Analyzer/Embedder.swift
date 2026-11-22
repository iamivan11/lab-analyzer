//
//  Embedder.swift
//  Lab Analyzer
//
//  Real sentence embeddings via a dedicated llama-server instance running
//  Nemotron-3-Embed-1B (GGUF) with --embeddings, for RAG-quality retrieval.
//  The model is downloaded on first use and the server runs alongside the
//  chat model on its own port.
//

import AppKit
import Foundation

/// The embedding model could not be started or reached: a problem with the
/// embedder, not with the text being embedded.
struct EmbedderUnavailable: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

@MainActor
@Observable
final class Embedder {
    enum State: Equatable {
        case idle
        case downloading(Double)   // 0...1
        case starting
        case ready
        case failed(String)
    }

    private(set) var state: State = .idle

    // Nemotron-3-Embed-1B, Q8_0 (2048-d). Stored under
    // models/Embeddings/. The id is saved in the index: vectors from another
    // embedder are not comparable.
    nonisolated static let modelID = "nemotron-3-embed-1b-q8_0"
    private nonisolated static let fileName = modelID + ".gguf"
    private nonisolated static let fileBytes = 1_220_292_704
    private let repoID = "iamivan11/Nemotron-3-Embed-1B-GGUF"

    private var process: Process?
    private var baseURL: URL?
    private var downloadObservation: NSKeyValueObservation?
    // In-flight work, shared by concurrent callers (one download, one server).
    private var readyTask: Task<URL, Error>?
    private var downloadTask: Task<Void, Error>?
    // Test seam: replaces download + server start.
    private let startUp: (@MainActor () async throws -> URL)?

    private var modelURL: URL {
        AppPaths.modelsDir
            .appendingPathComponent("Embeddings", isDirectory: true)
            .appendingPathComponent(Self.fileName)
    }

    init(startUp: (@MainActor () async throws -> URL)? = nil) {
        self.startUp = startUp
        // Kill our embedding server when the app quits (the chat
        // LlamaServer already reaps stray bundled servers at launch).
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    var isInstalled: Bool { GGUFFile.isValid(modelURL, bytes: Self.fileBytes) }

    // MARK: Public

    /// Embed a batch of texts. Brings the model + server up on first call.
    func embed(_ texts: [String]) async throws -> [[Double]] {
        guard !texts.isEmpty else { return [] }
        let base: URL
        do { base = try await ensureReady() }
        catch let error as CancellationError { throw error }
        catch { throw EmbedderUnavailable(reason: error.localizedDescription) }

        let body: [String: Any] = ["model": "local", "input": texts]
        var request = URLRequest(url: base.appendingPathComponent("v1/embeddings"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 120

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await LLMStream.withRetries {
                try await URLSession.shared.data(for: request)
            }
        } catch let error as URLError {  // server gone or unreachable (cancel is mapped earlier)
            throw EmbedderUnavailable(reason: error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            throw LlamaError.message(LLMStream.serverError(status: code, body: bodyText))
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = obj["data"] as? [[String: Any]]
        else { throw LlamaError.message("Could not read embeddings response.") }
        return rows.compactMap { row in
            (row["embedding"] as? [Double])
                ?? (row["embedding"] as? [NSNumber])?.map(\.doubleValue)
        }
    }

    func embed(_ text: String) async throws -> [Double] {
        try await embed([text]).first ?? []
    }

    /// Download the embedding model now (used during onboarding) without
    /// starting the server. Progress is reflected in `state`.
    func ensureDownloaded() {
        guard !isInstalled else { return }
        if case .downloading = state { return }
        Task {
            do {
                try await download()
                if case .downloading = state { state = .idle }
            }
            catch { state = .failed(error.localizedDescription) }
        }
    }

    var downloadProgress: Double? {
        if case .downloading(let p) = state { return p }
        return nil
    }

    func stop() {
        process?.terminate()
        process = nil
        baseURL = nil
        if state == .ready || state == .starting { state = .idle }
    }

    // MARK: Lifecycle

    func ensureReady() async throws -> URL {
        if let base = baseURL, let proc = process, proc.isRunning { return base }
        if let task = readyTask { return try await task.value }
        let task = Task {
            defer { readyTask = nil }
            if let startUp { return try await startUp() }
            if !isInstalled { try await download() }
            return try await startServer()
        }
        readyTask = task
        return try await task.value
    }

    private func download() async throws {
        if let task = downloadTask { return try await task.value }
        let task = Task {
            defer { downloadTask = nil }
            do { try await fetchModel() } catch {
                state = .failed(error.localizedDescription)
                throw error
            }
        }
        downloadTask = task
        try await task.value
    }

    private func fetchModel() async throws {
        state = .downloading(0)
        try FileManager.default.createDirectory(
            at: modelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let url = URL(string:
            "https://huggingface.co/\(repoID)/resolve/main/\(Self.fileName)?download=true")
        else { throw LlamaError.message("Bad embedding model URL.") }

        let dest = modelURL
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let task = GGUFFile.download(
                from: url, to: dest,
                // A refused resume restarts as a new task: follow its progress.
                onRestart: { [weak self] fresh in Task { @MainActor in self?.observeDownload(fresh) } }
            ) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
            observeDownload(task)
            task.resume()
        }
        downloadObservation?.invalidate()
        downloadObservation = nil
    }

    private func observeDownload(_ task: URLSessionDownloadTask) {
        downloadObservation?.invalidate()
        downloadObservation = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            let f = p.fractionCompleted
            Task { @MainActor in self?.state = .downloading(f) }
        }
    }

    private func startServer() async throws -> URL {
        state = .starting
        guard let binary = AppPaths.llamaServerURL else {
            let m = "Bundled llama-server is missing."; state = .failed(m)
            throw LlamaError.message(m)
        }
        let port = try Self.findFreePort()
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = Self.serverArguments(model: modelURL.path, port: port)
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch {
            let m = "Failed to launch embedding server: \(error.localizedDescription)"
            state = .failed(m); throw LlamaError.message(m)
        }
        process = proc

        let base = URL(string: "http://127.0.0.1:\(port)")!
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            if !proc.isRunning {
                let m = "Embedding server exited unexpectedly."; state = .failed(m)
                throw LlamaError.message(m)
            }
            if Self.canConnect(port: port), await isHealthy(base) {
                baseURL = base; state = .ready; return base
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        stop()
        let m = "Embedding model load timed out."; state = .failed(m)
        throw LlamaError.message(m)
    }

    /// Bidirectional model: every input must fit one ubatch, so ubatch = batch = ctx.
    nonisolated static func serverArguments(model: String, port: Int) -> [String] {
        [
            "--model", model,
            "--host", "127.0.0.1", "--port", String(port),
            "--embeddings", "--pooling", "mean",
            "--ctx-size", "4096", "--batch-size", "4096", "--ubatch-size", "4096",
            "--n-gpu-layers", "999", "--no-webui",
        ]
    }

    private func isHealthy(_ base: URL) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("health"))
        req.timeoutInterval = 2
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return false }
        return true
    }

    // MARK: Sockets

    private nonisolated static func canConnect(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return r == 0
    }

    private nonisolated static func findFreePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LlamaError.message("Could not open socket.") }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw LlamaError.message("Could not bind socket.") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}
