//
//  Model.swift
//  Lab Analyzer
//
//  Curated catalog of approved local GGUF models. Mirrors
//  config/models.py (APPROVED_MODELS) from the Python version so the two
//  apps share the same on-disk layout under Application Support.
//

import Foundation

struct ApprovedModel: Identifiable, Hashable {
    let id: String
    let displayName: String
    let repoId: String
    let modelFile: String
    /// HuggingFace filename of the vision projector, if the model is
    /// multimodal. nil for text-only models.
    let mmprojFile: String?
    /// Local filename for the projector (renamed on download to avoid
    /// collisions, since several repos ship an `mmproj-F16.gguf`).
    let mmprojLocal: String?
    /// HuggingFace repo of the projector when it is not `repoId`.
    var mmprojRepoId: String? = nil
    let downloadSizeBytes: Int64
    /// The model's native maximum context length (from its GGUF metadata).
    /// Used as the default context to load with, matching the Python app.
    let contextLength: Int
    /// Smallest Mac RAM (GB) this model runs well on. It loads at launch only
    /// when the Mac has at least this much.
    let minMemoryGB: Int

    var isMultimodal: Bool { mmprojFile != nil }

    /// Where the primary GGUF and (if multimodal) the projector live on disk.
    var fileURLs: [URL] {
        [modelFile, mmprojLocal].compactMap { $0 }.map {
            AppPaths.modelFileURL(for: self, localName: $0)
        }
    }
}

enum ModelCatalog {
    /// Order preserved from APPROVED_MODELS. Sizes: model + projector, from the
    /// HuggingFace API. `displayName` is the on-disk folder, so it must be unique.
    static let all: [ApprovedModel] = [
        // Default.
        ApprovedModel(
            id: "qwen35_9b_vision",
            displayName: "Qwen3.5-9B",
            repoId: "unsloth/Qwen3.5-9B-GGUF",
            modelFile: "Qwen3.5-9B-Q4_K_M.gguf",
            mmprojFile: "mmproj-F16.gguf",
            mmprojLocal: "mmproj-Qwen3.5-9B-F16.gguf",
            downloadSizeBytes: 6_598_688_544,
            contextLength: 262_144,
            minMemoryGB: 16
        ),
        ApprovedModel(
            id: "qwen35_9b_q8_vision",
            displayName: "Qwen3.5-9B Q8_0",
            repoId: "unsloth/Qwen3.5-9B-GGUF",
            modelFile: "Qwen3.5-9B-Q8_0.gguf",
            mmprojFile: "mmproj-F16.gguf",
            mmprojLocal: "mmproj-Qwen3.5-9B-F16.gguf",
            downloadSizeBytes: 10_445_668_128,
            contextLength: 262_144,
            minMemoryGB: 24
        ),
        // The projector comes from ggml-org's repo.
        ApprovedModel(
            id: "qwen36_35b_a3b_vision",
            displayName: "Qwen3.6-35B-A3B",
            repoId: "unsloth/Qwen3.6-35B-A3B-GGUF",
            modelFile: "Qwen3.6-35B-A3B-UD-IQ4_XS.gguf",
            mmprojFile: "mmproj-Qwen3.6-35B-A3B-Q8_0.gguf",
            mmprojLocal: "mmproj-Qwen3.6-35B-A3B-Q8_0.gguf",
            mmprojRepoId: "ggml-org/Qwen3.6-35B-A3B-GGUF",
            downloadSizeBytes: 18_344_704_096,
            contextLength: 262_144,
            minMemoryGB: 32
        ),
        ApprovedModel(
            id: "medgemma_15_4b_it",
            displayName: "MedGemma-1.5-4B",
            repoId: "unsloth/medgemma-1.5-4b-it-GGUF",
            modelFile: "medgemma-1.5-4b-it-Q4_K_M.gguf",
            mmprojFile: "mmproj-F16.gguf",
            mmprojLocal: "mmproj-MedGemma-1.5-4B-F16.gguf",
            downloadSizeBytes: 3_341_147_200,
            contextLength: 131_072,
            minMemoryGB: 16
        ),
    ]

    static let systemModelID = "qwen35_9b_vision"

    /// Models the user may pick as the chat default. Narrower than the
    /// full multimodal set — only the Qwen vision models.
    static let defaultChoiceIDs = ["qwen35_9b_vision", "qwen35_9b_q8_vision", "qwen36_35b_a3b_vision"]

    static func model(id: String) -> ApprovedModel? {
        all.first { $0.id == id }
    }
}
