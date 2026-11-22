//
//  LlamaServer.swift
//  Lab Analyzer
//
//  Manages the bundled llama-server subprocess: picks a free port,
//  launches with the same arguments as the Python version
//  (core/llm_server.py), polls /health until ready, and stops cleanly.
//

import AppKit
import Foundation
import SwiftUI

@MainActor
@Observable
final class LlamaServer {
    enum Status: Equatable {
        case idle
        case starting
        case ready
        case failed(String)
    }

    private(set) var status: Status = .idle
    /// Base URL of the running server, e.g. http://127.0.0.1:51234
    private(set) var baseURL: URL?
    /// The n_ctx the running server was launched with. Every token budget
    /// must read this, not the setting (which may have changed since load).
    private(set) var contextSize = 0

    private var process: Process?
    private var port: Int = 0
    private var stderrPipe: Pipe?
    private var stderrRing: StderrRing?
    /// Exit of the process stop() just terminated. start() awaits it so two
    /// large models are never resident at once (swap / jetsam).
    private var exiting: Task<Void, Never>?
    /// Bumped by every start(); a start that finds it changed was superseded.
    private var startGeneration = 0

    private let host = "127.0.0.1"

    init() {
        // Reap any llama-server left running by a previous app session — a
        // SwiftUI app's child process isn't killed automatically on quit,
        // so without this they accumulate and hold memory.
        Self.killStrayServers()
        // Make sure our own server dies when this app quits.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    /// Terminate any stray llama-server processes of THIS bundle (orphans from
    /// a previous run). Safe at launch: we haven't started ours yet. Matches
    /// the full helper path at the start of the command line, so a copy of the
    /// app elsewhere is left alone. (-x can't be used: our argv has arguments.)
    private static func killStrayServers() {
        guard let path = AppPaths.llamaServerURL?.path else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        task.arguments = ["-f", "^" + NSRegularExpression.escapedPattern(for: path) + "( |$)"]
        try? task.run()
        task.waitUntilExit()
    }

    /// Start the server for `model` (+ its projector if multimodal).
    /// Throws if the binary is missing, the process won't spawn, or the
    /// server doesn't become healthy within the timeout.
    func start(model: ApprovedModel, contextSize requested: Int = 0) async throws {
        startGeneration += 1
        let generation = startGeneration
        stop()
        status = .starting
        await exiting?.value
        exiting = nil
        // A newer start() began while we waited: let it spawn, not us.
        guard generation == startGeneration else { throw CancellationError() }

        guard let binary = AppPaths.llamaServerURL else {
            let msg = "Bundled llama-server is missing."
            status = .failed(msg)
            throw LlamaError.message(msg)
        }
        let modelURL = AppPaths.modelFileURL(for: model)
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            let msg = "Model file not found on disk."
            status = .failed(msg)
            throw LlamaError.message(msg)
        }

        // A missing or corrupt projector would crash the server at load.
        let mmprojURL = model.mmprojLocal.map {
            AppPaths.modelFileURL(for: model, localName: $0)
        }
        if let mmprojURL, !GGUFFile.isValid(mmprojURL) {
            let msg = "Vision projector is missing or corrupt. "
                + "Download \(model.displayName) again."
            status = .failed(msg)
            throw LlamaError.message(msg)
        }

        let freePort = try Self.findFreePort()
        port = freePort

        let n_ctx = SettingsStore.effectiveContext(setting: requested, modelMax: model.contextLength)
        contextSize = n_ctx
        AppLog.log("SERVER", "start model=\(model.displayName) ctx=\(n_ctx) "
                   + "(setting=\(requested)) multimodal=\(model.mmprojLocal != nil)")

        var args: [String] = [
            "--model", modelURL.path,
            "--host", host,
            "--port", String(freePort),
            "--ctx-size", String(n_ctx),
            // Offload all layers to Metal on Apple Silicon.
            "--n-gpu-layers", "999",
            "--no-webui",
            // Thinking is never wanted (every request also sends enable_thinking=false).
            "--reasoning", "off",
            // Single-user app: one slot, smaller batches to keep Metal
            // activation memory bounded (mirrors the Python launch).
            "--parallel", "1",
            "--batch-size", "512",
            // ubatch must be >= a vision model's per-image token count (256
            // for MedGemma/Gemma SigLIP). The image encoder uses non-causal
            // attention, and newer llama.cpp asserts n_ubatch >= n_tokens for
            // it — an ubatch of 128 crashes the server on the first parse.
            // 512 covers it and is still 1/4 of the default that OOM'd on 27B.
            "--ubatch-size", "512",
        ]
        if let mmprojURL {
            // Qwen-VL needs >= 1024 tokens per image for accurate grounding (the server warns without it).
            args.append(contentsOf: ["--mmproj", mmprojURL.path, "--image-min-tokens", "1024"])
        }

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = args
        // If the server dies on its own after becoming ready (OOM mid-request,
        // crash), clear baseURL/status so the UI reflects "no server" instead
        // of leaving callers to hit a dead port with -1004.
        proc.terminationHandler = { [weak self] p in
            Task { @MainActor in self?.handleUnexpectedExit(p) }
        }
        proc.standardOutput = FileHandle.nullDevice
        // Capture stderr into a bounded ring buffer instead of discarding it,
        // so a load failure (OOM, bad architecture, corrupted GGUF, KV-cache
        // too large) can be classified into an actionable message — mirroring
        // the Python app's stderr classifier (core/llm_server.py).
        let pipe = Pipe()
        let ring = StderrRing()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty, let chunk = String(data: data, encoding: .utf8) {
                ring.append(chunk)
            }
        }
        proc.standardError = pipe
        stderrPipe = pipe
        stderrRing = ring

        do {
            try proc.run()
        } catch {
            let msg = "Failed to launch llama-server: \(error.localizedDescription)"
            status = .failed(msg)
            throw LlamaError.message(msg)
        }
        process = proc

        AppLog.log("SERVER", "launched pid=\(proc.processIdentifier) port=\(freePort)")
        let url = URL(string: "http://\(host):\(freePort)")!
        try await waitUntilHealthy(base: url, process: proc)
        baseURL = url
        status = .ready
        AppLog.log("SERVER", "ready on \(url.absoluteString)")
    }

    func stop() {
        if process != nil { AppLog.log("SERVER", "stop() called") }
        if let proc = process {
            proc.terminationHandler = nil
            proc.terminate()
            exiting = Task { await Self.waitForExit(proc) }
        }
        process = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe = nil
        stderrRing = nil
        baseURL = nil
        TokenCounter.reset()
        if case .ready = status { status = .idle }
        if case .starting = status { status = .idle }
    }

    /// Wait up to 5 s for `proc` to exit after SIGTERM, then SIGKILL it.
    private static func waitForExit(_ proc: Process) async {
        if await exited(proc, within: 5) { return }
        AppLog.log("SERVER", "pid=\(proc.processIdentifier) ignored SIGTERM, sending SIGKILL")
        kill(proc.processIdentifier, SIGKILL)
        _ = await exited(proc, within: 2)
    }

    private static func exited(_ proc: Process, within seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while proc.isRunning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return !proc.isRunning
    }

    /// The server process exited without us calling stop() — treat it as a
    /// crash: drop the now-dead endpoint so the app stops routing to it.
    private func handleUnexpectedExit(_ proc: Process) {
        // Superseded by a stop()/restart — this is a stale handler, ignore.
        guard process === proc else { return }
        process = nil
        baseURL = nil
        let stderr = stderrRing?.snapshot() ?? ""
        AppLog.log("SERVER", "UNEXPECTED EXIT (status=\(proc.terminationStatus)). "
                   + "stderr tail:\n" + String(stderr.suffix(2000)))
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe = nil
        stderrRing = nil
        status = .failed(Messages.classifyModelLoadFailure(stderr)
                         ?? Messages.modelExitedUnexpectedly)
    }

    // MARK: Health

    private func waitUntilHealthy(
        base: URL, process: Process, timeout: TimeInterval = 120
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        let healthURL = base.appendingPathComponent("health")

        while Date() < deadline {
            if !process.isRunning {
                // The server died during load. Classify the captured stderr
                // into an actionable message; fall back to the generic one.
                let stderr = stderrRing?.snapshot() ?? ""
                let msg = Messages.classifyModelLoadFailure(stderr)
                    ?? Messages.modelExitedUnexpectedly
                status = .failed(msg)
                throw LlamaError.message(msg)
            }
            // Probe the port with a raw socket first. While the server is
            // still allocating its (possibly very large) context the port
            // isn't open yet; hitting /health via URLSession in that window
            // logs a noisy "Connection refused / -1004" for every poll.
            // The raw connect is silent, so we only make the HTTP call once
            // the server is actually listening.
            if Self.canConnect(port: port), await isHealthy(healthURL) {
                return
            }
            try? await Task.sleep(nanoseconds: 300_000_000)  // 0.3 s
        }
        // Timed out. If stderr already shows a concrete failure (e.g. an OOM
        // that never crashed the process), prefer that; else the timeout msg.
        let stderr = stderrRing?.snapshot() ?? ""
        let msg = Messages.classifyModelLoadFailure(stderr) ?? Messages.modelLoadTimeout
        stop()
        status = .failed(msg)
        throw LlamaError.message(msg)
    }

    /// True if something is accepting TCP connections on `port`. A refused
    /// connect to localhost returns immediately, so no timeout is needed.
    private nonisolated static func canConnect(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    private func isHealthy(_ url: URL) async -> Bool {
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        guard
            let (data, response) = try? await URLSession.shared.data(for: request),
            let http = response as? HTTPURLResponse, http.statusCode == 200
        else { return false }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return (json["status"] as? String) == "ok"
        }
        return true
    }

    // MARK: Free port

    /// Bind a socket to port 0, read the kernel-assigned port, release it.
    nonisolated static func findFreePort() throws -> Int {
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
        let got = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard got == 0 else { throw LlamaError.message("Could not read socket port.") }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}

enum LlamaError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

/// Thread-safe bounded buffer for the tail of llama-server's stderr. The
/// readabilityHandler runs on an arbitrary queue, so access is lock-guarded.
/// Only the most recent ~16 KB is kept — enough to hold the failure lines
/// ggml/llama.cpp prints right before exiting.
final class StderrRing: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    private let maxChars = 16_000

    func append(_ chunk: String) {
        lock.lock()
        defer { lock.unlock() }
        text += chunk
        if text.count > maxChars {
            text = String(text.suffix(maxChars))
        }
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return text
    }
}
