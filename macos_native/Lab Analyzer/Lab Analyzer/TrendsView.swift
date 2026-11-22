//
//  TrendsView.swift
//  Lab Analyzer
//
//  Biomarker trends dashboard: extract measurements from parsed documents
//  and chart each marker's values over time, grouped by clinical panel.
//  Same native pattern as the other sections; charts use Swift Charts.
//

import Charts
import SwiftUI

struct TrendsView: View {
    @Environment(BiomarkerStore.self) private var store
    @Environment(DocumentStore.self) private var documents
    @Environment(LlamaServer.self) private var server
    @Environment(ParseController.self) private var parser
    @Environment(LLMGate.self) private var gate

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
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button("Generate") { generate() }
                .buttonStyle(.borderedProminent)
                .disabled(!canGenerate)
            Button("Refresh") { refresh() }
                .disabled(!canRefresh)
                .help("Extract only documents added since the last run")
            Button("Show All") { store.showAll() }
                .disabled(store.hidden.isEmpty)
                .help("Restore charts you've hidden")
            if store.isBusy {
                Button("Cancel", role: .destructive) { store.cancel() }
            }
            Spacer()
            Button("Delete All", role: .destructive) { store.deleteAll() }
                .tint(.red)
                .disabled(!store.hasData || store.isBusy)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var canGenerate: Bool {
        server.baseURL != nil && !parsedDocuments.isEmpty && !store.isBusy && !gate.isBusy
    }

    private var canRefresh: Bool {
        canGenerate && store.hasData && store.hasPendingRefresh(documents: parsedDocuments)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch store.state {
        case .extracting(let done, let total):
            statusView("Extracting biomarkers… \(done)/\(total) documents")
        case .failed(let message):
            Label("Error: \(message)", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        default:
            VStack(spacing: 0) {
                if let warning = store.warning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                }
                charts
            }
        }
    }

    private var charts: some View {
        let series = store.series().filter { !store.hidden.contains($0.name) }
        return Group {
            if series.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        ForEach(groupedByPanel(series), id: \.panel) { group in
                            Text(group.panel)
                                .font(.headline)
                                .padding(.top, 4)
                            ForEach(group.series) { s in
                                BiomarkerChart(series: s, onHide: { store.hide(s.name) })
                            }
                        }
                    }
                    .padding(24)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .font(.system(size: 44)).foregroundStyle(.secondary)
            Text(hint).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: 380)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var hint: String {
        if server.baseURL == nil { return "Load a model in Models first." }
        if parsedDocuments.isEmpty {
            return "Parse documents (Medical Documents → Parse), then Generate."
        }
        if store.hasData {
            return "No biomarkers with two or more dated measurements yet."
        }
        return "Click Generate to extract biomarker values and chart their trends."
    }

    private func statusView(_ text: String) -> some View {
        VStack(spacing: 10) {
            ProgressView()
            Text(text).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Actions

    private func generate() {
        guard let base = server.baseURL else { return }
        store.generate(documents: parsedDocuments, baseURL: base, gate: gate)
    }

    private func refresh() {
        guard let base = server.baseURL else { return }
        store.refresh(documents: parsedDocuments, baseURL: base, gate: gate)
    }

    private func groupedByPanel(_ series: [BiomarkerSeries]) -> [(panel: String, series: [BiomarkerSeries])] {
        let groups = Dictionary(grouping: series, by: \.panel)
        return groups.keys.sorted(by: panelLess).map { ($0, groups[$0]!) }
    }

    private func panelLess(_ a: String, _ b: String) -> Bool {
        let ia = Biomarkers.panelOrder.firstIndex(of: a) ?? Int.max
        let ib = Biomarkers.panelOrder.firstIndex(of: b) ?? Int.max
        return ia == ib ? a < b : ia < ib
    }
}

/// A single biomarker's line chart with a shaded reference band and
/// in/out-of-range coloured points.
private struct BiomarkerChart: View {
    let series: BiomarkerSeries
    var onHide: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(series.unit.isEmpty ? series.name : "\(series.name)  (\(series.unit))")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Button { onHide() } label: {
                    Image(systemName: "eye.slash")
                }
                .buttonStyle(.borderless)
                .help("Hide this chart")
            }

            Chart {
                if let low = bandLow, let high = bandHigh {
                    RectangleMark(
                        yStart: .value("Low", low),
                        yEnd: .value("High", high)
                    )
                    .foregroundStyle(.green.opacity(0.12))
                }
                ForEach(series.points) { p in
                    LineMark(x: .value("Date", p.date), y: .value("Value", p.value))
                        .foregroundStyle(.blue)
                    PointMark(x: .value("Date", p.date), y: .value("Value", p.value))
                        .foregroundStyle(color(for: p))
                }
            }
            .frame(height: 200)
            .chartXAxis { AxisMarks(format: .dateTime.year().month()) }

            if series.hiddenPoints > 0 {
                Text("\(series.hiddenPoints) point\(series.hiddenPoints == 1 ? "" : "s") hidden")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.4))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var bandLow: Double? { series.points.compactMap(\.refLow).last }
    private var bandHigh: Double? { series.points.compactMap(\.refHigh).last }

    private func color(for point: SeriesPoint) -> Color {
        switch point.inRange {
        case .some(true): return .green
        case .some(false): return .red
        case .none: return .blue
        }
    }
}

#Preview {
    TrendsView()
        .environment(BiomarkerStore())
        .environment(DocumentStore())
        .environment(LlamaServer())
        .environment(ParseController())
        .environment(LLMGate())
}
