//
//  ModelsView.swift
//  Lab Analyzer
//
//  Models section: two tabs — "My Models" (installed: Load/Unload/Delete)
//  and "Download" (catalog: install with progress). Uses the same native
//  grouped Form pattern as the Profile section for a consistent look.
//

import SwiftUI

struct ModelsView: View {
    @Environment(ModelStore.self) private var store
    @Environment(ModelDownloader.self) private var downloader
    @Environment(LlamaServer.self) private var server
    @Environment(SettingsStore.self) private var settings
    @Environment(LLMGate.self) private var gate
    @State private var tab: Tab = .myModels
    @State private var loadingID: String?

    enum Tab: String, CaseIterable, Identifiable {
        case myModels = "My Models"
        case download = "Download"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 320)
            .padding(.top, 18)

            Form {
                switch tab {
                case .myModels: myModels
                case .download: downloadCatalog
                }
            }
            .formStyle(.grouped)
        }
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
    }

    // MARK: My Models

    private var installed: [ApprovedModel] {
        ModelCatalog.all.filter { store.isInstalled($0) }
    }

    @ViewBuilder
    private var myModels: some View {
        Section {
            if installed.isEmpty {
                Text("No local models yet — switch to Download.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                ForEach(installed) { model in
                    row(title: model.displayName, subtitle: loadSubtitle(for: model)) {
                        loadControl(for: model)
                        deleteButton(for: model)
                    }
                }
            }
        }
    }

    private func loadSubtitle(for model: ApprovedModel) -> String? {
        if loadingID == model.id { return "Loading…" }
        if store.isLoaded(model) {
            if case .failed(let msg) = server.status { return msg }
            return "Loaded"
        }
        return nil
    }

    @ViewBuilder
    private func loadControl(for model: ApprovedModel) -> some View {
        if store.isLoaded(model) {
            Button("Unload") {
                server.stop()
                store.setLoaded(nil)
            }
            .disabled(loadingID != nil || gate.isBusy)
        } else if loadingID == model.id {
            ProgressView().controlSize(.small)
        } else {
            Button("Load") { load(model) }
                .disabled(loadingID != nil || gate.isBusy)
        }
    }

    private func deleteButton(for model: ApprovedModel) -> some View {
        Button(role: .destructive) {
            delete(model)
        } label: {
            Image(systemName: "minus.circle").imageScale(.large)
        }
        .buttonStyle(.borderless)
        .tint(.red)
        // Deleting the loaded model swaps to the default, which would pull
        // the server out from under in-flight work — block while the LLM is
        // busy, like the Python is_llm_busy gate.
        .disabled(!store.canDelete(model) || loadingID != nil || gate.isBusy)
        .help(store.isDefault(model)
              ? "Default model — cannot be deleted"
              : "Delete")
    }

    private func delete(_ model: ApprovedModel) {
        let wasLoaded = store.isLoaded(model)
        store.delete(model)
        // Auto-swap to the default model when the loaded one is removed, so
        // the app isn't left with no model (mirrors the Python auto-swap).
        guard wasLoaded else { return }
        server.stop()
        store.setLoaded(nil)
        if let def = ModelCatalog.model(id: store.defaultID), store.isInstalled(def) {
            load(def)
        }
    }

    private func load(_ model: ApprovedModel) {
        guard !gate.isBusy else { return }
        loadingID = model.id
        Task {
            defer { loadingID = nil }
            do {
                try await server.start(model: model, contextSize: settings.contextSize)
                store.setLoaded(model)
            } catch {
                store.setLoaded(nil)
            }
        }
    }

    // MARK: Download

    @ViewBuilder
    private var downloadCatalog: some View {
        Section {
            ForEach(ModelCatalog.all) { model in
                row(title: model.displayName, subtitle: downloadSubtitle(for: model)) {
                    downloadAction(for: model)
                }
            }
        }
    }

    private func downloadSubtitle(for model: ApprovedModel) -> String? {
        if let error = downloader.errorByID[model.id] {
            return error
        }
        let files = model.isMultimodal ? "2 files" : "1 file"
        return byteString(model.downloadSizeBytes) + "  •  " + files
    }

    @ViewBuilder
    private func downloadAction(for model: ApprovedModel) -> some View {
        if store.isInstalled(model) {
            Button {} label: {
                Image(systemName: "arrow.down.circle").imageScale(.large)
            }
            .buttonStyle(.borderless)
            .disabled(true)
            .help("Already installed")
        } else if let progress = downloader.progressByID[model.id] {
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .frame(width: 110)
            Text("\(Int(progress * 100))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Button(role: .destructive) {
                downloader.cancel(model)
            } label: {
                Image(systemName: "xmark.circle").imageScale(.large)
            }
            .buttonStyle(.borderless)
        } else {
            Button {
                downloader.start(model, store: store)
            } label: {
                Image(systemName: "arrow.down.circle").imageScale(.large)
            }
            .buttonStyle(.borderless)
        }
    }

    // MARK: Row

    /// A grouped-Form row: title + optional subtitle on the left, an
    /// action cluster (trailing closure) on the right.
    @ViewBuilder
    private func row<Trailing: View>(
        title: String, subtitle: String?,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            trailing()
        }
    }

    private func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

#Preview {
    ModelsView()
        .environment(ModelStore())
        .environment(ModelDownloader())
        .environment(LlamaServer())
        .environment(SettingsStore())
        .environment(LLMGate())
}
