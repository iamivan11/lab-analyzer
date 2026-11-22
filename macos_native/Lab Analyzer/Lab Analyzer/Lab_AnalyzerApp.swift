//
//  Lab_AnalyzerApp.swift
//  Lab Analyzer
//

import SwiftUI

@main
struct Lab_AnalyzerApp: App {
    @State private var modelStore = ModelStore()
    @State private var downloader = ModelDownloader()
    @State private var server = LlamaServer()
    @State private var profileStore = ProfileStore()
    @State private var documentStore: DocumentStore
    @State private var settingsStore = SettingsStore()
    @State private var chatStore = ChatStore()
    @State private var parseController: ParseController
    @State private var healthReport = HealthReportStore()
    @State private var biomarkerStore = BiomarkerStore()
    @State private var documentIndex = DocumentIndex()
    @State private var appState = AppState()
    @State private var security = SecurityStore()
    @State private var embedder = Embedder()
    @State private var gate = LLMGate()

    init() {
        let documents = DocumentStore()
        _documentStore = State(initialValue: documents)
        _parseController = State(initialValue: ParseController(documents: documents))
        AppLifecycle.start()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(appState)
                .environment(security)
                .environment(embedder)
                .environment(gate)
                .environment(modelStore)
                .environment(downloader)
                .environment(server)
                .environment(profileStore)
                .environment(documentStore)
                .environment(settingsStore)
                .environment(chatStore)
                .environment(parseController)
                .environment(healthReport)
                .environment(biomarkerStore)
                .environment(documentIndex)
        }
    }
}
