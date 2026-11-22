//
//  ModelStore.swift
//  Lab Analyzer
//
//  Observable source of truth for which approved models are installed on
//  disk, which is loaded, and which is the chat default. Iteration A only
//  reads local state and performs deletes; download + llama.cpp start
//  arrive in iteration B.
//

import Foundation
import SwiftUI

@Observable
final class ModelStore {
    /// IDs of approved models whose primary GGUF exists on disk.
    private(set) var installedIDs: Set<String> = []
    /// ID of the currently-loaded model (nil until a server is started in
    /// iteration B).
    private(set) var loadedID: String?
    /// ID of the chat default (persisted; falls back to the system model).
    var defaultID: String {
        didSet { UserDefaults.standard.set(defaultID, forKey: defaultsKey) }
    }

    private let defaultsKey = "default_model_id"

    init() {
        defaultID = UserDefaults.standard.string(forKey: defaultsKey)
            ?? ModelCatalog.systemModelID
        refresh()
    }

    /// Locations of one model file: current nested layout, then legacy flat.
    private func urls(_ model: ApprovedModel, _ name: String) -> [URL] {
        [AppPaths.modelFileURL(for: model, localName: name),
         AppPaths.modelsDir.appendingPathComponent(name)]
    }

    private func names(_ model: ApprovedModel) -> [String] {
        [model.modelFile, model.mmprojLocal].compactMap { $0 }
    }

    /// Rescan the models directory. A model counts as installed only when
    /// its primary GGUF and (if multimodal) its projector both pass the GGUF
    /// magic + size check, so a saved error page is not "installed".
    func refresh() {
        installedIDs = Set(ModelCatalog.all
            .filter { model in
                names(model).allSatisfy { urls(model, $0).contains(where: GGUFFile.isValid) }
            }
            .map(\.id))
    }

    func isInstalled(_ model: ApprovedModel) -> Bool {
        installedIDs.contains(model.id)
    }

    func isLoaded(_ model: ApprovedModel) -> Bool {
        loadedID == model.id
    }

    func isDefault(_ model: ApprovedModel) -> Bool {
        defaultID == model.id
    }

    /// The valid default model can't be deleted — it's the guaranteed
    /// fallback. A corrupt default can be, so it can be fetched again.
    func canDelete(_ model: ApprovedModel) -> Bool {
        let onDisk = names(model).contains { name in
            urls(model, name).contains { FileManager.default.fileExists(atPath: $0.path) }
        }
        return onDisk && !(isDefault(model) && isInstalled(model))
    }

    func setDefault(_ model: ApprovedModel) {
        defaultID = model.id
    }

    /// Reflects which model the running llama-server holds (nil = none).
    func setLoaded(_ model: ApprovedModel?) {
        loadedID = model?.id
    }

    /// Remove a model's whole folder from disk. No-op for the default
    /// model. (Loaded-model auto-swap is wired up in iteration B.)
    func delete(_ model: ApprovedModel) {
        guard canDelete(model) else { return }
        let dir = AppPaths.modelDir(for: model)
        try? FileManager.default.removeItem(at: dir)
        // Legacy flat files, if any.
        for name in [model.modelFile, model.mmprojLocal].compactMap({ $0 }) {
            let legacy = AppPaths.modelsDir.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: legacy)
        }
        refresh()
    }
}
