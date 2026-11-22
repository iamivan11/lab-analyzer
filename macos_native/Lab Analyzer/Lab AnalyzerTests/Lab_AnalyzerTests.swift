//
//  Lab_AnalyzerTests.swift
//  Lab AnalyzerTests
//
//  Created by Ivan on 04.06.2026.
//

import Foundation
import Testing
@testable import Lab_Analyzer

// Serialized: the ChatService summary cache is shared, process-wide state.
@Suite(.serialized)
struct Lab_AnalyzerTests {

    // Guards the real medical-data folder: under tests the data dir must be a
    // temp folder. The host app reads dataDir at launch, before any test runs.
    @Test func dataDirIsIsolatedUnderTests() {
        #expect(ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil)
        #expect(!AppPaths.dataDir.path.contains("Application Support"))
    }

    @Test func finishReasonParsedFromFinalChunkOnly() {
        let content = #"{"choices":[{"delta":{"content":"hi"},"finish_reason":null}]}"#
        let last = #"{"choices":[{"delta":{},"finish_reason":"length"}]}"#
        #expect(LLMStream.finishReason(from: content) == nil)
        #expect(LLMStream.finishReason(from: last) == "length")
    }

    // No server needed: a cancelled task must throw, not end quietly.
    @Test func streamThrowsCancellationErrorWhenCancelled() async {
        let task = Task {
            try await LLMStream.stream(
                messages: [], baseURL: URL(string: "http://127.0.0.1:9")!, maxTokens: 1
            ) { _ in }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func sanitizedPageKeptOnlyOnCleanStopAndEnoughText() {
        let raw = String(repeating: "x", count: 1000)
        let ok = String(repeating: "x", count: 600)
        #expect(DocumentParser.keepSanitized(ok, finishReason: "stop", raw: raw))
        #expect(!DocumentParser.keepSanitized(ok, finishReason: "length", raw: raw))
        #expect(!DocumentParser.keepSanitized(ok, finishReason: nil, raw: raw))
        #expect(!DocumentParser.keepSanitized(String(repeating: "x", count: 399), finishReason: "stop", raw: raw))
        #expect(!DocumentParser.keepSanitized("  \n", finishReason: "stop", raw: raw))
    }

    @MainActor
    @Test func skippedDocumentKeepsLastGoodEntryOrStaysAbsent() {
        let old = DocEntry(sourceDoc: "a.pdf", measurements: [])
        let new = DocEntry(sourceDoc: "b.pdf", measurements: [])
        let merged = BiomarkerStore.merge(
            ["b": new], skipped: ["a", "c"], previous: ["a": old, "gone": old])
        #expect(Set(merged.keys) == ["a", "b"])  // "c" had no previous; "gone" is pruned
    }

    @MainActor
    @Test func outcomeKeepsChartsUnlessNothingToShow() {
        #expect(BiomarkerStore.outcome(failed: 0, total: 3, hasData: true) == (.idle, nil))
        #expect(BiomarkerStore.outcome(failed: 2, total: 5, hasData: true)
            == (.idle, "2 of 5 documents not extracted: output cut off or unreadable."))
        #expect(BiomarkerStore.outcome(failed: 3, total: 3, hasData: true)
            == (.idle, "No document extracted. Showing previous results."))
        #expect(BiomarkerStore.outcome(failed: 3, total: 3, hasData: false)
            == (.failed("No document extracted: output cut off or unreadable."), nil))
    }

    // MARK: Context budget

    @MainActor
    @Test func effectiveContextIsOneNumberForServerAndLabel() {
        #expect(SettingsStore.effectiveContext(setting: 0, modelMax: 262_144) == 32_768)
        #expect(SettingsStore.effectiveContext(setting: 0, modelMax: 8192) == 8192)
        #expect(SettingsStore.effectiveContext(setting: 16_384, modelMax: 262_144) == 16_384)
        #expect(SettingsStore.contextLabel(0) == "Auto (32K)")
    }

    private func turns(_ count: Int, chars: Int) -> [ChatMessage] {
        (0..<count).map {
            ChatMessage(role: $0 % 2 == 0 ? .user : .assistant,
                        content: String(repeating: "x", count: chars))
        }
    }

    // 30 chars ⇒ 10 tokens + 4 per message = 14.
    @MainActor
    @Test func windowKeepsNewestTurnsThatFitAndNeverStartsOnAssistant() {
        let h = turns(5, chars: 30)  // u a u a u
        #expect(ChatService.windowStart(h, budget: 1000) == 0)
        #expect(ChatService.windowStart(h, budget: 14 * 3) == 2)
        #expect(ChatService.windowStart(h, budget: 14 * 2) == 4)  // a(3) dropped: orphan
        #expect(ChatService.windowStart(h, budget: 0) == 4)  // current turn always stays
    }

    @MainActor
    @Test func foldRangeCoversOnlyWhatFellOutSinceTheCachedSummary() {
        #expect(ChatService.foldRange(start: 4, covered: 0) == 0..<4)
        #expect(ChatService.foldRange(start: 4, covered: 2) == 2..<4)
        #expect(ChatService.foldRange(start: 4, covered: 4).isEmpty)  // cache hit
        #expect(ChatService.foldRange(start: 2, covered: 4) == 0..<2)  // window grew: cache ignored
    }

    @MainActor
    @Test func summaryValidOnlyForTheHistoryItCovers() {
        let h = turns(5, chars: 3)
        let s = ChatService.Summary(covered: 4, lastID: h[3].id, text: "s")
        #expect(s.validCovered(in: h) == 4)
        #expect(s.validCovered(in: Array(h.prefix(4))) == 0)  // must leave the current turn
        var edited = h
        edited[3] = ChatMessage(role: .assistant, content: "other")
        #expect(s.validCovered(in: edited) == 0)
    }

    @MainActor
    @Test func summarizerChunksFitAndCutOverlongLine() {
        let lines = Array(repeating: String(repeating: "x", count: 30), count: 5)  // 10 tokens each
        #expect(ChatService.chunks(of: lines, maxTokens: 20).map(\.count) == [2, 2, 1])
        let cut = ChatService.chunks(of: [String(repeating: "x", count: 900)], maxTokens: 20)
        #expect(cut == [[String(repeating: "x", count: 60)]])
        #expect(ChatService.chunks(of: [], maxTokens: 20).isEmpty)
    }

    // A port nothing listens on: any summarizer call fails and shows up as the "omitted" note.
    private func deadURL() throws -> URL {
        URL(string: "http://127.0.0.1:\(try LlamaServer.findFreePort())")!
    }
    // 3000 chars ⇒ 1004 tokens per turn. Budget 3022 keeps 3 turns, but 1024 of
    // it is reserved for the summary, leaving only the last one verbatim.
    @MainActor private func prepare(_ h: [ChatMessage], chatID: UUID) async throws -> [[String: String]] {
        let system = ChatService.systemPrompt + "\n\nANSWER DETAIL:\n" + AnswerDetail.short.instruction
        return try await ChatService.prepareMessages(
            history: h, profileContext: "", answerDetail: .short,
            contextSize: 3022 + ChatService.estTokens(system) + 100 + 512, maxTokens: 100,
            baseURL: deadURL(), chatID: chatID)
    }

    @MainActor
    @Test func cachedSummaryIsReusedWithoutAModelCall() async throws {
        let h = turns(5, chars: 3000)
        let id = UUID()
        ChatService.summaries[id] = .init(covered: 4, lastID: h[3].id, text: "CACHED")
        let msgs = try await prepare(h, chatID: id)
        #expect(msgs.count == 3)  // system, summary, current turn
        #expect(msgs[1]["content"] == "Summary of older conversation:\nCACHED")
        #expect(msgs[2]["content"] == h[4].content)
    }

    @MainActor
    @Test func staleSummaryIsNotReused() async throws {
        let h = turns(5, chars: 3000)
        let id = UUID()
        ChatService.summaries[id] = .init(covered: 4, lastID: UUID(), text: "STALE")
        let msgs = try await prepare(h, chatID: id)
        #expect(msgs[1]["content"]?.hasPrefix("Note: earlier parts") == true)  // refold failed
        #expect(ChatService.summaries[id]?.text == "STALE")  // failed refold keeps the old entry
        #expect(msgs.count == 3)
    }

    @MainActor
    @Test func shortChatIsSentWholeWithoutSummary() async throws {
        let h = turns(3, chars: 30)
        let msgs = try await prepare(h, chatID: UUID())
        #expect(msgs.count == 4)  // system + 3 turns
        #expect(msgs.dropFirst().map { $0["role"] } == ["user", "assistant", "user"])
    }

    @MainActor
    @Test func deletingChatsEvictsTheirSummaries() {
        let a = UUID(), b = UUID()
        let entry = ChatService.Summary(covered: 1, lastID: UUID(), text: "s")
        ChatService.summaries[a] = entry
        ChatService.summaries[b] = entry
        let chats = ChatStore()  // data dir is a temp folder under tests
        chats.delete(a)
        #expect(ChatService.summaries[a] == nil)
        #expect(ChatService.summaries[b] != nil)
        chats.deleteAll()
        #expect(ChatService.summaries.isEmpty)
    }
}
