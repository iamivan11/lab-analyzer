//
//  PDFRenderer.swift
//  Lab Analyzer
//
//  Renders report markdown to a multi-page A4 PDF via an offscreen
//  NSTextView and the print system (NSPrintOperation handles pagination).
//  Mirrors the Python version's markdown → PDF export.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum PDFRenderer {
    /// A4 at 72 dpi, with ~0.75-inch margins.
    private static let pageSize = NSSize(width: 595, height: 842)
    private static let margin: CGFloat = 54

    @MainActor
    static func pdf(fromMarkdown markdown: String) -> Data {
        let textWidth = pageSize.width - margin * 2
        let textView = NSTextView(
            frame: NSRect(x: 0, y: 0, width: textWidth, height: 100))
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.containerSize = NSSize(
            width: textWidth, height: .greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textStorage?.setAttributedString(attributedString(from: markdown))
        textView.sizeToFit()

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).pdf")

        let info = NSPrintInfo()
        info.paperSize = pageSize
        info.topMargin = margin
        info.bottomMargin = margin
        info.leftMargin = margin
        info.rightMargin = margin
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = tmp

        let op = NSPrintOperation(view: textView, printInfo: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        op.run()

        let data = (try? Data(contentsOf: tmp)) ?? Data()
        try? FileManager.default.removeItem(at: tmp)
        return data
    }

    private static func attributedString(from markdown: String) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full)
        let base = (try? AttributedString(markdown: markdown, options: options))
            ?? AttributedString(markdown)
        let ns = NSMutableAttributedString(base)
        ns.addAttribute(
            .font, value: NSFont.systemFont(ofSize: 11),
            range: NSRange(location: 0, length: ns.length))
        return ns
    }
}

/// Lightweight FileDocument so SwiftUI's fileExporter can write the PDF.
struct PDFDocumentFile: FileDocument {
    static var readableContentTypes: [UTType] { [.pdf] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
