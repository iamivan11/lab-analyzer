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
}
