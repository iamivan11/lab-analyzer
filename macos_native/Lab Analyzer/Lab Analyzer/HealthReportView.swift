//
//  HealthReportView.swift
//  Lab Analyzer
//
//  Generates and displays the synthesized health report. Reads the
//  parsed-document markdown, streams the model's output, renders it, and
//  can export to PDF. Same native pattern as the other sections.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct HealthReportView: View {
    @Environment(HealthReportStore.self) private var report
    @Environment(DocumentStore.self) private var documents
    @Environment(ProfileStore.self) private var profileStore
    @Environment(SettingsStore.self) private var settings
    @Environment(LlamaServer.self) private var server
    @Environment(ParseController.self) private var parser
    @Environment(LLMGate.self) private var gate

    @State private var exporting = false
    @State private var confirmDelete = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .confirmationDialog("Delete report?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { report.delete() }
            Button("Cancel", role: .cancel) {}
        }
        .fileExporter(
            isPresented: $exporting,
            document: PDFDocumentFile(data: PDFRenderer.pdf(fromMarkdown: report.markdown)),
            contentType: .pdf,
            defaultFilename: "health_report"
        ) { _ in }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        VStack(spacing: 8) {
            buttons
            if server.baseURL == nil {
                Text("No model loaded").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if report.isGenerating {
                Button(role: .destructive) { report.cancel() } label: {
                    Text("Cancel").frame(maxWidth: .infinity)
                }
            } else {
                Button { generate() } label: { Text("Generate").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canGenerate)
            }

            Button { refresh() } label: { Text("Refresh").frame(maxWidth: .infinity) }
                .disabled(!canRefresh)

            Button { exporting = true } label: { Text("Download").frame(maxWidth: .infinity) }
                .disabled(!report.hasReport || report.isGenerating)
            Button(role: .destructive) { confirmDelete = true } label: {
                Text("Delete").frame(maxWidth: .infinity)
            }
            .tint(.red)
            .disabled(!report.hasReport || report.isGenerating)
        }
    }

    private var canGenerate: Bool {
        server.baseURL != nil && !documents.parsedDocuments.isEmpty
            && !report.isGenerating && !gate.isBusy
    }

    private var canRefresh: Bool {
        canGenerate && report.hasReport
            && !report.newDocuments(among: documents.parsedDocuments).isEmpty
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch report.state {
        case .generating(let tokens):
            status("Generating report… \(tokens) tokens", systemImage: "doc.text.magnifyingglass")
        case .failed(let message):
            status("Error: \(message)", systemImage: "exclamationmark.triangle")
        case .idle where report.markdown.isEmpty:
            EmptyView()
        default:
            reportScroll
        }
    }

    private var reportScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if report.leftOut > 0 {
                    Text("\(report.leftOut) \(report.leftOut == 1 ? "document" : "documents") left out: context too small")
                        .foregroundStyle(.secondary)
                }
                Text(rendered(report.markdown)).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }

    private func status(_ text: String, systemImage: String) -> some View {
        VStack(spacing: 10) {
            ProgressView()
            Label(text, systemImage: systemImage).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Actions

    private func generate() {
        guard let base = server.baseURL else { return }
        report.generate(
            documents: documents.parsedDocuments,
            profileContext: profileStore.profile.contextString,
            baseURL: base, contextSize: server.contextSize, maxTokens: settings.maxTokens, gate: gate
        )
    }

    private func refresh() {
        guard let base = server.baseURL else { return }
        report.update(
            newDocuments: report.newDocuments(among: documents.parsedDocuments),
            profileContext: profileStore.profile.contextString,
            baseURL: base, contextSize: server.contextSize, maxTokens: settings.maxTokens, gate: gate
        )
    }

    /// Best-effort markdown rendering; falls back to plain text.
    private func rendered(_ markdown: String) -> AttributedString {
        (try? AttributedString(
            markdown: markdown,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(markdown)
    }
}

#Preview {
    let documents = DocumentStore()
    HealthReportView()
        .environment(HealthReportStore())
        .environment(documents)
        .environment(ProfileStore())
        .environment(SettingsStore())
        .environment(LlamaServer())
        .environment(ParseController(documents: documents))
        .environment(LLMGate())
}
