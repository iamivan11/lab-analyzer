//
//  OnboardingView.swift
//  Lab Analyzer
//
//  First-run flow: Welcome (consent) → Profile (required fields) → Model →
//  Documents → Done. Mirrors the Python onboarding sequence. Sets
//  AppState.onboardingComplete when finished.
//

import SwiftUI

struct OnboardingView: View {
    @Environment(AppState.self) private var appState
    @Environment(ModelStore.self) private var modelStore
    @Environment(ModelDownloader.self) private var downloader
    @Environment(Embedder.self) private var embedder
    @Environment(ProfileStore.self) private var profileStore
    @Environment(DocumentStore.self) private var documents

    @State private var step: Step = .welcome
    @State private var accepted = false
    @State private var validation = ""
    @State private var importing = false

    enum Step: Int, CaseIterable {
        case welcome, profile, model, documents, done
    }

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(minWidth: 640, minHeight: 520)
    }

    // MARK: Steps

    @ViewBuilder
    private var content: some View {
        switch step {
        case .welcome: welcome
        case .profile: profile
        case .model: model
        case .documents: documentsStep
        case .done: done
        }
    }

    private var welcome: some View {
        VStack(spacing: 16) {
            Image(systemName: "cross.case").font(.system(size: 52)).foregroundStyle(.tint)
            Text("Welcome to Lab Analyzer").font(.largeTitle.weight(.semibold))
            Text("This app is not a medical device and does not provide diagnosis "
                 + "or treatment. Always consult a qualified clinician about your "
                 + "results. By continuing, you confirm you understand these "
                 + "limitations.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
                .padding(.top, 4)
            Toggle("I have read and accept the policy", isOn: $accepted)
                .toggleStyle(.checkbox)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var profile: some View {
        VStack(spacing: 12) {
            ProfileView()
            if !validation.isEmpty {
                Text(validation).font(.callout).foregroundStyle(.red)
            }
        }
        .padding(.top, 24)
    }

    private var documentsStep: some View {
        VStack(spacing: 16) {
            Button("Upload") { importing = true }
                .buttonStyle(.borderedProminent)
            if !documents.files.isEmpty {
                Text("\(documents.files.count) document(s) added.")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: DocumentStore.allowedTypes,
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result { documents.importFiles(urls) }
        }
    }

    @ViewBuilder
    private var model: some View {
        let system = ModelCatalog.model(id: ModelCatalog.systemModelID)
        VStack(spacing: 20) {
            VStack(spacing: 14) {
                if let system {
                    modelRow(
                        title: system.displayName,
                        installed: modelStore.isInstalled(system),
                        progress: downloader.progressByID[system.id]
                    )
                }
                modelRow(
                    title: "Embedding model",
                    installed: embedder.isInstalled,
                    progress: embedder.downloadProgress
                )
            }
            .frame(maxWidth: 360)

            if !allModelsReady {
                Button("Download") { startDownloads(system: system) }
                    .buttonStyle(.borderedProminent)
                    .disabled(downloadsInFlight)
            } else {
                Label("Ready", systemImage: "checkmark.circle").foregroundStyle(.green)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func modelRow(title: String, installed: Bool, progress: Double?) -> some View {
        HStack {
            Text(title)
            Spacer()
            if installed {
                Image(systemName: "checkmark.circle").foregroundStyle(.green)
            } else if let progress {
                ProgressView(value: progress).frame(width: 120)
                Text("\(Int(progress * 100))%")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }

    private var allModelsReady: Bool {
        let systemReady = ModelCatalog.model(id: ModelCatalog.systemModelID)
            .map { modelStore.isInstalled($0) } ?? true
        return systemReady && embedder.isInstalled
    }

    private var downloadsInFlight: Bool {
        let sys = ModelCatalog.model(id: ModelCatalog.systemModelID)
        let sysDownloading = sys.map { downloader.progressByID[$0.id] != nil } ?? false
        return sysDownloading || embedder.downloadProgress != nil
    }

    private func startDownloads(system: ApprovedModel?) {
        if let system, !modelStore.isInstalled(system) {
            downloader.start(system, store: modelStore)
        }
        embedder.ensureDownloaded()
    }

    private var done: some View {
        centered(icon: "checkmark.seal", title: "You're all set")
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            if step != .welcome {
                Button("Back") {
                    validation = ""
                    step = Step(rawValue: step.rawValue - 1) ?? .welcome
                }
            }
            Spacer()
            if step == .done {
                Button("Get Started") { appState.onboardingComplete = true }
                    .buttonStyle(.borderedProminent)
            } else {
                Button(nextTitle, action: advance)
                    .buttonStyle(.borderedProminent)
                    .disabled(step == .welcome && !accepted)
            }
        }
        .padding(20)
    }

    private var nextTitle: String {
        switch step {
        case .welcome: return "Start"
        case .documents: return documents.files.isEmpty ? "Skip" : "Next"
        default: return "Next"
        }
    }

    /// Advance, enforcing the required-profile-fields gate.
    private func advance() {
        if step == .profile {
            let missing = profileStore.profile.missingRequiredFields
            if !missing.isEmpty {
                validation = "Please fill in: " + missing.joined(separator: ", ")
                return
            }
            validation = ""
        }
        step = Step(rawValue: step.rawValue + 1) ?? .done
    }

    // MARK: Helpers

    private func centered(icon: String, title: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 56)).foregroundStyle(.tint)
            Text(title).font(.largeTitle.weight(.semibold))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
