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
    @State private var importing = false

    /// Run when a parse batch ends: index the new documents now, so chat only
    /// embeds what is missing. Captures the objects, not the view: parsing
    /// can outlive this screen.
    private var indexAfterParse: @MainActor @Sendable () -> Void {
        let store = store, index = index, embedder = embedder
        return {
            let docs = DocumentIndex.parsedDocuments(in: store.files)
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
            if let status = indexingStatus { indexingBanner(status) }
            Form {
                Section {
                    if visibleFiles.isEmpty {
                        Text(server.baseURL == nil
                             ? "Load a model in Models, then Upload lab reports to parse them."
                             : "No documents yet — click Upload to add lab reports.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 8)
                    } else {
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
                            }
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
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: DocumentStore.allowedTypes,
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result, let base = server.baseURL {
                // Upload auto-parses; each file shows up once parsed.
                let added = store.importFiles(urls)
                parser.enqueue(added, baseURL: base, gate: gate, onFinished: indexAfterParse)
            }
        }
        // Parse any document that isn't parsed yet once a model becomes
        // available — covers files uploaded during onboarding and retries
        // earlier failures (e.g. parses that hit a server that wasn't up).
        .task(id: server.baseURL) {
            guard let base = server.baseURL, !gate.isBusy, !parser.isBusy else { return }
            let pending = store.files.filter { !parser.isParsed($0) }
            if !pending.isEmpty {
                parser.enqueue(pending, baseURL: base, gate: gate, retryFailed: true,
                               onFinished: indexAfterParse)
            }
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
            Spacer()
            Button { importing = true } label: {
                Text("Upload").frame(width: 80)
            }
            .buttonStyle(.borderedProminent)
            .disabled(server.baseURL == nil || parser.isBusy)
            .help(server.baseURL == nil ? "Load a model in Models first" : "Upload lab reports")
            Button(role: .destructive) { purgeAll() } label: {
                Text("Delete All").frame(width: 80)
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
    DocumentsView()
        .environment(DocumentStore())
        .environment(ParseController())
        .environment(LlamaServer())
        .environment(LLMGate())
        .environment(BiomarkerStore())
        .environment(HealthReportStore())
        .environment(DocumentIndex())
        .environment(Embedder())
}
