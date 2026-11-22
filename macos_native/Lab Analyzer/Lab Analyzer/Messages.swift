//
//  Messages.swift
//  Lab Analyzer
//
//  Centralised user-facing error messages — the Swift counterpart of the
//  Python app's core/messages.py. Single source of truth: rewording a
//  message is a one-file edit. Two substring classifiers mirror the Python
//  ones: llama-server stderr → model-load message, and in-flight chat
//  error → friendly generation message.
//
//  Convention (kept identical to Python): each message is two sentences —
//  what went wrong, then the recommended action.
//

import Foundation

enum Messages {

    // MARK: Model server (load failures classified from llama.cpp stderr)

    static let modelNotEnoughMemory =
        "Not enough memory to load this model. "
        + "Try a smaller model or lower Context Window in Settings."
    static let modelArchUnsupported =
        "This model architecture isn't supported. "
        + "Pick a different model from the Models tab."
    static let modelFileInvalid =
        "Model file is corrupted or invalid. "
        + "Delete it from the Models tab and download it again."
    static let modelContextTooLarge =
        "Context size too large for available memory. "
        + "Lower Context Window in Settings and reload the model."
    static let modelLoadTimeout =
        "Model is taking too long to load. Reload the model or restart the app."
    /// Generic fallback when stderr matched no known failure pattern.
    static let modelExitedUnexpectedly = "llama-server exited unexpectedly."

    static let modelNotLoaded = "No model is loaded. Load one in Models first."

    /// The single-slot model is already busy with another section's work.
    static let modelBusy =
        "The model is busy with another task. "
        + "Wait for it to finish or cancel it, then try again."

    // MARK: Chat generation (in-flight LLM errors)

    static let chatTokenLimitNoResponse =
        "Model used all available tokens on reasoning and produced no response. "
        + "Try increasing Answer Detail in Settings or simplifying your question."
    static let chatEmptyResponse =
        "Model produced no response. Try sending the message again."
    static let chatInterruptedOnClose =
        "Generation was interrupted because the app was closing. "
        + "Send the message again after reopening."
    static let chatContextTooLarge =
        "This request does not fit in the current context window. "
        + "Increase Context Window in Settings or reduce the attached/history content."
    static let chatLocalModelStopped =
        "The local model stopped during generation. Reload the model and try again."
    static let chatLocalModelConnection =
        "Connection to the local model was interrupted during generation. "
        + "Try again; if it repeats, reload the model."
    static let chatLocalModelMemory =
        "The local model ran out of memory or failed during generation. "
        + "Lower Context Window or Answer Detail, or load a smaller model."

    // MARK: Health report

    static let healthReportTruncated =
        "The report was cut off because the model reached its token limit, "
        + "so it was not saved. Use fewer documents or increase Answer Detail "
        + "in Settings, then try again."
    static let healthReportNoRoom = "The context window is too small for this report."
    static let healthReportIncomplete =
        "The model stopped before finishing the report, so it was not saved. "
        + "Try again."

    // MARK: Substring classifier (mirror of Python classify_by_substring)

    /// First pattern whose any needle appears in `text` (case-insensitive)
    /// wins. Returns its message, or nil if nothing matched.
    private static func classify(
        _ text: String, _ patterns: [(needles: [String], message: String)]
    ) -> String? {
        let haystack = text.lowercased()
        for pattern in patterns where pattern.needles.contains(where: haystack.contains) {
            return pattern.message
        }
        return nil
    }

    // MARK: Model-load failure (llama-server stderr → message)

    private static let stderrFailurePatterns: [(needles: [String], message: String)] = [
        (
            [
                "failed to allocate buffer",
                "ggml_metal_graph_compute: command buffer",
                "out of memory",
                "memorystatus",
                "killed",
            ],
            modelNotEnoughMemory
        ),
        (["unknown model architecture"], modelArchUnsupported),
        (["magic doesn't match", "gguf_init_from_file", "error loading model"], modelFileInvalid),
        (["failed to create kv cache"], modelContextTooLarge),
    ]

    /// Map captured llama-server stderr to a concise user-facing message, or
    /// nil if no known failure mode matched.
    static func classifyModelLoadFailure(_ stderr: String) -> String? {
        guard !stderr.isEmpty else { return nil }
        return classify(stderr, stderrFailurePatterns)
    }

    // MARK: Chat generation error (in-flight error text → message)

    private static let generationErrorPatterns: [(needles: [String], message: String)] = [
        (
            ["out of memory", "oom", "memory", "metal", "kv-cache", "compute error"],
            chatLocalModelMemory
        ),
        (
            ["llm server is not running", "server is not running", "not running"],
            chatLocalModelStopped
        ),
        (
            ["connecterror", "readerror", "remoteprotocolerror", "connection", "disconnected"],
            chatLocalModelConnection
        ),
        (
            ["context", "token", "length", "exceed", "too long", "413", "400"],
            chatContextTooLarge
        ),
    ]

    /// Map an in-flight chat error's text to a friendly actionable message,
    /// or nil to fall back to the raw error.
    static func classifyGenerationError(_ text: String) -> String? {
        classify(text, generationErrorPatterns)
    }
}
