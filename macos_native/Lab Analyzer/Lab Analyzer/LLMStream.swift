//
//  LLMStream.swift
//  Lab Analyzer
//
//  Low-level streaming against llama-server's OpenAI-compatible
//  /v1/chat/completions endpoint. Shared by the chat and the health
//  report; both just supply messages and read content deltas.
//

import Foundation

enum LLMStream {
    /// Retry a transient-failing async operation up to `attempts` times with
    /// exponential backoff — mirrors the Python http_client.post_with_retries.
    /// Non-transient errors (HTTP errors, cancellation) propagate immediately.
    static func withRetries<T>(
        attempts: Int = 3, _ operation: () async throws -> T
    ) async throws -> T {
        var delay: UInt64 = 400_000_000  // 0.4 s
        var lastError: Error = LlamaError.message("Request failed.")
        for attempt in 1...attempts {
            do { return try await operation() }
            catch {
                if isCancellation(error) { throw CancellationError() }
                lastError = error
                if attempt == attempts || !isTransient(error) { throw error }
                try await Task.sleep(nanoseconds: delay)
                delay *= 2
            }
        }
        throw lastError
    }

    /// URLSession reports a cancelled task as URLError(.cancelled), not
    /// CancellationError.
    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || Task.isCancelled
            || (error as? URLError)?.code == .cancelled
    }

    private static func isTransient(_ error: Error) -> Bool {
        guard let e = error as? URLError else { return false }
        switch e.code {
        case .timedOut, .cannotConnectToHost, .networkConnectionLost,
             .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed,
             .resourceUnavailable:
            // Connectivity failures only. .badServerResponse is excluded: for
            // a local llama-server it means a malformed/unparseable response,
            // which is usually deterministic — retrying just reproduces it.
            return true
        default:
            return false
        }
    }

    /// Body for every chat and vision call. Qwen3.5/3.6 think by default; thinking
    /// off keeps the whole token budget for the answer. `jsonSchema`, when
    /// given, is enforced server-side (strict response_format) and sends no
    /// presence penalty, which would punish the repeated JSON keys. Extraction
    /// must be repeatable: `temperature` pins sampling (0 = greedy) and a
    /// `jsonSchema` implies 0; nil keeps the server default (chat, reports).
    static func requestBody(
        messages: [[String: Any]], maxTokens: Int, stream: Bool,
        jsonSchema: [String: Any]? = nil, temperature: Double? = nil
    ) -> [String: Any] {
        var body: [String: Any] = [
            "model": "local",
            "messages": messages,
            "stream": stream,
            "max_tokens": maxTokens,
            "chat_template_kwargs": ["enable_thinking": false],
        ]
        if let temperature = temperature ?? (jsonSchema == nil ? nil : 0) {
            body["temperature"] = temperature
        }
        if let jsonSchema {
            body["presence_penalty"] = 0
            body["response_format"] = [
                "type": "json_schema",
                "json_schema": ["name": "schema", "schema": jsonSchema, "strict": true],
            ]
        }
        return body
    }

    /// Qwen3.5 sometimes leaks a think block into `content` although thinking is
    /// off, e.g. "<answer>\n</think>\n\n<answer again>". Keep only the text after
    /// the last "</think>" (this also drops a leading "<think>...</think>").
    static func stripThink(_ text: String) -> String {
        guard let close = text.range(of: "</think>", options: .backwards) else { return text }
        return String(text[close.upperBound...].drop(while: \.isWhitespace))
    }

    /// `stripThink` for a stream. Text before a "</think>" is already shown when
    /// the tag arrives, so `reset` tells the caller to discard what it showed.
    struct ThinkStripper {
        private var raw = ""
        private var shown = ""
        private var leaked = false

        mutating func push(_ delta: String) -> (reset: Bool, text: String) {
            raw += delta
            // A tag finished by this delta starts at most 7 characters before it.
            if !leaked, raw.suffix(delta.count + 7).contains("</think>") { leaked = true }
            guard leaked else { shown += delta; return (false, delta) }
            let clean = LLMStream.stripThink(raw)
            defer { shown = clean }
            if clean.hasPrefix(shown) { return (false, String(clean.dropFirst(shown.count))) }
            return (true, clean)
        }
    }

    /// Stream content deltas for a raw message array into `onDelta`; returns
    /// the server's `finish_reason` ("stop", "length", ...) so callers can
    /// detect truncation. Throws `CancellationError` when the task is
    /// cancelled — an AsyncThrowingStream would just end silently, which
    /// callers cannot tell from completion. `onReset` fires when a leaked think
    /// block makes already-delivered text void (see `ThinkStripper`).
    @discardableResult
    static func stream(
        messages: [[String: String]], baseURL: URL, maxTokens: Int,
        onReset: () -> Void = {}, onDelta: (String) -> Void
    ) async throws -> String? {
        do {
            let body = requestBody(messages: messages, maxTokens: maxTokens, stream: true)
            var request = URLRequest(
                url: baseURL.appendingPathComponent("v1/chat/completions"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            // Large prompts (e.g. a Health Report over every parsed
            // document) can spend minutes in prefill before the first
            // token. The default 60 s request timeout aborts that with
            // -1001; allow up to 10 min of idle, mirroring the Python
            // httpx read timeout of 600 s.
            request.timeoutInterval = 600

            // Retry only the connection setup (before any token is
            // yielded). A drop mid-stream isn't retried — partial
            // output already exists.
            let (bytes, response) = try await withRetries {
                try await URLSession.shared.bytes(for: request)
            }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                // Drain the body so the server's real reason (e.g.
                // "exceeds the available context size") reaches the user.
                var body = ""
                for try await line in bytes.lines { body += line }
                throw LlamaError.message(serverError(status: http.statusCode, body: body))
            }
            var yielded = false
            var finishReason: String?
            var stripper = ThinkStripper()
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data:") else { continue }
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                if let reason = self.finishReason(from: payload) { finishReason = reason }
                if let delta = contentDelta(from: payload), !delta.isEmpty {
                    yielded = true
                    let out = stripper.push(delta)
                    if out.reset { onReset() }
                    if !out.text.isEmpty { onDelta(out.text) }
                }
            }
            try Task.checkCancellation()
            // Model burned its whole budget on reasoning and emitted no
            // content — surface the actionable message instead of an
            // empty bubble (mirrors Python's CHAT_TOKEN_LIMIT_NO_RESPONSE).
            if !yielded, finishReason == "length" {
                throw FriendlyError(Messages.chatTokenLimitNoResponse)
            }
            return finishReason
        } catch {
            throw isCancellation(error) ? CancellationError() : error
        }
    }

    /// Convenience for a single system + user turn.
    @discardableResult
    static func stream(
        system: String, user: String, baseURL: URL, maxTokens: Int,
        onReset: () -> Void = {}, onDelta: (String) -> Void
    ) async throws -> String? {
        try await stream(
            messages: [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
            baseURL: baseURL, maxTokens: maxTokens, onReset: onReset, onDelta: onDelta
        )
    }

    /// Non-streaming completion that returns the full message content.
    /// `jsonSchema`, when given, is sent as a strict response_format so the
    /// model must emit conforming JSON.
    static func complete(
        system: String, user: String, baseURL: URL,
        maxTokens: Int, jsonSchema: [String: Any]? = nil, timeout: TimeInterval = 600
    ) async throws -> String {
        try await completion(
            system: system, user: user, baseURL: baseURL, maxTokens: maxTokens,
            jsonSchema: jsonSchema, timeout: timeout
        ).content
    }

    /// Like `complete`, plus the server's `finish_reason` ("stop" = finished
    /// cleanly, "length" = truncated at `maxTokens`).
    static func completion(
        system: String, user: String, baseURL: URL,
        maxTokens: Int, jsonSchema: [String: Any]? = nil, timeout: TimeInterval = 600,
        temperature: Double? = nil
    ) async throws -> (content: String, finishReason: String?) {
        let body = requestBody(
            messages: [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
            maxTokens: maxTokens, stream: false, jsonSchema: jsonSchema, temperature: temperature)
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = timeout

        let (data, response) = try await withRetries {
            try await URLSession.shared.data(for: request)
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let body = String(data: data, encoding: .utf8) ?? ""
            throw LlamaError.message(serverError(status: code, body: body))
        }
        guard
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choices = obj["choices"] as? [[String: Any]],
            let message = choices.first?["message"] as? [String: Any],
            let content = message["content"] as? String
        else {
            throw LlamaError.message("Could not read the model's response.")
        }
        return (stripThink(content), choices.first?["finish_reason"] as? String)
    }

    /// Pull llama-server's `error.message` out of a non-200 body, or fall
    /// back to the status code.
    static func serverError(status: Int, body: String) -> String {
        if let data = body.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = obj["error"] as? [String: Any],
           let message = error["message"] as? String, !message.isEmpty {
            return message
        }
        return "Server returned HTTP \(status)."
    }

    static func contentDelta(from json: String) -> String? {
        guard
            let data = json.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choices = obj["choices"] as? [[String: Any]],
            let delta = choices.first?["delta"] as? [String: Any],
            let content = delta["content"] as? String
        else { return nil }
        return content
    }

    /// The `finish_reason` of the first choice, if present in this frame
    /// (e.g. "stop", "length"). nil for ordinary content frames.
    static func finishReason(from json: String) -> String? {
        guard
            let data = json.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choices = obj["choices"] as? [[String: Any]],
            let reason = choices.first?["finish_reason"] as? String
        else { return nil }
        return reason
    }
}

/// An error whose text is already a finished, user-facing message — the chat
/// view shows it verbatim instead of running it through the error classifier.
struct FriendlyError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
