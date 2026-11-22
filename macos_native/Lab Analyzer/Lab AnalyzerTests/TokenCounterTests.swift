//
//  TokenCounterTests.swift
//  Lab AnalyzerTests
//
//  No live llama-server: the fetch is faked, or the port is dead.
//

import Foundation
import Testing
@testable import Lab_Analyzer

@MainActor
struct TokenCounterTests {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        func add(_ text: String) { lock.lock(); seen.append(text); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return seen }
    }

    // The fake counts 1 token per digit, 0 for everything else.
    private let perDigit: (String) -> Int = { $0.filter(\.isNumber).count }

    private func deadURL() throws -> URL {
        URL(string: "http://127.0.0.1:\(try LlamaServer.findFreePort())")!
    }

    @Test func cacheHitAvoidsASecondCall() async {
        let calls = Calls()
        let counter = TokenCounter(baseURL: URL(string: "http://127.0.0.1:1")!) { text in
            calls.add(text)
            return text.count * 10
        }
        let first = await counter.measure(["ab", "ab", "cde", ""])
        #expect(first("ab") == 20 && first("cde") == 30)
        #expect(calls.all.sorted() == ["ab", "cde"])  // duplicate and empty not fetched
        let second = await counter.measure(["cde", "ab", "f"])
        #expect(second("ab") == 20)
        #expect(calls.all.sorted() == ["ab", "cde", "f"])  // only the new text
    }

    @Test func unreachableServerFallsBackToEstimate() async throws {
        let counter = TokenCounter(baseURL: try deadURL())
        let text = String(repeating: "x", count: 30)
        let tokens = await counter.measure([text])
        #expect(tokens(text) == ChatService.estTokens(text))
        #expect(tokens("") == 0)
    }

    @Test func counterIsPerServerInstance() {
        let a = URL(string: "http://127.0.0.1:1111")!
        let b = URL(string: "http://127.0.0.1:2222")!
        #expect(TokenCounter.for(a) === TokenCounter.for(a))
        #expect(TokenCounter.for(a) !== TokenCounter.for(b))  // new baseURL: fresh cache
        let before = TokenCounter.for(b)
        TokenCounter.reset()
        #expect(TokenCounter.for(b) !== before)
    }

    @Test func packingStopsAtTheTokenBudget() {
        // 4 digits each, separator costs 0: budget 10 fits two entries, not three.
        let entries = ["1234", "5678", "9012", "3456"]
        #expect(DocumentIndex.pack(entries, budget: 10, tokens: perDigit) == Array(entries.prefix(2)))
        #expect(DocumentIndex.pack(entries, budget: 100, tokens: perDigit) == entries)
        // Same char count, but digits are dear: letters are free, so all fit.
        let words = ["abcd", "efgh", "ijkl"]
        #expect(DocumentIndex.pack(words, budget: 1, tokens: perDigit) == words)
        // The first entry stays even when it alone is over budget.
        #expect(DocumentIndex.pack(entries, budget: 1, tokens: perDigit) == ["1234"])
        #expect(DocumentIndex.pack([], budget: 10, tokens: perDigit).isEmpty)
    }

    @Test func windowAndChunksUseTheInjectedCounter() {
        let h = (0..<5).map {
            ChatMessage(role: $0 % 2 == 0 ? .user : .assistant, content: "1234567890")
        }
        // 10 digits + 4 per message = 14 each, same shape as the chars/3 tests.
        #expect(ChatService.windowStart(h, budget: 14 * 3, tokens: perDigit) == 2)
        let lines = Array(repeating: "1234567890", count: 5)
        #expect(ChatService.chunks(of: lines, maxTokens: 20, tokens: perDigit).map(\.count) == [2, 2, 1])
        // 40 digits against 20 tokens: cut to half.
        let cut = ChatService.chunks(of: [String(repeating: "7", count: 40)], maxTokens: 20, tokens: perDigit)
        #expect(cut == [[String(repeating: "7", count: 20)]])
    }

    @Test func cacheEvictsColdTextsButKeepsHotOnes() async {
        let calls = Calls()
        // maxChars 10, 6-char texts: the cache rotates on every second insert.
        let counter = TokenCounter(baseURL: URL(string: "http://127.0.0.1:1")!, maxChars: 10) { text in
            calls.add(text)
            return 1
        }
        for text in ["aaaaaa", "bbbbbb", "aaaaaa", "cccccc", "aaaaaa", "bbbbbb"] {
            _ = await counter.measure([text])
        }
        // "aaaaaa" stays hot throughout; only the cold "bbbbbb" is fetched twice.
        #expect(calls.all == ["aaaaaa", "bbbbbb", "cccccc", "bbbbbb"])
    }

    // Fake server: the summarizer prompt costs 100 tokens, its wrapper 50, any other text its length.
    private func summarizerCounter() -> TokenCounter {
        TokenCounter(baseURL: URL(string: "http://127.0.0.1:1")!) { text in
            if text.hasPrefix("You are a conversation summarizer") { return 100 }
            if text.hasPrefix("Summarize this conversation") { return 50 }
            return text.count
        }
    }

    // room = ctx - 2 x summary - safety - template - prompt(100) - wrapper(50)
    private func ctx(room: Int) -> Int {
        2 * ChatService.summaryMaxTokens + ChatService.safetyTokens + ChatService.templateTokens + 150 + room
    }

    @Test func summarizerRoomLeavesSpaceForPromptWrapperAndJoiningNewlines() async {
        let counter = summarizerCounter()
        // Room 300. Two 148-token lines plus 2 newlines = 298 fit; ignoring the 150
        // of prompt overhead (room 450) all three would have fit one chunk.
        let fit = Array(repeating: String(repeating: "x", count: 148), count: 3)
        let a = await ChatService.summarizerChunks(fit, contextSize: ctx(room: 300), counter: counter)
        #expect(a.map(\.count) == [2, 1])
        // Two 150-token lines are 300 without newlines but 302 with them.
        let tight = Array(repeating: String(repeating: "x", count: 150), count: 3)
        let b = await ChatService.summarizerChunks(tight, contextSize: ctx(room: 300), counter: counter)
        #expect(b.map(\.count) == [1, 1, 1])
    }

    @Test func overlongLineIsMeasuredAgainAfterTheCutAndCutAgain() async {
        // Dense head: each "9" costs 2 tokens, other chars 1. Room 256 (floor at ctx 0).
        let counter = TokenCounter(baseURL: URL(string: "http://127.0.0.1:1")!) { text in
            text.count + text.filter { $0 == "9" }.count
        }
        let line = String(repeating: "9", count: 150) + String(repeating: "1", count: 450)
        // One proportional cut leaves 204 chars (150 nines + 54 ones) = 354 tokens.
        let once = String(line.prefix(line.count * 256 / 751))
        #expect(once.count + once.filter { $0 == "9" }.count > 256)
        let chunks = await ChatService.summarizerChunks([line], contextSize: 0, counter: counter)
        let kept = try! #require(chunks.first?.first)
        #expect(chunks.count == 1)
        #expect(kept.count + kept.filter { $0 == "9" }.count + 1 <= 256)
    }
}
