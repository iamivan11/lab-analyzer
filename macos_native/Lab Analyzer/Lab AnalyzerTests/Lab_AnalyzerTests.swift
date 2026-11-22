//
//  Lab_AnalyzerTests.swift
//  Lab AnalyzerTests
//
//  Created by Ivan on 04.06.2026.
//

import Foundation
import Testing
@testable import Lab_Analyzer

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
        let raw = String(repeating: "x", count: 100)
        let ok = String(repeating: "x", count: 60)
        #expect(DocumentParser.keepSanitized(ok, finishReason: "stop", raw: raw))
        #expect(!DocumentParser.keepSanitized(ok, finishReason: "length", raw: raw))
        #expect(!DocumentParser.keepSanitized(ok, finishReason: nil, raw: raw))
        #expect(!DocumentParser.keepSanitized(String(repeating: "x", count: 39), finishReason: "stop", raw: raw))
        #expect(!DocumentParser.keepSanitized("  \n", finishReason: "stop", raw: raw))
    }

    @MainActor
    @Test func extractionFinalStateReportsFailedCount() {
        #expect(BiomarkerStore.finalState(failed: 0, total: 3) == .idle)
        guard case .failed(let message) = BiomarkerStore.finalState(failed: 2, total: 5)
        else { Issue.record("expected .failed"); return }
        #expect(message.contains("2 of 5"))
    }
}
