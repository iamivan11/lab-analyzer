//
//  DocumentsView.swift
//  Lab Analyzer
//
//  Medical documents: import PDFs / images, list them, delete. Parsing
//  and indexing come in a later iteration. Uses the same native grouped
//  Form pattern as Profile and Models.
//

import SwiftUI

struct DocumentsView: View {
    @Environment(DocumentStore.self) private var store
    @Environment(ParseController.self) private var parser
    @Environment(LlamaServer.self) private var server
    @Environment(LLMGate.self) private var gate
    @Environment(BiomarkerStore.self) private var biomarkers
    @Environment(HealthReportStore.self) private var report
    @Environment(DocumentIndex.self) private var index
    @Environment(Embedder.self) private var embedder
    @Environment(ModelStore.self) private var modelStore
    @Environment(SettingsStore.self) private var settings
    @State private var importing = false
    @State private var confirmDeleteAll = false
    /// Result of the last upload attempt (refusal / failure).
    @State private var notice: String?
    private static let visionNotice = "Parsing needs a vision model."

    /// Run when a parse batch ends: index the new documents now, so chat only
    /// embeds what is missing. Captures the objects, not the view: parsing
    /// can outlive this screen.
    private var indexAfterParse: @MainActor @Sendable () -> Void {
        let store = store, index = index, embedder = embedder
        return {
            let docs = store.parsedDocuments
            Task { await index.sync(documents: docs, embedder: embedder, retryFailed: true) }
        }
    }

    /// Delete a document and every artifact derived from it (parsed text +
    /// meta sidecar via DocumentStore, plus biomarker cache, health-report
    /// tracking, and RAG index chunks) so nothing is left orphaned.
    private func purge(_ file: DocumentFile) {
        store.delete(file)
        biomarkers.removeDocument(file.name)
        report.removeDocument(file.name)
        index.removeDocument(file.name)
    }

    private var unparsedFiles: [DocumentFile] { store.files.filter { !parser.isParsed($0) } }

    private var parseModel: ApprovedModel? {
        ModelStore.parseModel(
            loadedID: modelStore.loadedID, defaultID: modelStore.defaultID,
            installed: modelStore.installedIDs)
    }

    /// Import first, so a selection is never dropped; then parse every
    /// unparsed document. Parsing needs a multimodal model: keep the loaded
    /// one, else swap to the installed default; refuse when neither exists.
    /// Mirrors EnsureVisionModelWorker (lab_analyzer/ui/documents/workers.py:108-170).
    private func importAndParse(_ urls: [URL]) async {
        store.importFiles(urls)
        guard !unparsedFiles.isEmpty, !modelStore.isLoading else { return }
        guard let model = parseModel else { notice = Self.visionNotice; return }
        if modelStore.loadedID != model.id || server.baseURL == nil {
            guard !gate.isBusy else { notice = Messages.modelBusy; return }
            await modelStore.load(model, on: server, contextSize: settings.contextSize)
        }
        guard let base = server.baseURL else {
            if case .failed(let msg) = server.status { notice = msg } else { notice = Messages.modelNotLoaded }
            return
        }
        notice = nil
        parser.enqueue(unparsedFiles, baseURL: base, gate: gate, retryFailed: true,
                       onFinished: indexAfterParse)
    }

    /// The loading line comes from the store, so every load (Models, launch,
    /// parse swap) shows the same way; else the last upload result.
    private var statusLine: String? {
        if let m = modelStore.loadingID.flatMap(ModelCatalog.model(id:)) {
            return "Loading \(m.displayName)…"
        }
        return notice
    }

    private func purgeAll() {
        let names = store.files.map(\.name)
        store.deleteAll()
        for name in names {
            biomarkers.removeDocument(name)
            report.removeDocument(name)
            index.removeDocument(name)
        }
    }

    /// Like the Python list, show only documents that have finished parsing,
    /// plus any that failed (so the user can retry/delete them). Files mid-
    /// parse aren't listed yet — they appear as each one completes.
    private var visibleFiles: [DocumentFile] {
        store.files.filter { parser.isParsed($0) || parser.isFailed($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if parser.isBusy { parsingBanner }
            if let statusLine {
                Text(statusLine).font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 20).padding(.vertical, 10)
            }
            if let status = indexingStatus { indexingBanner(status) }
            Form {
                Section {
                    ForEach(visibleFiles) { file in
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.name)
                                Text(subtitle(for: file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if parser.isParsed(file) {
                                Image(systemName: "checkmark.circle").foregroundStyle(.green)
                            }
                            Button(role: .destructive) {
                                purge(file)
                            } label: {
                                Image(systemName: "minus.circle").imageScale(.large)
                            }
                            .buttonStyle(.borderless)
                            .tint(.red)
                            .disabled(parser.isBusy)
                            .help("Delete")
                            .accessibilityLabel("Delete")
                        }
                    }
                } header: {
                    Text("\(visibleFiles.count) document(s)")
                } footer: {
                    if !index.failedSources.isEmpty {
                        Text("\(index.failedSources.count) document(s) not indexed")
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
        .confirmationDialog(
            "Delete all documents?", isPresented: $confirmDeleteAll, titleVisibility: .visible
        ) {
            Button("Delete All", role: .destructive) { purgeAll() }
            Button("Cancel", role: .cancel) {}
        }
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: DocumentStore.allowedTypes,
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result { Task { await importAndParse(urls) } }
        }
        // Parse any document that isn't parsed yet once a model becomes
        // available — covers files uploaded during onboarding and retries
        // earlier failures (e.g. parses that hit a server that wasn't up).
        .task(id: server.baseURL) {
            let pending = unparsedFiles
            guard !pending.isEmpty else { return }
            guard parseModel != nil else { notice = Self.visionNotice; return }
            guard let base = server.baseURL, !gate.isBusy, !parser.isBusy,
                  modelStore.loadedID.flatMap(ModelCatalog.model(id:))?.isMultimodal == true
            else { return }
            notice = nil
            parser.enqueue(pending, baseURL: base, gate: gate, retryFailed: true,
                           onFinished: indexAfterParse)
        }
    }

    private var parsingBanner: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(parsingStatus).foregroundStyle(.secondary)
            Spacer()
            Button("Cancel", role: .destructive) { parser.cancel() }
        }
        .font(.callout)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private var indexingStatus: String? {
        if let p = embedder.downloadProgress { return "Downloading search model… \(Int(p * 100))%" }
        if case .building(let done, let total) = index.state {
            return "Indexing documents… (\(min(done + 1, total))/\(total))"
        }
        return nil
    }

    private func indexingBanner(_ status: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(status).foregroundStyle(.secondary)
            Spacer()
        }
        .font(.callout)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private var parsingStatus: String {
        let name = parser.currentName ?? ""
        let progress = parser.batchTotal > 1 ? " (\(parser.batchDone + 1)/\(parser.batchTotal))" : ""
        return "Parsing \(name)…\(progress)"
    }

    private func subtitle(for file: DocumentFile) -> String {
        if case .failed(let msg) = parser.state(for: file) {
            return msg
        }
        return byteString(file.sizeBytes)
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button { importing = true } label: {
                Text("Upload").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(parser.isBusy || modelStore.isLoading)
            Button(role: .destructive) { confirmDeleteAll = true } label: {
                Text("Delete All").frame(maxWidth: .infinity)
            }
            .tint(.red)
            .disabled(visibleFiles.isEmpty || parser.isBusy)
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
    }

    private func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

#Preview {
    let documents = DocumentStore()
    DocumentsView()
        .environment(documents)
        .environment(ParseController(documents: documents))
        .environment(LlamaServer())
        .environment(LLMGate())
        .environment(BiomarkerStore())
        .environment(HealthReportStore())
        .environment(DocumentIndex())
        .environment(Embedder())
        .environment(ModelStore())
        .environment(SettingsStore())
}
