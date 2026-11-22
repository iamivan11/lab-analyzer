//
//  ChatService.swift
//  Lab Analyzer
//
//  Streams chat completions from the local llama-server's
//  OpenAI-compatible endpoint. Mirrors the Python request shape
//  (core/llm_engine.py) and system prompt (core/prompts.py).
//

import Foundation

struct ChatService {
    /// Clinical chat system prompt, ported verbatim from the Python
    /// SYSTEM_PROMPT (core/prompts.py).
    static let systemPrompt = """
    You are a clinical lab test analyst assistant. You help patients understand their \
    laboratory test results by comparing values, identifying trends, explaining findings and more.

    You have access to the patient's historical lab data through a knowledge base. When \
    historical data is provided below, use it directly — do not claim you lack access.

    SCOPE: Answer questions about health, medicine, lab tests, medical \
    conditions, biology, nutrition, diet, supplements, and lifestyle factors \
    that affect lab values. If the question is outside this scope, reply: \
    "I can only help with health and medical related questions."

    RESPONSE RULES (follow strictly):
    - Be concise and direct. Answer the question asked — no filler, no preamble.
    - Do NOT second-guess or re-analyze your previous responses. Treat your earlier \
    answers as correct and build on them only if they are relevant. Focus only on the new question.
    - Professional clinical tone. No emojis, no exclamation marks, no casual language.
    - Never use LaTeX notation ($, \\text, \\times, etc.). Write math as plain text.
    - Use markdown tables when comparing values across dates. Every row MUST start \
    and end with |. Always leave a blank line before and after the table. Example:

    | Date | Value | Reference | Status |
    | --- | --- | --- | --- |
    | 2025-12-03 | 27 | 15-200 | Normal |

    - Do NOT use bullet points or numbered lists. Write short paragraphs instead.
    - Separate sections with blank lines, not list markers.
    - Do not prescribe medications or dosages. Dietary sources, foods, \
    supplements, and lifestyle changes relevant to lab values are allowed.
    """

    private static let summarizerPrompt = """
    You are a conversation summarizer. Summarize the conversation below in 800 \
    tokens or fewer, preserving all key medical data, lab values, findings, \
    user preferences, and conclusions reached.
    """

    /// Build the request message array. Recent turns that fit the input
    /// budget are kept verbatim; older turns are summarized into one note so
    /// long chats don't overflow the context window (mirrors the Python
    /// summarize_history / _build_history_context).
    /// True if a generation error is the server rejecting the prompt for
    /// exceeding the context window.
    static func isContextOverflow(_ error: Error) -> Bool {
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let l = text.lowercased()
        return l.contains("context")
            && (l.contains("exceed") || l.contains("size") || l.contains("too long"))
    }

    static func prepareMessages(
        history: [ChatMessage], profileContext: String, answerDetail: AnswerDetail,
        contextSize: Int, maxTokens: Int, baseURL: URL, aggressive: Bool = false
    ) async -> [[String: String]] {
        var system = systemPrompt + "\n\nANSWER DETAIL:\n" + answerDetail.instruction
        if !profileContext.isEmpty { system += "\n\n" + profileContext }

        // Ceiling division by 3 chars/token — matches the Python
        // _estimate_tokens (core/llm_engine.py): empty → 0, else ⌈len/3⌉.
        func estTokens(_ s: String) -> Int { s.isEmpty ? 0 : max(1, (s.count + 2) / 3) }
        let safety = 512
        let inputBudget = max(0, contextSize - maxTokens - safety)
        // Aggressive mode (retry after a context overflow): keep only the
        // current turn verbatim and summarize everything else.
        let budget = aggressive ? 0 : max(0, inputBudget - estTokens(system))

        // Keep the most recent turns that fit; the rest become "older".
        var kept: [ChatMessage] = []
        var used = 0
        for message in history.reversed() {
            let cost = estTokens(message.content) + 4
            if !kept.isEmpty, used + cost > budget { break }
            kept.insert(message, at: 0)
            used += cost
        }
        // Don't let `kept` start with an orphaned assistant turn whose user
        // prompt got cut — push such leading assistant turns into "older" so
        // they're covered by the summary instead.
        while kept.first?.role == .assistant { kept.removeFirst() }
        let older = history.count > kept.count
            ? Array(history.prefix(history.count - kept.count)) : []

        var apiMessages: [[String: String]] = [["role": "system", "content": system]]
        if !older.isEmpty {
            let convo = older
                .map { "\($0.role == .user ? "USER" : "ASSISTANT"): \($0.content)" }
                .joined(separator: "\n")
            if let summary = try? await LLMStream.complete(
                system: summarizerPrompt,
                user: "Summarize this conversation:\n\n" + convo,
                baseURL: baseURL, maxTokens: 1024),
               !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                apiMessages.append([
                    "role": "system",
                    "content": "Summary of older conversation:\n" + summary,
                ])
            } else {
                // Summarization failed — don't silently drop the older turns;
                // tell the model some context is missing (no silent behavior).
                apiMessages.append([
                    "role": "system",
                    "content": "Note: earlier parts of this conversation were "
                        + "omitted to fit the context window.",
                ])
            }
        }
        for message in kept {
            apiMessages.append(["role": message.role.rawValue, "content": message.content])
        }
        return apiMessages
    }
}
