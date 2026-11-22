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

    /// Context-window sizes the user can pick. `0` means "Auto" — load the
    /// model with its native maximum context (matching the Python app), so
    /// large prompts like a multi-document health report fit. Explicit
    /// smaller values trade capacity for lower memory use.
    static let contextChoices = [0, 8192, 16384, 32768, 65536, 131072]

    static func contextLabel(_ value: Int) -> String {
        value == 0 ? "Auto (model maximum)" : "\(value) tokens"
    }

    /// Derived chat reply budget for the current Answer Detail level.
    var maxTokens: Int { answerDetail.maxTokens }

    private let ctxKey = "context_size"
    private let detailKey = "answer_detail"

    init() {
        // 0 ⇒ Auto (model's native maximum). This is the default so reports
        // and long chats fit out of the box, matching the Python app.
        contextSize = UserDefaults.standard.integer(forKey: ctxKey)
        let raw = UserDefaults.standard.string(forKey: detailKey) ?? ""
        answerDetail = AnswerDetail(rawValue: raw) ?? .balanced
    }
}
