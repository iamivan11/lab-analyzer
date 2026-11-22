//
//  ContentView.swift
//  Lab Analyzer
//
//  Root sidebar shell: a NavigationSplitView listing every Section with
//  its detail view.
//

import SwiftUI

/// Switches between the unlock screen, first-run onboarding, and the main
/// app. When protection is enabled, the app stays locked until the data
/// key is unwrapped; on unlock the data stores reload their decrypted
/// contents.
struct RootView: View {
    @Environment(AppState.self) private var appState
    @Environment(SecurityStore.self) private var security
    @Environment(ProfileStore.self) private var profileStore
    @Environment(ChatStore.self) private var chatStore
    @Environment(DocumentStore.self) private var documentStore
    @Environment(BiomarkerStore.self) private var biomarkerStore
    @Environment(DocumentIndex.self) private var documentIndex
    @Environment(HealthReportStore.self) private var healthReport
    @Environment(ModelStore.self) private var modelStore
    @Environment(LlamaServer.self) private var server
    @Environment(SettingsStore.self) private var settings
    @Environment(Embedder.self) private var embedder

    var body: some View {
        Group {
            if security.isLocked {
                UnlockView()
            } else if appState.onboardingComplete {
                ContentView()
            } else {
                OnboardingView()
            }
        }
        .onChange(of: security.isLocked) { _, locked in
            documentStore.reloadParsed()  // locked: drops the cached plaintext
            if !locked {
                reloadStores()
                Task { await warmIndex() }
            }
        }
        .task { await warmIndex() }  // launch (unlocked)
        // Launch auto-load; re-runs once unlocked / onboarded.
        .task(id: security.isLocked || !appState.onboardingComplete) {
            guard let model = ModelStore.autoLoadModel(
                defaultID: modelStore.defaultID, installed: modelStore.installedIDs,
                loadedID: modelStore.loadedID, locked: security.isLocked,
                onboarded: appState.onboardingComplete,
                memoryBytes: ProcessInfo.processInfo.physicalMemory
            ) else { return }
            await modelStore.load(model, on: server, contextSize: settings.contextSize)
        }
    }

    /// A missing or discarded index (new embedder) would make the first chat send wait
    /// for the model download and a full re-embed: start both now. The Documents
    /// banner shows the progress.
    private func warmIndex() async {
        guard !security.isLocked, appState.onboardingComplete else { return }
        let docs = documentStore.parsedDocuments
        guard !docs.isEmpty else { return }
        embedder.ensureDownloaded()
        await documentIndex.sync(documents: docs, embedder: embedder)
    }

    private func reloadStores() {
        profileStore.reload()
        chatStore.reload()
        biomarkerStore.reload()
        documentIndex.reload()
        healthReport.reload()
    }
}

struct ContentView: View {
    @State private var selection: AppSection? = .profile

    var body: some View {
        NavigationSplitView {
            List(AppSection.allCases, selection: $selection) { section in
                Label(section.rawValue, systemImage: section.systemImage)
                    .tag(section)
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 280)
            .listStyle(.sidebar)
        } detail: {
            detail(for: selection ?? .profile)
        }
        .navigationTitle("Lab Analyzer")
    }

    @ViewBuilder
    private func detail(for section: AppSection) -> some View {
        switch section {
        case .models:
            ModelsView()
        case .chat:
            ChatView()
        case .profile:
            ProfileView()
        case .documents:
            DocumentsView()
        case .settings:
            SettingsView()
        case .healthReport:
            HealthReportView()
        case .trends:
            TrendsView()
        }
    }
}

#Preview {
    ContentView()
}
