//
//  TokenCounter.swift
//  Lab Analyzer
//
//  Exact token counts from the running llama-server (POST /tokenize), cached
//  per server instance. The chars/3 estimate undercounts digits and Cyrillic
//  by ~2x, which overflowed the context window. Pure budget logic stays
//  network-free: callers `measure` the texts once, then pass the returned
//  synchronous `(String) -> Int` into the pure functions.
//

import Foundation

final class TokenCounter {
    private static var current: TokenCounter?

    /// The counter for the server at `baseURL`; a new baseURL (restart, other
    /// model) drops the old cache.
    static func `for`(_ baseURL: URL) -> TokenCounter {
        if let current, current.baseURL == baseURL { return current }
        let fresh = TokenCounter(baseURL: baseURL)
        current = fresh
        return fresh
    }

    /// Forget the cache. LlamaServer.stop() calls it: a restart may reuse the port.
    static func reset() { current = nil }

    typealias Fetch = @Sendable (String) async throws -> Int

    let baseURL: URL
    private let fetch: Fetch
    // Two generations (LRU-ish): a hit in `old` is promoted to `cache`; when
    // `cache` outgrows `maxChars` it becomes `old` and the previous `old` goes.
    // Memory is bounded at ~2 x maxChars of keys; a text in use never drops.
    private var cache: [String: Int] = [:]
    private var old: [String: Int] = [:]
    private var cacheChars = 0
    private let maxChars: Int

    /// `fetch` is injectable for tests; the default asks the server.
    init(baseURL: URL, maxChars: Int = 4_000_000, fetch: Fetch? = nil) {
        self.baseURL = baseURL
        self.maxChars = maxChars
        self.fetch = fetch ?? { try await Self.tokenize($0, baseURL: baseURL) }
    }

    /// Counts for `texts` (cache first, the rest fetched concurrently). The
    /// returned lookup falls back to the chars/3 estimate for any text the
    /// server could not count (unreachable), and for texts not in `texts`.
    /// Fallbacks are not cached, so the next call retries the server.
    func measure(_ texts: [String]) async -> (String) -> Int {
        var table: [String: Int] = [:]
        var missing: [String] = []
        for text in Set(texts) where !text.isEmpty {
            if let n = cache[text] ?? old[text] {
                table[text] = n
                remember(text, n)
            } else {
                missing.append(text)
            }
        }
        var failed = 0
        let fetch = self.fetch
        await withTaskGroup(of: (String, Int?).self) { group in
            for text in missing { group.addTask { (text, try? await fetch(text)) } }
            for await (text, n) in group {
                guard let n else { failed += 1; continue }
                table[text] = n
                remember(text, n)
            }
        }
        if failed > 0 {
            AppLog.log("TOKENS", "/tokenize failed for \(failed) of \(missing.count) texts; using estimate")
        }
        return { table[$0] ?? ChatService.estTokens($0) }
    }

    private func remember(_ text: String, _ n: Int) {
        guard cache.updateValue(n, forKey: text) == nil else { return }
        cacheChars += text.utf8.count
        if cacheChars > maxChars { old = cache; cache = [:]; cacheChars = 0 }
    }

    /// Token count of `text` as the server will see it (default `parse_special`).
    private nonisolated static func tokenize(_ text: String, baseURL: URL) async throws -> Int {
        struct Reply: Decodable { let tokens: [Int] }
        var request = URLRequest(url: baseURL.appendingPathComponent("tokenize"))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["content": text])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(Reply.self, from: data).tokens.count
    }
}
