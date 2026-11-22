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

    /// Parsed documents available to feed the report.
    private var parsedDocuments: [(name: String, text: String)] {
        documents.files.compactMap { file in
            let url = AppPaths.parsedMarkdownURL(forDocument: file.name)
            guard let text = SecureFile.readString(url),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return (file.name, text)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .fileExporter(
            isPresented: $exporting,
            document: PDFDocumentFile(data: PDFRenderer.pdf(fromMarkdown: report.markdown)),
            contentType: .pdf,
            defaultFilename: "health_report"
        ) { _ in }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button { generate() } label: { Text("Generate").frame(width: 80) }
                .buttonStyle(.borderedProminent)
                .disabled(!canGenerate)

            Button { refresh() } label: { Text("Refresh").frame(width: 80) }
                .disabled(!canRefresh)
                .help("Update the report with documents added since it was generated")

            if report.isGenerating {
                Button("Cancel", role: .destructive) { report.cancel() }
            }

            Spacer()

            Button { exporting = true } label: { Text("Download").frame(width: 80) }
                .disabled(!report.hasReport || report.isGenerating)
            Button(role: .destructive) { report.delete() } label: {
                Text("Delete").frame(width: 80)
            }
            .tint(.red)
            .disabled(!report.hasReport || report.isGenerating)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var canGenerate: Bool {
        server.baseURL != nil && !parsedDocuments.isEmpty
            && !report.isGenerating && !gate.isBusy
    }

    private var canRefresh: Bool {
        canGenerate && report.hasReport
            && !report.newDocuments(among: parsedDocuments).isEmpty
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
            emptyState
        default:
            reportScroll
        }
    }

    private var reportScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if report.leftOut > 0 {
                    Text("\(report.leftOut) \(report.leftOut == 1 ? "document" : "documents") "
                         + "left out: not enough context window.")
                        .foregroundStyle(.secondary)
                }
                Text(rendered(report.markdown)).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "heart.text.square")
                .font(.system(size: 44)).foregroundStyle(.secondary)
            Text(hint).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var hint: String {
        if server.baseURL == nil { return "Load a model in Models first." }
        if parsedDocuments.isEmpty {
            return "Parse at least one document (Medical Documents → Parse), then Generate."
        }
        return "Click Generate to synthesize a report from your parsed documents."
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
            documents: parsedDocuments,
            profileContext: profileStore.profile.contextString,
            baseURL: base, contextSize: server.contextSize, maxTokens: settings.maxTokens, gate: gate
        )
    }

    private func refresh() {
        guard let base = server.baseURL else { return }
        report.update(
            newDocuments: report.newDocuments(among: parsedDocuments),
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
    HealthReportView()
        .environment(HealthReportStore())
        .environment(DocumentStore())
        .environment(ProfileStore())
        .environment(SettingsStore())
        .environment(LlamaServer())
        .environment(ParseController())
        .environment(LLMGate())
}
