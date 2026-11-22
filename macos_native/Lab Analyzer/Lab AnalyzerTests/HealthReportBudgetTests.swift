//
//  HealthReportBudgetTests.swift
//  Lab AnalyzerTests
//
//  The fake server charges 1 token per character; the prompt is injected, so
//  the numbers below do not depend on the real prompt text.
//

import Foundation
import Testing
@testable import Lab_Analyzer

@MainActor
struct HealthReportBudgetTests {
    private let counter = TokenCounter(baseURL: URL(string: "http://127.0.0.1:1")!) { $0.count }
    private let prompt: HealthReportStore.Prompt = { existing, docs in
        "P" + existing + docs.map(\.text).joined()
    }
    // Adds 100 chars between documents: a cost the one-document probe cannot see.
    private let promptWithSeparators: HealthReportStore.Prompt = { existing, docs in
        "P" + existing + docs.map(\.text).joined(separator: String(repeating: "-", count: 100))
    }

    private func doc(_ name: String, _ chars: Int) -> HealthReportStore.Doc {
        (name, String(repeating: "x", count: chars))
    }

    // ctx 10000 ⇒ output 5000 (half the window). Room = 10000 - 5000 - system(1)
    // - prompt(1) - safety(512) - template(32) = 4454.
    private func plan(
        _ docs: [HealthReportStore.Doc], dates: [String: String] = [:], existing: String = "",
        ctx: Int = 10_000, maxTokens: Int = 1024, separators: Bool = false
    ) async -> HealthReportStore.Plan? {
        await HealthReportStore.plan(
            documents: docs, dates: dates, existing: existing, system: "S", contextSize: ctx,
            maxTokens: maxTokens, counter: counter,
            prompt: separators ? promptWithSeparators : prompt)
    }

    @Test func everythingThatFitsIsSent() async throws {
        let docs = [doc("a", 1500), doc("b", 1500)]
        let p = try #require(await plan(docs))
        #expect(p.kept.map(\.name) == ["a", "b"])
        #expect(p.leftOut == 0)
        #expect(p.user == "P" + docs.map(\.text).joined())
    }

    @Test func newestDocumentsAreKeptWhenNotAllFit() async throws {
        let docs = [doc("old", 1500), doc("newest", 1500), doc("mid", 1500), doc("undated", 1500)]
        // Stored as DD/MM/YYYY: a string compare would rank "31/01/2020" above "03/12/2025".
        let dates = ["old": "31/01/2020", "newest": "01/05/2026", "mid": "03/12/2025"]
        let p = try #require(await plan(docs, dates: dates))  // 2 x 1500 fit, 3 x 1500 > 4454
        #expect(p.kept.map(\.name) == ["newest", "mid"])  // file order among the kept
        #expect(p.leftOut == 2)
        // No metadata at all: file order.
        let q = try #require(await plan(docs))
        #expect(q.kept.map(\.name) == ["old", "newest"])
    }

    @Test func dateKeyReadsDDMMYYYYOnly() {
        #expect(HealthReportStore.dateKey("03/12/2025") == 20_251_203)
        #expect(HealthReportStore.dateKey("31/01/2020")! < HealthReportStore.dateKey("03/12/2025")!)
        for bad in ["", "2025-12-03", "32/01/2025", "01/13/2025", "01/01/25", "a/b/cccc"] {
            #expect(HealthReportStore.dateKey(bad) == nil)
        }
    }

    @Test func unparsableDateIsUndated() async throws {
        let docs = [doc("bad", 1500), doc("dated", 1500), doc("also", 1500)]
        let p = try #require(await plan(docs, dates: ["bad": "2025-12-03", "dated": "01/01/2020"]))
        #expect(p.kept.map(\.name) == ["bad", "dated"])  // dated first, then file order
        let q = try #require(await plan(docs, dates: ["bad": "2025-12-03", "also": "01/01/2020"]))
        #expect(q.kept.map(\.name) == ["bad", "also"])  // "also" dated first, then "bad" by file order
    }

    @Test func tooLargeNewestIsSkippedAndOlderOnesStillFit() async throws {
        let docs = [doc("older", 1000), doc("newest", 5000), doc("oldest", 1000)]
        let dates = ["older": "01/01/2024", "newest": "01/01/2026", "oldest": "01/01/2022"]
        let p = try #require(await plan(docs, dates: dates))  // 5000 > room 4454
        #expect(p.kept.map(\.name) == ["older", "oldest"])
        #expect(p.leftOut == 1)
    }

    @Test func finalPromptIsCountedAndOldestKeptDocumentDroppedUntilItFits() async throws {
        let docs = [doc("old", 2200), doc("new", 2200)]
        let dates = ["old": "01/01/2024", "new": "01/01/2026"]
        // Per-document costs sum to 4400 <= 4454, but the real prompt adds a 100-char separator.
        let p = try #require(await plan(docs, dates: dates, separators: true))
        #expect(p.kept.map(\.name) == ["new"])
        #expect(p.leftOut == 1)
    }

    @Test func tinyWindowOrOversizedDocumentFails() async {
        #expect(await plan([doc("a", 10)], ctx: 1000) == nil)  // output 500 + margin > window
        #expect(await plan([doc("a", 5000)]) == nil)  // nothing fits the room
    }

    @Test func outputIsSixteenKFloorCappedAtHalfTheWindow() async throws {
        #expect(try #require(await plan([doc("a", 10)])).output == 5000)
        #expect(try #require(await plan([doc("a", 10)], ctx: 100_000)).output == 16_384)
        #expect(try #require(await plan([doc("a", 10)], ctx: 100_000, maxTokens: 20_000)).output == 20_000)
    }

    @Test func updatePathCountsTheExistingReport() async throws {
        let docs = [doc("a", 1000), doc("b", 1000), doc("c", 1000)]
        let without = try #require(await plan(docs))
        #expect(without.leftOut == 0)  // 3000 <= 4454
        let with = try #require(await plan(docs, existing: String(repeating: "R", count: 2000)))
        #expect(with.leftOut == 1)  // room 4454 - 2000 = 2454: two documents
        #expect(with.user.hasPrefix("P" + String(repeating: "R", count: 2000)))
    }
}
