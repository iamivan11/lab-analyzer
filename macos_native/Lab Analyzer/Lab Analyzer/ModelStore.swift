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
    /// ID of the model being loaded right now (one load at a time, any caller).
    private(set) var loadingID: String?
    /// ID of the chat default (persisted; falls back to the system model).
    var defaultID: String {
        didSet { UserDefaults.standard.set(defaultID, forKey: defaultsKey) }
    }

    private let defaultsKey = "default_model_id"

    init() {
        let saved = UserDefaults.standard.string(forKey: defaultsKey)
        defaultID = saved.flatMap { ModelCatalog.model(id: $0)?.id } ?? ModelCatalog.systemModelID
        // didSet does not run in init: persist the fallback for a removed model.
        if let saved, saved != defaultID { UserDefaults.standard.set(defaultID, forKey: defaultsKey) }
        refresh()
    }

    /// Rescan the models directory. A model counts as installed only when
    /// its primary GGUF and (if multimodal) its projector both pass the GGUF
    /// magic + size check, so a saved error page is not "installed".
    func refresh() {
        installedIDs = Set(ModelCatalog.all
            .filter { $0.fileURLs.allSatisfy(GGUFFile.isValid) }
            .map(\.id))
    }

    func isInstalled(_ model: ApprovedModel) -> Bool {
        installedIDs.contains(model.id)
    }

    func isLoaded(_ model: ApprovedModel) -> Bool {
        loadedID == model.id
    }

    var isLoading: Bool { loadingID != nil }

    func isDefault(_ model: ApprovedModel) -> Bool {
        defaultID == model.id
    }

    /// The valid default model can't be deleted — it's the guaranteed
    /// fallback. A corrupt default can be, so it can be fetched again.
    func canDelete(_ model: ApprovedModel) -> Bool {
        let onDisk = model.fileURLs.contains { FileManager.default.fileExists(atPath: $0.path) }
        return onDisk && !(isDefault(model) && isInstalled(model))
    }

    func setDefault(_ model: ApprovedModel) {
        defaultID = model.id
    }

    /// Reflects which model the running llama-server holds (nil = none).
    func setLoaded(_ model: ApprovedModel?) {
        loadedID = model?.id
    }

    /// The one load path (Models tab, launch auto-load, parse swap): start the
    /// server and record the model as loaded; clear it when the start fails.
    func load(_ model: ApprovedModel, on server: LlamaServer, contextSize: Int) async {
        guard !isLoading else { return }
        loadingID = model.id
        defer { loadingID = nil }
        do {
            try await server.start(model: model, contextSize: contextSize)
            setLoaded(model)
        } catch {
            setLoaded(nil)
        }
    }

    /// Model to load at launch: the saved default, when it is installed,
    /// nothing is loaded yet, and the Mac has at least its `minMemoryGB` of RAM
    /// (a bigger one could stall the Mac at launch; Load in Models stays allowed).
    /// Not while locked or onboarding. Mirrors try_load_saved_model
    /// (lab_analyzer/ui/models/controller.py:12-17).
    static func autoLoadModel(
        defaultID: String, installed: Set<String>, loadedID: String?,
        locked: Bool, onboarded: Bool, memoryBytes: UInt64
    ) -> ApprovedModel? {
        guard !locked, onboarded, loadedID == nil, installed.contains(defaultID),
              let model = ModelCatalog.model(id: defaultID),
              memoryBytes >= UInt64(model.minMemoryGB) << 30
        else { return nil }
        return model
    }

    /// Model to parse documents with: the loaded one if multimodal, else the
    /// installed multimodal default, else the first installed multimodal model
    /// in catalog order; nil = none usable (a text-only model never parses).
    /// Mirrors EnsureVisionModelWorker (lab_analyzer/ui/documents/workers.py:108-170).
    static func parseModel(
        loadedID: String?, defaultID: String, installed: Set<String>
    ) -> ApprovedModel? {
        if let loaded = loadedID.flatMap(ModelCatalog.model(id:)), loaded.isMultimodal {
            return loaded
        }
        let vision = ModelCatalog.all.filter { $0.isMultimodal && installed.contains($0.id) }
        return vision.first { $0.id == defaultID } ?? vision.first
    }

    /// Remove a model's whole folder from disk. No-op for the default
    /// model. (Loaded-model auto-swap is wired up in iteration B.)
    func delete(_ model: ApprovedModel) {
        guard canDelete(model) else { return }
        model.fileURLs.forEach(GGUFFile.discardResumeData(for:))
        try? FileManager.default.removeItem(at: AppPaths.modelDir(for: model))
        refresh()
    }
}
