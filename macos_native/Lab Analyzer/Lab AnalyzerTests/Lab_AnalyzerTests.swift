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

    // Exact shape seen from Qwen3.5 with thinking off: the page text, a stray
    // </think>, then the page text again.
    @Test func leakedThinkBlockIsStripped() {
        let page = "REPORT\n| Test | Result |\n| ALT | 31 |"
        let leaked = page + "\n</think>\n\n" + page
        #expect(LLMStream.stripThink(leaked) == page)
        #expect(LLMStream.stripThink("<think>\nreasoning\n</think>\n\nanswer") == "answer")
        #expect(LLMStream.stripThink("a</think>b</think>\n c") == "c")  // last tag wins
        #expect(LLMStream.stripThink(page) == page)  // no tag: untouched
        #expect(LLMStream.stripThink("answer </think>") == "")
    }

    @Test func streamedLeakResetsOnceTheTagArrives() {
        // Tag split across deltas: "</thi" + "nk>".
        var s = LLMStream.ThinkStripper()
        var shown = ""
        for delta in ["AB", "C</thi", "nk>\n\n", "AB", "C"] {
            let out = s.push(delta)
            if out.reset { shown = "" }
            shown += out.text
        }
        #expect(shown == "ABC")

        var plain = LLMStream.ThinkStripper()
        let out = plain.push("no tag")
        #expect(!out.reset && out.text == "no tag")
    }

    // Extraction is greedy; chat and reports keep the server's sampling.
    @Test func temperatureIsPinnedOnlyForExtraction() {
        let messages: [[String: Any]] = [["role": "user", "content": "hi"]]
        func body(schema: [String: Any]? = nil, temperature: Double? = nil, stream: Bool = false) -> [String: Any] {
            LLMStream.requestBody(messages: messages, maxTokens: 8, stream: stream,
                                  jsonSchema: schema, temperature: temperature)
        }
        #expect(body(schema: ["type": "object"])["temperature"] as? Double == 0)
        #expect(body(temperature: 0)["temperature"] as? Double == 0)  // vision OCR, sanitize
        #expect(body()["temperature"] == nil)
        #expect(body(stream: true)["temperature"] == nil)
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

    // MARK: Unit conversion

    @Test func fixedConversionsMatchReferences() {
        func conv(_ n: String, _ v: Double, _ u: String) -> (Double?, String) {
            BiomarkerUnits.convert(name: n, value: v, unit: u)
        }
        #expect(abs(conv("HbA1c", 48, "mmol/mol").0! - 6.5) < 0.05)  // affine, not just x0.0915
        #expect(conv("HbA1c", 6.5, "%").0 == 6.5)
        #expect(abs(conv("Prolactin", 424, "mIU/L").0! - 20.0) < 0.05)
        #expect(abs(conv("Prolactin", 424, "µIU/mL").0! - 20.0) < 0.05)
        #expect(abs(conv("Urea", 30, "mg/dL").0! - 5.0) < 0.01)
        #expect(abs(conv("BUN", 14, "mg/dL").0! - 5.0) < 0.01)
        #expect(abs(conv("Blood Urea Nitrogen", 14, "mg/dL").0! - 5.0) < 0.01)
        #expect(conv("BUN", 14, "mg/dL").1 == "mmol/L")
    }

    @Test func unknownBiomarkerOrUnitPassesThrough() {
        #expect(BiomarkerUnits.convert(name: "Glucose", value: 5, unit: "furlongs") == (5, "furlongs"))
        #expect(BiomarkerUnits.convert(name: "Mystery", value: 5, unit: "mg/dL") == (5, "mg/dL"))
        #expect(BiomarkerUnits.convert(name: "HbA1c", value: nil, unit: "mmol/mol") == (nil, "mmol/mol"))
    }

    @Test func seriesUnitIsMajorityWithDeterministicTies() {
        // 2 mg/dL points convert to mmol/L; 1 native mmol/L; majority is mmol/L regardless of order.
        #expect(BiomarkerUnits.seriesUnit(name: "Glucose", reported: ["mg/dL", "mmol/L", "mg/dL"]) == "mmol/L")
        // Unknown biomarker: units kept as reported; majority wins, order does not matter.
        #expect(BiomarkerUnits.seriesUnit(name: "Foo", reported: ["a", "b", "b"]) == "b")
        #expect(BiomarkerUnits.seriesUnit(name: "Foo", reported: ["b", "b", "a"]) == "b")
        // Tie, unknown biomarker: alphabetical.
        #expect(BiomarkerUnits.seriesUnit(name: "Foo", reported: ["z", "a"]) == "a")
        #expect(BiomarkerUnits.seriesUnit(name: "Foo", reported: ["a", "z"]) == "a")
        // Tie with a known biomarker: canonical-table unit wins over alphabetical ("furlongs" < "mmol/L").
        #expect(BiomarkerUnits.seriesUnit(name: "Glucose", reported: ["furlongs", "mmol/L"]) == "mmol/L")
        #expect(BiomarkerUnits.seriesUnit(name: "Glucose", reported: []) == "")
    }

    @Test func unitNormalizationFoldsMicroSignsAndQualifiers() {
        let micro = "\u{B5}", greek = "\u{3BC}"
        for mu in [micro, greek] {
            #expect(abs(BiomarkerUnits.convert(name: "Prolactin", value: 424, unit: mu + "IU/mL").0! - 20.0) < 0.05)
            #expect(BiomarkerUnits.convert(name: "Creatinine", value: 80, unit: mu + "mol/L") == (80, "umol/L"))
            #expect(BiomarkerUnits.convert(name: "TSH", value: 2, unit: mu + "IU/mL") == (2, "mIU/L"))
        }
        // The model sometimes spells the prefix out.
        #expect(BiomarkerUnits.convert(name: "TSH", value: 2, unit: "microIU/mL") == (2, "mIU/L"))
        #expect(BiomarkerUnits.convert(name: "Creatinine", value: 80, unit: "Micromol/L") == (80, "umol/L"))
        #expect(BiomarkerUnits.convert(name: "TSH", value: 2, unit: "mIU/mL") == (2, "mIU/mL"))  // milli stays unknown
        #expect(BiomarkerUnits.convert(name: "HbA1c", value: 6.5, unit: "% (NGSP)") == (6.5, "%"))
        #expect(abs(BiomarkerUnits.convert(name: "HbA1c", value: 48, unit: "mmol/mol (IFCC)").0! - 6.5) < 0.05)
    }

    @Test func seriesUnitUnifiesCaseAndSpaceVariantsOfUnknownUnits() {
        #expect(BiomarkerUnits.seriesUnit(name: "Foo", reported: ["mg/dL", "mg/dl ", "mmol/L"]) == "mg/dL")
        #expect(BiomarkerUnits.unitKey(name: "Foo", unit: "mg/dL") == BiomarkerUnits.unitKey(name: "Foo", unit: " Mg/Dl"))
    }

    private func point(_ name: String, _ v: Double, _ unit: String, _ day: Int) -> Lab_Analyzer.Measurement {
        Lab_Analyzer.Measurement(name: name, panel: "Glucose", value: v, unit: unit, refLow: nil, refHigh: nil,
                    date: "2024-01-0\(day)")
    }

    @MainActor
    @Test func buildSeriesDropsOtherAndEmptyUnitsAndCountsThem() throws {
        // HbA1c: 2x %, 1x mmol/mol (converts, kept), 1x unitless 48 (must not plot as 48 %).
        let ms = [point("HbA1c", 6.0, "%", 1), point("HbA1c", 6.5, "%", 2),
                  point("HbA1c", 48, "mmol/mol", 3), point("HbA1c", 48, "", 4)]
        for order in [ms, ms.reversed()] {
            let s = try #require(BiomarkerStore.buildSeries(name: "HbA1c", measurements: order))
            #expect(s.unit == "%")
            #expect(s.points.count == 3)
            #expect(s.hiddenPoints == 1)
        }
    }

    @MainActor
    @Test func buildSeriesTieIsDeterministic() throws {
        let ms = [point("Glucose", 5, "mmol/L", 1), point("Glucose", 6, "mmol/L", 2),
                  point("Glucose", 7, "furlongs", 3), point("Glucose", 8, "furlongs", 4)]
        for order in [ms, ms.reversed()] {
            let s = try #require(BiomarkerStore.buildSeries(name: "Glucose", measurements: order))
            #expect(s.unit == "mmol/L")
            #expect(s.hiddenPoints == 2)
        }
        #expect(BiomarkerStore.buildSeries(name: "Glucose", measurements: [ms[0]]) == nil)
    }
}
