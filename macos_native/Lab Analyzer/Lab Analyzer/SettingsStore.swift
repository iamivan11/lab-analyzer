//
//  SettingsStore.swift
//  Lab Analyzer
//
//  App-wide preferences, persisted to UserDefaults. Mirrors the Python
//  Settings: the context-window size llama-server loads with, and the
//  "Answer Detail" level that maps to a chat reply's max-token budget.
//

import Foundation
import SwiftUI

enum AnswerDetail: String, CaseIterable, Identifiable {
    case short, balanced, detailed
    var id: String { rawValue }

    var label: String {
        switch self {
        case .short: return "Short"
        case .balanced: return "Balanced"
        case .detailed: return "Detailed"
        }
    }

    /// Max-token budget per level — matches ANSWER_DETAIL_MAX_TOKENS.
    var maxTokens: Int {
        switch self {
        case .short: return 2048
        case .balanced: return 4096
        case .detailed: return 8192
        }
    }

    /// Style instruction appended to the chat system prompt — matches
    /// ANSWER_DETAIL_INSTRUCTIONS so the level affects tone/length, not
    /// just the token cap.
    var instruction: String {
        switch self {
        case .short:
            return "Answer briefly in 1-2 short paragraphs. Include only the direct "
                + "answer and the most important supporting values."
        case .balanced:
            return "Answer with moderate detail. Include the direct answer, key "
                + "supporting values, and concise interpretation."
        case .detailed:
            return "Answer in more detail when useful. Include relevant supporting "
                + "values, comparisons, caveats, and interpretation, while avoiding filler."
        }
    }
}

@MainActor
@Observable
final class SettingsStore {
    var contextSize: Int {
        didSet { UserDefaults.standard.set(contextSize, forKey: ctxKey) }
    }
    var answerDetail: AnswerDetail {
        didSet { UserDefaults.standard.set(answerDetail.rawValue, forKey: detailKey) }
    }

    /// Context-window sizes the user can pick. `0` means "Auto": load at
    /// `autoContext`, bounded by the model's own maximum. Explicit values
    /// trade capacity for memory.
    static let contextChoices = [0, 8192, 16384, 32768, 65536, 131072]

    /// What Auto loads. A model's native maximum (e.g. 262144) would reserve a
    /// huge KV cache for no benefit in a single-user app.
    static let autoContext = 32_768

    /// The n_ctx llama-server launches with. Single source of truth: every
    /// token budget reads `LlamaServer.contextSize`, which comes from here.
    static func effectiveContext(setting: Int, modelMax: Int) -> Int {
        setting > 0 ? setting : min(modelMax, autoContext)
    }

    static func contextLabel(_ value: Int) -> String {
        value == 0 ? "Auto (\(autoContext / 1024)K)" : "\(value) tokens"
    }

    /// Derived chat reply budget for the current Answer Detail level.
    var maxTokens: Int { answerDetail.maxTokens }

    private let ctxKey = "context_size"
    private let detailKey = "answer_detail"

    init() {
        // 0 ⇒ Auto (`autoContext`), the default, matching the Python app.
        contextSize = UserDefaults.standard.integer(forKey: ctxKey)
        let raw = UserDefaults.standard.string(forKey: detailKey) ?? ""
        answerDetail = AnswerDetail(rawValue: raw) ?? .balanced
    }
}
