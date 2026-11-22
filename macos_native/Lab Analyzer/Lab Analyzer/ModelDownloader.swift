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
            let url = AppPaths.modelFileURL(for: model, localName: local)
            return !FileManager.default.fileExists(atPath: url.path)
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
            let task = URLSession.shared.downloadTask(with: url) {
                [weak self] tempURL, _, error in
                self?.handleCompletion(
                    modelID: model.id, dest: dest,
                    tempURL: tempURL, error: error, store: store
                )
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
        modelID: String, dest: URL, tempURL: URL?, error: Error?, store: ModelStore
    ) {
        // Move the temp file synchronously here — it's deleted as soon as
        // this closure returns.
        var moveError: String?
        if let error {
            moveError = error.localizedDescription
        } else if let tempURL {
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.moveItem(at: tempURL, to: dest)
            } catch {
                moveError = error.localizedDescription
            }
        } else {
            moveError = "Download produced no file"
        }

        Task { @MainActor in
            self.completeOneFile(modelID: modelID, error: moveError, store: store)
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
