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
    let downloadSizeBytes: Int64
    /// The model's native maximum context length (from its GGUF metadata).
    /// Used as the default context to load with, matching the Python app.
    let contextLength: Int

    var isMultimodal: Bool { mmprojFile != nil }
}

enum ModelCatalog {
    /// Order preserved from APPROVED_MODELS.
    static let all: [ApprovedModel] = [
        ApprovedModel(
            id: "qwen35_9b_vision",
            displayName: "Qwen3.5-9B",
            repoId: "unsloth/Qwen3.5-9B-GGUF",
            modelFile: "Qwen3.5-9B-Q4_K_M.gguf",
            mmprojFile: "mmproj-BF16.gguf",
            mmprojLocal: "mmproj-Qwen3.5-9B-BF16.gguf",
            downloadSizeBytes: 6_602_227_488,
            contextLength: 262_144
        ),
        ApprovedModel(
            id: "qwen36_35b_a3b_vision",
            displayName: "Qwen3.6-35B-A3B",
            repoId: "unsloth/Qwen3.6-35B-A3B-GGUF",
            modelFile: "Qwen3.6-35B-A3B-UD-Q4_K_M.gguf",
            mmprojFile: "mmproj-F16.gguf",
            mmprojLocal: "mmproj-Qwen3.6-35B-A3B-F16.gguf",
            downloadSizeBytes: 23_033_528_992,
            contextLength: 262_144
        ),
        ApprovedModel(
            id: "gpt_oss_20b",
            displayName: "GPT-OSS-20B",
            repoId: "unsloth/gpt-oss-20b-GGUF",
            modelFile: "gpt-oss-20b-Q4_K_M.gguf",
            mmprojFile: nil,
            mmprojLocal: nil,
            downloadSizeBytes: 11_624_759_488,
            contextLength: 131_072
        ),
        ApprovedModel(
            id: "medgemma_4b_it",
            displayName: "MedGemma-4B-IT",
            repoId: "unsloth/medgemma-4b-it-GGUF",
            modelFile: "medgemma-4b-it-Q4_K_M.gguf",
            mmprojFile: "mmproj-F16.gguf",
            mmprojLocal: "mmproj-MedGemma-4B-IT-F16.gguf",
            downloadSizeBytes: 2_490_000_000,
            contextLength: 131_072
        ),
    ]

    static let systemModelID = "qwen35_9b_vision"

    /// Models the user may pick as the chat default. Narrower than the
    /// full multimodal set — only the two Qwen vision models, matching
    /// DEFAULT_MODEL_CHOICE_IDS.
    static let defaultChoiceIDs = ["qwen35_9b_vision", "qwen36_35b_a3b_vision"]

    static func model(id: String) -> ApprovedModel? {
        all.first { $0.id == id }
    }

    /// The approved model whose primary GGUF lives at `url`, if any.
    /// Matches both the nested layout (`models/<DisplayName>/<file>`) and
    /// the legacy flat layout (`models/<file>`).
    static func model(forFileURL url: URL) -> ApprovedModel? {
        let name = url.lastPathComponent
        let parent = url.deletingLastPathComponent().lastPathComponent
        for model in all where model.modelFile == name {
            if parent == model.displayName || parent == "models" {
                return model
            }
        }
        return nil
    }
}
