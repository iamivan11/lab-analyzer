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

    static let summaryMaxTokens = 1024
    static let safetyTokens = 512
    /// Chat-template tokens around one request (role markers, BOS, generation prompt).
    static let templateTokens = 32
    /// Share of the context window the retrieved document excerpts may take.
    private static let ragShare = 0.33

    /// Token budget for retrieved excerpts (one number, used by DocumentIndex).
    static func ragBudget(contextSize: Int) -> Int {
        max(256, Int(Double(contextSize) * ragShare))
    }

    /// In-memory summary of the oldest `covered` messages of one chat.
    /// `lastID` is the id of message `covered - 1`, to detect a changed history.
    struct Summary {
        let covered: Int
        let lastID: UUID
        let text: String

        /// `covered` if this summary still matches `history`, else 0.
        func validCovered(in history: [ChatMessage]) -> Int {
            covered > 0 && covered < history.count && history[covered - 1].id == lastID
                ? covered : 0
        }
    }
    /// Latest summary per chat id.
    static var summaries: [UUID: Summary] = [:]

    /// True if a generation error is the server rejecting the prompt for
    /// exceeding the context window.
    static func isContextOverflow(_ error: Error) -> Bool {
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let l = text.lowercased()
        return l.contains("context")
            && (l.contains("exceed") || l.contains("size") || l.contains("too long"))
    }

    /// Fallback estimate when the server can't count (see TokenCounter):
    /// ceiling division by 3 chars/token — matches the Python
    /// _estimate_tokens (core/llm_engine.py): empty → 0, else ⌈len/3⌉.
    static func estTokens(_ s: String) -> Int { s.isEmpty ? 0 : max(1, (s.count + 2) / 3) }

    /// Index of the oldest message kept verbatim: the newest turns that fit
    /// `budget` tokens (the last one always stays), never starting on an
    /// orphaned assistant turn (it joins the summarized part instead).
    static func windowStart(
        _ history: [ChatMessage], budget: Int, tokens: (String) -> Int = estTokens
    ) -> Int {
        var start = history.count
        var used = 0
        for message in history.reversed() {
            let cost = tokens(message.content) + 4
            if start < history.count, used + cost > budget { break }
            start -= 1
            used += cost
        }
        while start < history.count, history[start].role == .assistant { start += 1 }
        return start
    }

    /// Messages `[0, start)` fall out of the window. A cached summary covering
    /// `covered` of them needs only `[covered, start)` folded in (empty when it
    /// covers exactly `start`). One covering more than `start` is ignored: the
    /// window grew (bigger context), so those messages go back to verbatim.
    static func foldRange(start: Int, covered: Int) -> Range<Int> {
        (covered <= start ? covered : 0)..<start
    }

    /// Oldest-first chunks of at most `maxTokens` each; one over-long line is
    /// cut in proportion to its token count.
    static func chunks(
        of lines: [String], maxTokens: Int, tokens: (String) -> Int = estTokens
    ) -> [[String]] {
        var result: [[String]] = []
        var used = 0
        for var line in lines {
            var cost = tokens(line)
            if cost > maxTokens {
                line = String(line.prefix(line.count * maxTokens / cost))
                cost = maxTokens
            }
            if result.isEmpty || used + cost > maxTokens {
                result.append([])
                used = 0
            }
            result[result.count - 1].append(line)
            used += cost
        }
        return result
    }

    /// The summarizer's user message: optional prior summary, then the turns.
    private static func summaryUser(prior summary: String, chunk: [String]) -> String {
        let prior = summary.isEmpty ? "" : "Summary of earlier turns:\n\(summary)\n\nLater turns:\n"
        return "Summarize this conversation:\n\n" + prior + chunk.joined(separator: "\n")
    }

    /// Chunks of `lines` sized to what is left of the window after the prior
    /// summary, the new summary, the prompt wrapper, the template and a margin.
    static func summarizerChunks(
        _ lines: [String], contextSize: Int, counter: TokenCounter
    ) async -> [[String]] {
        let wrapper = summaryUser(prior: "-", chunk: [])
        var tokens = await counter.measure(lines + [summarizerPrompt, wrapper])
        let room = max(256, contextSize - 2 * summaryMaxTokens - safetyTokens - templateTokens
                       - tokens(summarizerPrompt) - tokens(wrapper))
        // +1 per line: the "\n" that joins it to the next.
        var cost: (String) -> Int = { tokens($0) + 1 }
        // A cut prefix is not uniformly dense, so re-measure and cut again (bounded).
        var lines = lines
        for _ in 0..<4 where lines.contains(where: { cost($0) > room }) {
            lines = lines.map { line in
                let c = cost(line)
                return c > room ? String(line.prefix(line.count * room / c)) : line
            }
            tokens = await counter.measure(lines)
            cost = { tokens($0) + 1 }
        }
        return chunks(of: lines, maxTokens: room, tokens: cost)
    }

    /// Fold `messages` into `summary`, oldest first, in chunks that fit the
    /// context window. nil if any summarizer call fails.
    private static func foldSummary(
        _ summary: String, messages: ArraySlice<ChatMessage>, contextSize: Int, baseURL: URL
    ) async -> String? {
        var summary = summary
        let lines = messages.map { "\($0.role == .user ? "USER" : "ASSISTANT"): \($0.content)" }
        for chunk in await summarizerChunks(
            lines, contextSize: contextSize, counter: TokenCounter.for(baseURL)) {
            guard let next = try? await LLMStream.complete(
                system: summarizerPrompt,
                user: summaryUser(prior: summary, chunk: chunk),
                baseURL: baseURL, maxTokens: summaryMaxTokens),
                !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            summary = next
        }
        return summary
    }

    /// Build the request message array. Recent turns that fit the input
    /// budget are kept verbatim; older turns are summarized into one note so
    /// long chats don't overflow the context window (mirrors the Python
    /// summarize_history / _build_history_context). The summary is cached per
    /// chat and only extended when more messages fall out of the window.
    static func prepareMessages(
        history: [ChatMessage], profileContext: String, answerDetail: AnswerDetail,
        contextSize: Int, maxTokens: Int, baseURL: URL, chatID: UUID, aggressive: Bool = false
    ) async -> [[String: String]] {
        var system = systemPrompt + "\n\nANSWER DETAIL:\n" + answerDetail.instruction
        if !profileContext.isEmpty { system += "\n\n" + profileContext }

        let inputBudget = max(0, contextSize - maxTokens - safetyTokens)
        // Aggressive mode (retry after a context overflow): keep only the
        // current turn verbatim and summarize everything else.
        let tokens = await TokenCounter.for(baseURL).measure([system] + history.map(\.content))
        let budget = aggressive ? 0 : max(0, inputBudget - tokens(system))

        // If everything fits there is no summary; otherwise reserve room for it.
        var start = windowStart(history, budget: budget, tokens: tokens)
        if start > 0 { start = windowStart(history, budget: budget - summaryMaxTokens, tokens: tokens) }

        var apiMessages: [[String: String]] = [["role": "system", "content": system]]
        if start > 0 {
            let cached = summaries[chatID]
            let fold = foldRange(start: start, covered: cached?.validCovered(in: history) ?? 0)
            let base = fold.lowerBound > 0 ? cached?.text ?? "" : ""
            if let summary = await foldSummary(
                base, messages: history[fold], contextSize: contextSize, baseURL: baseURL) {
                summaries[chatID] = Summary(
                    covered: start, lastID: history[start - 1].id, text: summary)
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
        for message in history[start...] {
            apiMessages.append(["role": message.role.rawValue, "content": message.content])
        }
        return apiMessages
    }
}
