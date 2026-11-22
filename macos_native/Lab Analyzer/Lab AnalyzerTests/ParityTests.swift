//
//  ParityTests.swift
//  Lab AnalyzerTests
//
//  Python-parity decisions: launch auto-load, parse-model choice, and the
//  no-documents system-prompt note. Pure inputs; no server, no disk state.
//

import Foundation
import Testing
@testable import Lab_Analyzer

@MainActor
struct ParityTests {
    private let vision = ModelCatalog.systemModelID  // qwen35_9b_vision, multimodal
    private let text = "text_only_model"  // not in the catalog; stands for a text-only model

    @Test func autoLoadsOnlyAnInstalledDefaultWhenUnlockedOnboardedAndIdle() {
        func pick(
            installed: Set<String>, loaded: String? = nil, locked: Bool = false,
            onboarded: Bool = true
        ) -> String? {
            ModelStore.autoLoadModel(
                defaultID: vision, installed: installed, loadedID: loaded,
                locked: locked, onboarded: onboarded, memoryBytes: 32 << 30)?.id
        }
        #expect(pick(installed: [vision]) == vision)
        #expect(pick(installed: []) == nil)
        #expect(pick(installed: [vision], locked: true) == nil)
        #expect(pick(installed: [vision], onboarded: false) == nil)
        #expect(pick(installed: [vision], loaded: text) == nil)
    }

    @Test func autoLoadNeedsAtLeastTheModelsMinimumMemory() {
        func pick(_ id: String, gigabytes: UInt64) -> String? {
            ModelStore.autoLoadModel(
                defaultID: id, installed: [id], loadedID: nil, locked: false,
                onboarded: true, memoryBytes: gigabytes << 30)?.id
        }
        let q8 = "qwen35_9b_q8_vision"
        let big = "qwen36_35b_a3b_vision"
        #expect(pick(vision, gigabytes: 16) == vision)
        #expect(pick(vision, gigabytes: 8) == nil)
        #expect(pick(q8, gigabytes: 24) == q8)
        #expect(pick(q8, gigabytes: 16) == nil)
        #expect(pick(big, gigabytes: 32) == big)
        #expect(pick(big, gigabytes: 24) == nil)
    }

    @Test func removedSavedDefaultFallsBackToTheSystemModelAndIsPersisted() {
        let key = "default_model_id"
        let old = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(old, forKey: key) }  // nil removes the key
        UserDefaults.standard.set("gpt_oss_20b", forKey: key)
        #expect(ModelStore().defaultID == ModelCatalog.systemModelID)
        #expect(UserDefaults.standard.string(forKey: key) == ModelCatalog.systemModelID)
    }

    @Test func parseModelKeepsLoadedVisionElseFallsBackToInstalledDefault() {
        func pick(loaded: String?, installed: Set<String>) -> String? {
            ModelStore.parseModel(loadedID: loaded, defaultID: vision, installed: installed)?.id
        }
        #expect(pick(loaded: "medgemma_15_4b_it", installed: []) == "medgemma_15_4b_it")  // vision stays
        #expect(pick(loaded: text, installed: [vision]) == vision)  // text swaps to default
        #expect(pick(loaded: nil, installed: [vision]) == vision)
        #expect(pick(loaded: text, installed: [text]) == nil)  // no vision model: refuse
        // Default is vision but missing: first installed vision model, in catalog order.
        #expect(pick(loaded: nil, installed: ["medgemma_15_4b_it", "qwen36_35b_a3b_vision"])
                == "qwen36_35b_a3b_vision")
        // Text-only default is never chosen to parse.
        #expect(ModelStore.parseModel(
            loadedID: nil, defaultID: text, installed: [text, "medgemma_15_4b_it"])?.id == "medgemma_15_4b_it")
        #expect(ModelStore.parseModel(loadedID: nil, defaultID: text, installed: [text]) == nil)
    }

    @Test func noDocumentsNoteReachesTheSystemPromptOnlyWithoutParsedDocuments() async throws {
        let url = URL(string: "http://127.0.0.1:\(try LlamaServer.findFreePort())")!
        func system(useDocuments: Bool, noDocuments: Bool) async -> String {
            let note = ChatView.knowledgeBaseNote(useDocuments: useDocuments, noDocuments: noDocuments)
            let messages = await ChatService.prepareMessages(
                history: [ChatMessage(role: .user, content: "hi")], profileContext: note,
                answerDetail: .short, contextSize: 8192, maxTokens: 512, baseURL: url,
                chatID: UUID())
            return messages[0]["content"] ?? ""
        }
        let marker = "The user has not uploaded any lab test documents yet."
        let empty = await system(useDocuments: true, noDocuments: true)
        #expect(empty.contains("--- KNOWLEDGE BASE STATUS ---") && empty.contains(marker))
        #expect(!(await system(useDocuments: true, noDocuments: false)).contains(marker))
        #expect(!(await system(useDocuments: false, noDocuments: true)).contains(marker))
    }
}
