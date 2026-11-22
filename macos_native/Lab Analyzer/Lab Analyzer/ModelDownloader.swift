//
//  ModelDownloader.swift
//  Lab Analyzer
//
//  Downloads approved models' GGUF files from HuggingFace into
//  Application Support, with per-model progress and cancellation. Mirrors
//  the Qt DownloadWorker behaviour: a multimodal model downloads both its
//  primary GGUF and its vision projector; the projector is saved under
//  its local (renamed) filename.
//

import Foundation
import SwiftUI

@MainActor
@Observable
final class ModelDownloader {
    /// 0.0–1.0 download progress per model id (present only while active).
    private(set) var progressByID: [String: Double] = [:]
    /// Last error message per model id (cleared when a new download starts).
    private(set) var errorByID: [String: String] = [:]

    private var tasksByID: [String: [URLSessionDownloadTask]] = [:]
    private var fractionByTask: [Int: Double] = [:]
    private var observationsByID: [String: [NSKeyValueObservation]] = [:]
    private var remainingByID: [String: Int] = [:]

    func isDownloading(_ model: ApprovedModel) -> Bool {
        progressByID[model.id] != nil
    }

    /// Files (HuggingFace name, local name) still missing on disk.
    private func missingFiles(_ model: ApprovedModel) -> [(hf: String, local: String)] {
        var files: [(String, String)] = [(model.modelFile, model.modelFile)]
        if let mmproj = model.mmprojFile, let local = model.mmprojLocal {
            files.append((mmproj, local))
        }
        return files.filter { _, local in
            !GGUFFile.isValid(AppPaths.modelFileURL(for: model, localName: local))
        }
    }

    func start(_ model: ApprovedModel, store: ModelStore) {
        guard !isDownloading(model) else { return }
        let files = missingFiles(model)
        guard !files.isEmpty else { return }

        errorByID[model.id] = nil
        progressByID[model.id] = 0
        remainingByID[model.id] = files.count

        let dir = AppPaths.modelDir(for: model)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true
        )

        var tasks: [URLSessionDownloadTask] = []
        var observations: [NSKeyValueObservation] = []

        for file in files {
            guard let url = huggingFaceURL(repo: model.repoId, filename: file.hf) else {
                continue
            }
            let dest = AppPaths.modelFileURL(for: model, localName: file.local)
            let task = GGUFFile.download(from: url, to: dest) { [weak self] error in
                self?.handleCompletion(modelID: model.id, error: error, store: store)
            }
            let obs = task.progress.observe(\.fractionCompleted) {
                [weak self] progress, _ in
                let id = task.taskIdentifier
                let fraction = progress.fractionCompleted
                Task { @MainActor in
                    self?.updateFraction(modelID: model.id, taskID: id, fraction: fraction)
                }
            }
            tasks.append(task)
            observations.append(obs)
        }

        tasksByID[model.id] = tasks
        observationsByID[model.id] = observations
        tasks.forEach { $0.resume() }
    }

    func cancel(_ model: ApprovedModel) {
        tasksByID[model.id]?.forEach { $0.cancel() }
        finish(model.id)
        errorByID[model.id] = "Download cancelled"
    }

    // MARK: Internals

    private func updateFraction(modelID: String, taskID: Int, fraction: Double) {
        guard progressByID[modelID] != nil else { return }
        fractionByTask[taskID] = fraction
        let ids = tasksByID[modelID]?.map(\.taskIdentifier) ?? []
        guard !ids.isEmpty else { return }
        let avg = ids.reduce(0.0) { $0 + (fractionByTask[$1] ?? 0) } / Double(ids.count)
        progressByID[modelID] = avg
    }

    private nonisolated func handleCompletion(
        modelID: String, error: Error?, store: ModelStore
    ) {
        Task { @MainActor in
            self.completeOneFile(
                modelID: modelID, error: error?.localizedDescription, store: store
            )
        }
    }

    private func completeOneFile(modelID: String, error: String?, store: ModelStore) {
        guard progressByID[modelID] != nil else { return }
        if let error {
            errorByID[modelID] = error
            tasksByID[modelID]?.forEach { $0.cancel() }
            finish(modelID)
            store.refresh()
            return
        }
        let remaining = (remainingByID[modelID] ?? 1) - 1
        remainingByID[modelID] = remaining
        if remaining <= 0 {
            finish(modelID)
            store.refresh()
        }
    }

    private func finish(_ modelID: String) {
        observationsByID[modelID]?.forEach { $0.invalidate() }
        observationsByID[modelID] = nil
        if let ids = tasksByID[modelID]?.map(\.taskIdentifier) {
            ids.forEach { fractionByTask[$0] = nil }
        }
        tasksByID[modelID] = nil
        remainingByID[modelID] = nil
        progressByID[modelID] = nil
    }

    private nonisolated func huggingFaceURL(repo: String, filename: String) -> URL? {
        URL(string: "https://huggingface.co/\(repo)/resolve/main/\(filename)?download=true")
    }
}

/// Shared GGUF download + validity check (chat models, projectors, embedder).
nonisolated enum GGUFFile {
    /// Real models are hundreds of MB; a HuggingFace error page is a few KB.
    static let minBytes = 1_000_000

    private static func size(of url: URL) -> Int {
        // Not resourceValues: URL caches them per instance, so sizes go stale.
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0
    }

    private static func hasMagic(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return (try? h.read(upToCount: 4)) == Data("GGUF".utf8)
    }

    /// Installed-check: GGUF magic and a non-trivial size.
    static func isValid(_ url: URL) -> Bool {
        size(of: url) >= minBytes && hasMagic(url)
    }

    /// Returns an unstarted task; the caller adds progress and calls resume().
    /// `completion` gets nil only after the file passed HTTP 200, size and
    /// magic checks and was moved to `dest`.
    static func download(
        from url: URL, to dest: URL, session: URLSession = .shared,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> URLSessionDownloadTask {
        session.downloadTask(with: url) { tmp, response, error in
            completion(finish(tmp: tmp, response: response, error: error, dest: dest))
        }
    }

    // Runs inside the completion handler: URLSession deletes `tmp` on return.
    private static func finish(
        tmp: URL?, response: URLResponse?, error: Error?, dest: URL
    ) -> Error? {
        let fm = FileManager.default
        let part = dest.appendingPathExtension("part")
        defer {
            if let tmp { try? fm.removeItem(at: tmp) }
            try? fm.removeItem(at: part)
        }
        if let error { return error }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            return LlamaError.message("Download failed: HTTP \(code).")
        }
        guard let tmp else { return LlamaError.message("Download produced no file.") }
        let got = size(of: tmp)
        let want = http.expectedContentLength  // -1 when the server sends none
        if want >= 0, Int64(got) != want {
            return LlamaError.message("Download incomplete: \(got) of \(want) bytes.")
        }
        guard hasMagic(tmp) else {
            return LlamaError.message("Downloaded file is not a GGUF model.")
        }
        do {
            // Rename within the target folder so `dest` never holds a partial copy.
            try? fm.removeItem(at: part)
            try fm.moveItem(at: tmp, to: part)
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: part, to: dest)
        } catch { return error }
        return nil
    }
}
